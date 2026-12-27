import SwiftUI

/// Only canonical origins reach the disclosure. The source and destination
/// paths can each carry a secret, including when a redirect is relative.
struct SubscriptionRedirectNotice: View {
    @Environment(Loc.self) private var loc
    let issue: SubscriptionRedirectIssue
    let allow: () -> Void

    var body: some View {
        Section {
            switch issue {
            case let .approvalRequired(origin, destination):
                Label(loc.north("Review the new destination", "Проверьте новый адрес"),
                      systemImage: "exclamationmark.shield")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: origin)
                    Image(systemName: "arrow.down")
                    Text(verbatim: destination).bold()
                }
                .font(.system(.footnote, design: .monospaced))
                .environment(\.layoutDirection, .leftToRight)
                .fixedSize(horizontal: false, vertical: true)
                Text(loc.north(
                    "The new address may receive your subscription key now and on future updates. Device ID headers are removed. Only allow an address you trust.",
                    "Новый адрес может получить ключ подписки сейчас и при следующих обновлениях. Заголовки с идентификатором устройства удаляются. Разрешайте переход только на знакомый адрес."))
                    .font(.footnote)
                Button(loc.north("Allow for this subscription and retry",
                                 "Разрешить для этой подписки и повторить"), action: allow)
                    .disabled(!PanelPermissions.valid(destination))
            case .blocked:
                Label(loc.north("Unsafe redirect blocked. Check the subscription address.",
                                "Небезопасный переход заблокирован. Проверьте адрес подписки."),
                      systemImage: "hand.raised")
            case .tooMany:
                Label(loc.north("Update stopped after five redirects.",
                                "Обновление остановлено после пяти перенаправлений."),
                      systemImage: "arrow.triangle.2.circlepath")
            }
        }
    }
}
