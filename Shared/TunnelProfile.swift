import Darwin
import Foundation

/// A single, atomically replaced document prevents a new engine configuration
/// from being paired with the previous server's DNS and routing parameters.
/// A staged switch is never a recovery source until the provider accepts it.
struct TunnelProfile: Sendable {
    enum Failure: Error { case invalid, superseded }

    private struct Document: Codable {
        let version: Int
        let session: TunnelSession
        let configJSON: String
    }

    let session: TunnelSession
    let configJSON: String
    private var fromStage = false

    init(session: TunnelSession, configJSON: String) {
        self.session = session
        self.configJSON = configJSON
    }

    private static let activeFile = "tunnel-profile.json"
    static let launchRevision = "northwakeProfileRevision"
    private static let pendingPrefix = "tunnel-pending-"

    private static func file(_ id: UUID) -> String { pendingPrefix + id.uuidString + ".json" }

    private static func pending(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { name in
            guard name.hasPrefix(pendingPrefix), name.hasSuffix(".json") else { return false }
            let raw = name.dropFirst(pendingPrefix.count).dropLast(5)
            return UUID(uuidString: String(raw)) != nil
        }
    }

    var stillPending: Bool {
        guard fromStage, let id = session.revision else { return !fromStage }
        return FileManager.default.fileExists(
            atPath: AppGroup.supportDirectory.appendingPathComponent(Self.file(id)).path)
    }

    /// Settings launches have no pending file to revoke. The saved document
    /// can change while iOS applies routes, including a legacy pair without IDs.
    func stillConfirmed(in directory: URL = AppGroup.supportDirectory) -> Bool {
        guard !fromStage, let current = try? Self.load(in: directory) else { return false }
        let saved = current.session
        return session.revision == saved.revision && session.serverID == saved.serverID
            && session.sameNetwork(as: saved) && session.serverAddress == saved.serverAddress
            && session.serverName == saved.serverName && session.maxMemoryMB == saved.maxMemoryMB
            && configJSON.utf8.elementsEqual(current.configJSON.utf8)
    }

    private static let legacyConfig = "xray-config.json"
    private static let legacySession = "session.json"

    private static func read(_ file: URL) throws -> Self {
        let document = try JSONDecoder().decode(Document.self, from: Data(contentsOf: file))
        guard document.version == 1, document.session.revision != nil,
              document.session.serverID != nil, !document.configJSON.isEmpty else { throw Failure.invalid }
        return Self(session: document.session, configJSON: document.configJSON)
    }

    private static func legacy(in directory: URL) throws -> Self {
        let session = try JSONDecoder().decode(TunnelSession.self,
            from: Data(contentsOf: directory.appendingPathComponent(legacySession)))
        let data = try Data(contentsOf: directory.appendingPathComponent(legacyConfig))
        guard session.revision == nil, !data.isEmpty,
              let json = String(data: data, encoding: .utf8) else { throw Failure.invalid }
        return Self(session: session, configJSON: json)
    }

    static func load(in directory: URL = AppGroup.supportDirectory) throws -> Self {
        do {
            return try read(directory.appendingPathComponent(activeFile))
        } catch CocoaError.fileReadNoSuchFile {
            // Older versions wrote two files. Never silently replace a
            // damaged or protected new document with a stale legacy pair.
            return try legacy(in: directory)
        }
    }

    static func staged(for revision: UUID?, in directory: URL = AppGroup.supportDirectory) throws -> Self {
        guard let revision else {
            guard !FileManager.default.fileExists(atPath: directory.appendingPathComponent(activeFile).path)
            else { throw Failure.superseded }
            return try legacy(in: directory)
        }
        var candidate = try read(directory.appendingPathComponent(file(revision)))
        guard candidate.session.revision == revision else { throw Failure.superseded }
        candidate.fromStage = true
        return candidate
    }

    private func write(to file: URL) throws {
        guard session.revision != nil, session.serverID != nil, !configJSON.isEmpty else {
            throw Failure.invalid
        }
        let document = Document(version: 1, session: session, configJSON: configJSON)
        try JSONEncoder().encode(document).write(to: file,
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var target = file
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try? target.setResourceValues(attributes)
    }

    /// One writer (the app's main actor), one unique name per attempt.
    /// Discarding an obsolete request cannot remove a newer request's data.
    func stage(in directory: URL = AppGroup.supportDirectory) throws {
        guard let id = session.revision else { throw Failure.invalid }
        let name = Self.file(id)
        let previous = try Self.pending(in: directory)
        guard !previous.contains(name) else { throw Failure.invalid }
        try write(to: directory.appendingPathComponent(name))
        do {
            for old in previous {
                do { try FileManager.default.removeItem(at: directory.appendingPathComponent(old)) }
                catch CocoaError.fileNoSuchFile { continue }
            }
        } catch {
            Self.discard(id, in: directory)
            throw error
        }
    }

    func commit(in directory: URL = AppGroup.supportDirectory) throws {
        if session.revision == nil && session.serverID == nil { return } // Legacy reload.
        let active = directory.appendingPathComponent(Self.activeFile)
        if fromStage, let id = session.revision {
            // The provider publishes the very file it verified, never a
            // rewritten copy. A concurrent cancellation unlinks this name.
            // Only one of rename/unlink can succeed, even across processes.
            let source = directory.appendingPathComponent(Self.file(id))
            guard rename(source.path, active.path) == 0 else { throw Failure.superseded }
        } else {
            try write(to: active)
        }
        for name in [Self.legacyConfig, Self.legacySession] {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    static func discard(_ revision: UUID, in directory: URL = AppGroup.supportDirectory) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(file(revision)))
    }

    /// Called only after iOS confirms removal of its VPN profile. Leave
    /// subscriptions, imported nodes, geodata and user settings in place.
    static func removeGenerated(in directory: URL = AppGroup.supportDirectory) throws {
        var failure: Error?
        let generated = [activeFile, legacyConfig, legacySession, "last-error.txt", "xray.log"]
        for name in generated + (try pending(in: directory)) {
            do {
                try FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            } catch CocoaError.fileNoSuchFile { continue }
            catch { failure = error }
        }
        if let failure { throw failure }
    }
}

/// A submitted switch is an intent, not evidence that the tunnel changed.
/// Only a running provider acknowledging this exact revision can confirm it.
struct TunnelSwitch: Equatable, Sendable {
    let serverID: UUID
    let revision: UUID

    func accepted(_ status: TunnelStatus?) -> Bool {
        guard let status else { return false }
        return status.running && status.lastError == nil
            && status.serverID == serverID && status.revision == revision
    }
}
