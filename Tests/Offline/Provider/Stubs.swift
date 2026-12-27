import Foundation
import os

#if !NORTHWAKE_OFFLINE_TESTS || os(iOS)
#error("Only compile this fixture with NORTHWAKE_OFFLINE_TESTS on a host machine")
#endif

enum AppGroup {
    static let supportDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    static let logURL = supportDirectory.appendingPathComponent("xray.log")
    static let lastErrorURL = supportDirectory.appendingPathComponent("last-error.txt")
    static let geoDirectory = supportDirectory
}

enum NEProviderStopReason: Int { case manual }
final class NWPathMonitor { func cancel() {} }

// Keep callback order and the actual installed routes separate from the
// provider's own bookkeeping. Nothing here contacts NetworkExtension.
class NEPacketTunnelProvider: @unchecked Sendable {
    func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {}
    func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {}
    func sleep(completionHandler: @escaping () -> Void) {}
    func wake() {}
    func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {}

    var reasserting = false
    private struct Submission: @unchecked Sendable {
        let session: TunnelSession
        let callback: (Error?) -> Void
    }
    private struct Network {
        var pending: [Submission] = []
        var installed: TunnelSession?
        var delayStart = false
        var submissions = 0
    }
    private let network = OSAllocatedUnfairLock(initialState: Network())
    var delayStart: Bool {
        get { network.withLock { $0.delayStart } }
        set { network.withLock { $0.delayStart = newValue } }
    }
    var installed: TunnelSession? { network.withLock { $0.installed } }
    var submitted: Int { network.withLock { $0.submissions } }
    var pending: TunnelSession? { network.withLock { $0.pending.first?.session } }

    func setTunnelNetworkSettings(_ settings: TunnelSession) async throws {
        if !delayStart {
            network.withLock { $0.installed = settings }
            return
        }
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            setTunnelNetworkSettings(settings) { error in
                if let error { reply.resume(throwing: error) }
                else { reply.resume() }
            }
        }
    }

    func setTunnelNetworkSettings(_ settings: TunnelSession, completion: @escaping (Error?) -> Void) {
        let call = Submission(session: settings, callback: completion)
        network.withLock {
            $0.submissions += 1
            $0.pending.append(call)
        }
    }

    func waitForSettings() async throws {
        for _ in 0..<2000 {
            if pending != nil { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        throw URLError(.timedOut)
    }

    func respond(_ success: Bool) {
        let call = network.withLock {
            let request = $0.pending.removeFirst()
            if success { $0.installed = request.session }
            return request
        }
        call.callback(success ? nil : URLError(.cannotConnectToHost))
    }
}

enum FakeCore {
    struct State {
        var config = ""
        var starts: [String] = []
    }
    static let state = OSAllocatedUnfairLock(initialState: State())
    static var config: String { state.withLock { $0.config } }
    static var starts: [String] { state.withLock { $0.starts } }
}

func XrayIsRunning() -> Bool { !FakeCore.config.isEmpty }
func XrayCheckConfig(_ text: String, _ error: inout NSError?) -> Bool { text != "bad-config" }
func XrayPrepareLog(_ path: String, _ error: inout NSError?) {}
func XrayStart(_ text: String, _ fd: Int, _ folder: String, _ memory: Int, _ error: inout NSError?) -> Bool {
    FakeCore.state.withLock {
        $0.starts.append(text)
        guard text != "bad-start" else { return false }
        $0.config = text
        return true
    }
}
func XrayStop(_ error: inout NSError?) { FakeCore.state.withLock { $0.config = "" } }
func XrayUplinkTotal() -> Int64 { 0 }
func XrayDownlinkTotal() -> Int64 { 0 }
func XrayObservation() -> String { "[]" }
func XrayVersion() -> String { "mock" }
