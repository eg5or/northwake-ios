import SwiftUI

/// Tail of the Xray log. The core runs in the extension, so the log is a file
/// in the shared container that the provider ships back a chunk at a time —
/// and only while this screen is open.
struct LogView: View {
    @Environment(TunnelController.self) private var tunnel
    @Environment(ServerStore.self) private var store
    @Environment(Loc.self) private var loc
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    /// Severity floor. `.none` keeps every line.
    @State private var minimum: LogLevel = .none
    @State private var follow = true

    private var shown: String {
        LogFilter.apply(tunnel.logs, query: query, minimum: minimum)
    }

    var body: some View {
        let text = shown
        let export = LogExport { [log = tunnel.logs, query, minimum, sources = store.subscriptions,
                                  userAgent = store.settings.userAgentOverride] in
            let lines = LogFilter.apply(ExportRedaction.completeLines(log), query: query, minimum: minimum)
            return ExportRedaction.text(lines, knownSecrets: ExportRedaction.knownValues(sources, userAgent))
        }
        NavigationStack {
            VStack(spacing: 0) {
                filterBar(shownCount: count(text), total: count(tunnel.logs))
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        Text(text.isEmpty ? placeholder : text)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(text.isEmpty ? Color.secondary : .primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            // The system selection menu would copy the raw log.
                            .textSelection(.disabled)
                            .privacySensitive()
                            .padding(12)
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .onChange(of: tunnel.logs) { _, _ in
                        guard follow else { return }
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                    .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
                }
            }
            .navigationTitle(loc("Log"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(loc("Done")) { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        PrivateClipboard.copy(export.cleaned())
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .accessibilityLabel(loc.north("Copy redacted log", "Скопировать очищенный журнал"))
                    .disabled(text.isEmpty)

                    ShareLink(item: export, preview: SharePreview(Text(loc("Log")))) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel(loc.north("Share redacted log", "Поделиться очищенным журналом"))
                    .disabled(text.isEmpty)

                    Button {
                        tunnel.clearLogs()
                    } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel(loc("Clear"))
                    .disabled(tunnel.logs.isEmpty)
                }
            }
            .onAppear { tunnel.wantsLog = true }
            .onDisappear { tunnel.wantsLog = false }
        }
    }

    private var placeholder: String {
        if !tunnel.isConnected { return loc("The log is written while the tunnel is up.") }
        return tunnel.logs.isEmpty ? loc("No logs yet.") : loc("Nothing matches the filter.")
    }

    private func filterBar(shownCount: Int, total: Int) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(loc("Filter"), text: $query)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.12)))

            Menu {
                Picker(loc("Severity"), selection: $minimum) {
                    Text(loc("All")).tag(LogLevel.none)
                    Text(loc("Info")).tag(LogLevel.info)
                    Text(loc("Warning")).tag(LogLevel.warning)
                    Text(loc("Error")).tag(LogLevel.error)
                }
                Toggle(loc("Follow"), isOn: $follow)
            } label: {
                Image(systemName: minimum == .none
                      ? "line.3.horizontal.decrease.circle"
                      : "line.3.horizontal.decrease.circle.fill")
            }

            Text(verbatim: "\(shownCount)/\(total)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func count(_ text: String) -> Int {
        text.isEmpty ? 0 : text.split(separator: "\n", omittingEmptySubsequences: true).count
    }
}

/// Defer redaction until a user exports a snapshot. Polling, filtering and
/// scrolling must not run a full credentials scan every second.
private struct LogExport: Transferable {
    let cleaned: @Sendable () -> String

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(exporting: { (item: LogExport) in item.cleaned() })
    }
}

extension ExportRedaction {
    /// Only inspect the in-memory snapshot. Never fetch Keychain items or
    /// generate a device identifier just to produce a report.
    static func knownValues(_ sources: [Subscription], _ userAgent: String) -> [String] {
        var values = [userAgent]
        var extras = Set<String>()
        for source in sources {
            values.append(source.name)
            if let agent = source.userAgentOverride { values.append(agent) }
            if let url = source.url { values += linkSecrets(url) }
            values += source.declaredGroups.map(\.name)
            for server in source.servers {
                for node in [server] + (server.alternates ?? []) {
                    let entries: [String?] = [
                        node.name, node.address, node.host, node.sni, node.uuid, node.password,
                        node.publicKey, node.privateKey, node.peerPublicKey, node.presharedKey,
                        node.obfsPassword, node.shortId, node.serviceName, node.spiderX,
                    ]
                    values.append(contentsOf: entries.compactMap { $0 })
                    if let path = node.path { values += linkSecrets(path) }
                    if let extra = node.xhttpExtra, extras.insert(extra).inserted {
                        values += headerSecrets(extra)
                    }
                }
            }
        }
        return values
    }
}
