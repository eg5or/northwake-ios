import Foundation
#if os(iOS)
import UIKit
import UniformTypeIdentifiers
#endif

/// Apply the expiry to this pasteboard item. A timer clearing the whole
/// pasteboard could erase something copied subsequently in a different app.
enum PrivateClipboard {
    static func write(_ value: String, now: Date = Date(),
                      using writer: (_ text: String, _ localOnly: Bool, _ expires: Date) -> Void) {
        guard !value.isEmpty else { return }
        writer(value, true, now.addingTimeInterval(60))
    }

    #if os(iOS)
    @MainActor
    static func copy(_ value: String) {
        write(value) { text, localOnly, expires in
            UIPasteboard.general.setItems(
                [[UTType.utf8PlainText.identifier: text]],
                options: [.localOnly: localOnly, .expirationDate: expires])
        }
    }
    #endif
}
