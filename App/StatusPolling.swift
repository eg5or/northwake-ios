import Foundation

/// One sequential stream of status messages for the app. A log viewer changes
/// the payload of the next message, never the number of messages in flight.
@MainActor
final class StatusPolling {
    var wantsLog = false
    private(set) var task: Task<Void, Never>?
    private var revision: UInt = 0

    private var request: (includeLog: Bool, revision: UInt) { (wantsLog, revision) }

    func start(interval: Duration = .seconds(1),
               read: @escaping @MainActor (Bool) async -> Data?,
               deliver: @escaping @MainActor (Data, Bool) -> Void,
               missing: @escaping @MainActor () -> Void = {}) {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled, let request = self?.request {
                let data = await read(request.includeLog)
                if !Task.isCancelled, let self, self.revision == request.revision {
                    if let data {
                        // A counters-only reply must not erase a newly opened log.
                        deliver(data, request.includeLog && self.wantsLog)
                    } else {
                        missing()
                    }
                }
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    /// A clear or a server switch supersedes the reply currently in transit.
    func invalidate() { revision &+= 1 }

    func stop() {
        invalidate()
        task?.cancel()
        task = nil
    }

    deinit { task?.cancel() }
}

/// A provider can disappear before it answers. Complete exactly once, including
/// when cancellation, a deadline, and a late XPC response race each other.
@MainActor
final class ProviderReply {
    private var continuation: CheckedContinuation<Data?, Never>?
    private var timer: Task<Void, Never>?

    private func finish(_ bytes: Data?) {
        guard let continuation else { return }
        self.continuation = nil
        timer?.cancel()
        timer = nil
        continuation.resume(returning: bytes)
    }

    static func read(timeout: Duration,
                     submit: (@escaping @Sendable (Data?) -> Void) throws -> Void) async -> Data? {
        let reply = ProviderReply()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                reply.continuation = continuation
                guard !Task.isCancelled else { reply.finish(nil); return }
                reply.timer = Task {
                    do { try await Task.sleep(for: timeout) } catch { return }
                    reply.finish(nil)
                }
                do {
                    try submit { [weak reply] bytes in
                        Task { @MainActor in reply?.finish(bytes) }
                    }
                } catch { reply.finish(nil) }
            }
        } onCancel: {
            Task { @MainActor in reply.finish(nil) }
        }
    }
}
