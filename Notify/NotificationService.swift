import Foundation
import HerdrKit
import UserNotifications
import WidgetKit

/// Turns the generic "An agent needs you" push into the real one: decrypts the payload with
/// the phone's notify key (Secure Enclave, ML-KEM-1024), sets the title, the question and the
/// lock-screen buttons. If anything fails, the generic text stays.
final class NotificationService: UNNotificationServiceExtension {
    private var handler: ((UNNotificationContent) -> Void)?
    private var fallback: UNNotificationContent?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        handler = contentHandler
        fallback = request.content
        // APNs reached this phone: noted first, even for one that can't be opened (`PushRepair`).
        PushRepair.AlertLog().record(nowMs: UInt64(Date().timeIntervalSince1970 * 1000))
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent,
              let sealed = content.userInfo["h"] as? [String: Any],
              let message = try? PushSeal.open(sealed, decapsulate: { try NotifyKey.decapsulate($0, accessGroup: SharedKeychain.group) })
        else {
            contentHandler(request.content)
            return
        }
        content.title = message.title
        content.body = message.shownText
        content.categoryIdentifier = message.category
        content.threadIdentifier = message.isNote && message.terminal.isEmpty ? "notes" : message.core + "/" + message.terminal
        if let json = try? JSONEncoder().encode(message), let object = try? JSONSerialization.jsonObject(with: json) {
            content.userInfo["herdr"] = object
        }
        content.userInfo["h"] = nil
        // Before delivery (iOS may end the extension right after it): one small defaults write,
        // moving this agent in the widgets' counts. The app recounts everything when it's in front.
        Self.updateGlance(with: message)
        contentHandler(content)
    }

    private static func updateGlance(with message: PushMessage) {
        let store = GlanceStore()
        var snapshot = store.load() ?? GlanceSnapshot()
        let before = snapshot
        snapshot.apply(message, nowMs: UInt64(Date().timeIntervalSince1970 * 1000))
        guard snapshot != before else { return }
        store.save(snapshot)
        WidgetCenter.shared.reloadAllTimelines()
    }

    override func serviceExtensionTimeWillExpire() {
        if let handler, let fallback { handler(fallback) }
    }
}
