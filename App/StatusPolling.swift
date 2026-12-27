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
               deliver: @escaping @MainActor (Data, Bool) -> Void) {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled, let request = self?.request {
                if let data = await read(request.includeLog),
                   !Task.isCancelled, let self, self.revision == request.revision {
                    // A counters-only response must not erase the displayed
                    // log if the user opened the sheet during this request.
                    deliver(data, request.includeLog && self.wantsLog)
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
