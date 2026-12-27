import Foundation

@MainActor
func checkProviderReply() async {
    var late: (@Sendable (Data?) -> Void)?
    let missing = await ProviderReply.read(timeout: .milliseconds(5)) { late = $0 }
    precondition(missing == nil)
    late?(Data([255]))
    let next = await ProviderReply.read(timeout: .seconds(2)) { receive in
        receive(Data([9]))
        receive(nil)
    }
    precondition(next == Data([9]))
    let failure = await ProviderReply.read(timeout: .seconds(2)) { _ in throw URLError(.cancelled) }
    precondition(failure == nil)
    print("PASS lost, duplicate, thrown and late replies do not stall the next status read")

    let cancelled = Task { @MainActor in
        await ProviderReply.read(timeout: .seconds(30)) { late = $0 }
    }
    await Task.yield()
    cancelled.cancel()
    let value = await cancelled.value
    precondition(value == nil)
    late?(Data([1]))
    print("PASS cancellation releases a pending status read without waiting for the deadline")
}
