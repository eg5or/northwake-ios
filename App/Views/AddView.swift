import SwiftUI
import PhotosUI

/// The single "add something" screen.
///
/// There is deliberately no subscription-vs-link choice: the user pastes,
/// scans or picks whatever they have and `AddInputClassifier` works out which
/// it is. The sheet just reports what it found and does the right thing.
struct AddView: View {
    @Environment(ServerStore.self) private var store
    @Environment(SubscriptionUpdates.self) private var updates
    @Environment(Loc.self) private var loc
    @Environment(\.dismiss) private var dismiss

    @State private var text = ""
    @State private var nameText = ""
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showScanner = false
    @State private var photoItem: PhotosPickerItem?

    @State private var importTask: Task<Void, Never>?
    @State private var review: RedirectReview?

    private struct RedirectReview {
        let id = UUID()
        let requestID: UUID?
        let input: String
        let intent: SubscriptionUpdates.Intent
        let approvals: [String]
        let issue: SubscriptionRedirectIssue
    }

    private var input: AddInput { AddInputClassifier.classify(text) }

    var body: some View {
        // PhotosPicker's label builder is @Sendable, so the localized title has
        // to be resolved here rather than inside the closure.
        let fromImageTitle = loc("From image…")

        return NavigationStack {
            Form {
                Section {
                    TextEditor(text: $text)
                        .disabled(isLoading)
                        .font(.system(.footnote, design: .monospaced))
                        .frame(minHeight: 120)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } header: {
                    Text(loc("Paste a link, subscription URL or config"))
                } footer: {
                    detectionFooter
                }

                if case .subscription(let url) = input {
                    if URL(string: url)?.scheme?.lowercased() == "http" {
                        Section { SubscriptionHTTPWarning() }
                    }
                    Section {
                        TextField(loc("Name (optional)"), text: $nameText)
                            .disabled(isLoading)
                            .autocorrectionDisabled()
                    }
                }

                if let review {
                    SubscriptionRedirectNotice(issue: review.issue) { start(review) }
                }

                Section {
                    Button {
                        showScanner = true
                    } label: {
                        Label(loc("Scan camera"), systemImage: "qrcode.viewfinder")
                    }
                    PhotosPicker(selection: $photoItem, matching: .images) {
                        Label(fromImageTitle, systemImage: "photo")
                    }
                    // A system paste button rather than reading
                    // UIPasteboard ourselves: that would pop the "Allow Paste?"
                    // alert on every tap, and a denied alert looks exactly like
                    // a broken button.
                    HStack {
                        Label(loc("Paste from clipboard"), systemImage: "doc.on.clipboard")
                        Spacer()
                        PasteButton(payloadType: String.self) { strings in
                            guard let pasted = strings.first else { return }
                            append(pasted)
                        }
                        .labelStyle(.iconOnly)
                        .buttonBorderShape(.capsule)
                    }
                }

                .disabled(isLoading)

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(loc("Add"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(loc("Cancel")) { importTask?.cancel(); dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isLoading {
                        ProgressView()
                    } else {
                        Button(loc("Add")) { start() }
                            .disabled(input == .unrecognized || review != nil)
                    }
                }
            }
            .sheet(isPresented: $showScanner) {
                QRScannerView { payload in
                    showScanner = false
                    append(payload)
                }
            }
            .onDisappear { importTask?.cancel() }
            .onChange(of: text) {
                importTask?.cancel()
                review = nil
                errorMessage = nil
            }
            .onChange(of: photoItem) { _, item in
                guard let item else { return }
                Task { await decode(item) }
            }
        }
    }

    /// Live feedback so the user can see the app understood the paste before
    /// committing to it.
    @ViewBuilder
    private var detectionFooter: some View {
        switch input {
        case .servers(let servers, _):
            // Never interpolate a count into a translated noun — plural forms
            // differ per language. "Label: N" reads correctly everywhere.
            Label(servers.count == 1
                  ? "\(loc("Server")): \(servers[0].name)"
                  : "\(loc("Servers found")): \(servers.count)",
                  systemImage: "checkmark.circle")
                .foregroundStyle(.green)
        case .subscription(let url):
            Label("\(loc("Subscription")) · \(URL(string: url).flatMap(PanelTransport.origin) ?? "…")",
                  systemImage: "arrow.down.circle")
                .foregroundStyle(.green)
        case .unrecognized where text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            Text(loc("vless:// · vmess:// · trojan:// · ss:// · wireguard:// · https://…/sub"))
        case .unrecognized:
            Label(loc("Not a link or subscription URL"), systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        }
    }

    private func append(_ payload: String) {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        errorMessage = nil
        text += text.isEmpty ? trimmed : "\n" + trimmed
    }

    private func decode(_ item: PhotosPickerItem) async {
        defer { photoItem = nil }
        guard let data = try? await item.loadTransferable(type: Data.self),
              let image = UIImage(data: data) else {
            errorMessage = loc("Could not read that image.")
            return
        }
        guard let payload = QRCode.decode(from: image) else {
            errorMessage = loc("No QR code found in that image.")
            return
        }
        append(payload)
    }

    private func start(_ decision: RedirectReview? = nil) {
        guard !isLoading, decision?.id == review?.id else { return }
        isLoading = true
        review = nil
        errorMessage = nil
        importTask = Task { await commit(decision) }
    }

    private func commit(_ decision: RedirectReview?) async {
        defer { isLoading = false }
        guard !Task.isCancelled else { return }
        let original = text
        switch input {
        case .servers(let servers, let groups):
            guard decision == nil else { return }
            store.addManualServers(servers, groups: groups)
            dismiss()

        case .subscription(let url):
            let intent = updates.intent(url, in: store)
            var approvals = [String]()
            if let decision {
                guard decision.input.utf8.elementsEqual(original.utf8), decision.intent == intent,
                      decision.intent.link.utf8.elementsEqual(url.utf8),
                      let next = PanelPermissions.destination(for: decision.issue, url: url),
                      !decision.approvals.contains(next) else {
                    errorMessage = loc.north("Settings changed. Add the link again.",
                                             "Настройки изменились. Добавьте ссылку снова.")
                    return
                }
                approvals = decision.approvals + [next]
            }
            do {
                try await updates.add(intent, name: nameText, approvals: approvals,
                                      retryOf: decision?.requestID, importTask: importTask, store: store) { [editor = $text] in
                    !Task.isCancelled && editor.wrappedValue.utf8.elementsEqual(original.utf8)
                }
                dismiss()
            } catch {
                guard !Task.isCancelled, text.utf8.elementsEqual(original.utf8) else { return }
                if let pending = error as? SubscriptionUpdates.ImportRedirect {
                    review = .init(requestID: pending.requestID, input: original, intent: intent,
                                   approvals: approvals, issue: pending.issue)
                } else {
                    switch error {
                    case SubscriptionUpdates.Failure.changed, is CancellationError:
                        errorMessage = loc.north("Import stopped. Review the link and try again.",
                                                 "Импорт остановлен. Проверьте ссылку и повторите.")
                    case SubscriptionUpdates.Failure.deviceLimit:
                        errorMessage = loc.north("Device limit reached.", "Достигнут лимит устройств.")
                    case SubscriptionUpdates.Failure.noServers:
                        errorMessage = loc("The subscription returned no servers.")
                    case PanelTransport.Failure.tooLarge:
                        errorMessage = loc.north("Subscription exceeds 16 MiB.", "Подписка больше 16 МиБ.")
                    case SubscriptionUpdates.Failure.http(let code):
                        errorMessage = loc.north("Subscription request failed", "Ошибка загрузки подписки")
                            + " (HTTP \(code))"
                    default:
                        errorMessage = loc.north("Could not import. Check the link and retry.",
                                                 "Не удалось импортировать. Проверьте ссылку и повторите.")
                    }
                }
            }

        case .unrecognized:
            errorMessage = loc("Not a link or subscription URL")
        }
    }
}
