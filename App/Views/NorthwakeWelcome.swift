import SwiftUI

extension Loc {
    /// Follow the app's chosen language even if it differs from iOS.
    func north(_ english: String, _ russian: String) -> String {
        let useRussian = language == .ru ||
            (language == .system && Locale.preferredLanguages.first?.hasPrefix("ru") == true)
        return useRussian ? russian : english
    }
}

struct NorthwakeWelcome: View {
    @Environment(Loc.self) private var loc
    let add: () -> Void

    var body: some View {
        VStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 16) {
                Image("NorthwakeMark")
                    .resizable()
                    .frame(width: 76, height: 76)
                    .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
                    .accessibilityHidden(true)
                Text(loc.north("Connect your provider", "Подключи свой VPN"))
                    .font(.title.bold())
                Text(loc.north(
                    "Add your subscription URL to import all supported servers and keep the list up to date.",
                    "Добавь ссылку на подписку. Northwake загрузит все поддерживаемые серверы и будет обновлять список."
                ))
                .font(.body)
                .foregroundStyle(.white.opacity(0.82))
                .fixedSize(horizontal: false, vertical: true)
                Button(action: add) {
                    Label(loc.north("Add subscription", "Добавить подписку"), systemImage: "plus.circle.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 34)
                        .foregroundStyle(Color(red: 0.02, green: 0.09, blue: 0.17))
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.35, green: 0.96, blue: 0.87))
            }
            .foregroundStyle(.white)
            .padding(24)
            .background(
                LinearGradient(colors: [Color(red: 0.07, green: 0.25, blue: 0.33),
                                        Color(red: 0.04, green: 0.09, blue: 0.19)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: 28, style: .continuous)
            )
            .accessibilityElement(children: .contain)

            Label(loc.north("You can also scan a QR code or paste a server configuration.",
                            "Можно отсканировать QR-код или вставить конфигурацию сервера."),
                  systemImage: "qrcode.viewfinder")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.horizontal)
        }
        .frame(maxWidth: 540)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
    }
}
