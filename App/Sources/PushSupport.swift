import Foundation
import HerdrKit
import UIKit
import UserNotifications

/// Owns the app model so notification taps and the push token reach it, even when a
/// notification button is what launched the app.
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate, @preconcurrency UNUserNotificationCenterDelegate {
    /// Built on first use, so a launch for the demo never makes it (no key, relay or push).
    private var made: AppModel?
    var model: AppModel {
        if let made { return made }
        let model = AppModel()
        made = model
        return model
    }
    let demo = DemoSession()

    /// The real model if it has been made (the demo's launch never makes it).
    var existingModel: AppModel? { made }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories(PushCategories.all)
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        Diagnostics.note("push: registered with APNs (\(PushEnvironment.current))")
        // A launch for the demo never registers for push, so this isn't reached; never hand it on.
        guard !demo.launchedWithSwitch else { return }
        model.pushTokenArrived(hex)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Diagnostics.note("push: APNs registration failed: \(error)")
    }

    /// In the app already: the list and the slide-in banner show a connected machine's agents, so
    /// the system banner would only repeat them (`PushMessage.quietInApp`). Notes, and agents on a
    /// machine not connected right now, still show.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let info = notification.request.content.userInfo
        // The demo shows no real notification, and never asks the real model (it may be paused).
        if demo.model != nil { return [] }
        // Truly in use: not behind Notification Center, the app switcher or a call.
        if UIApplication.shared.applicationState == .active, let object = info["herdr"], let data = try? JSONSerialization.data(withJSONObject: object),
           let message = try? JSONDecoder().decode(PushMessage.self, from: data),
           message.quietInApp(agentShownInApp: model.showsInApp(message)) {
            return []
        }
        return [.banner, .list, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        // Nothing a real notification asks for runs while the demo does: the real model stays paused
        // (its key forgotten, no Face ID), whether or not it was ever made. A lock-screen button
        // never fails silently, so say why nothing was answered.
        let answers = response.actionIdentifier != UNNotificationDefaultActionIdentifier && response.actionIdentifier != PushCategories.open
        switch Demo.notificationGate(demoRunning: demo.model != nil, answers: answers) {
        case .proceed: break
        case .ignore: return
        case .tellNotAnswered:
            LocalNotice.post(DemoSession.notAnsweredNotice)
            return
        }
        let info = response.notification.request.content.userInfo
        guard let object = info["herdr"], let data = try? JSONSerialization.data(withJSONObject: object),
              let message = try? JSONDecoder().decode(PushMessage.self, from: data) else {
            // The notification couldn't be read on the phone: never act on it blind.
            if response.actionIdentifier != UNNotificationDefaultActionIdentifier {
                model.lastError = "That notification couldn't be read, so nothing was answered. Open the agent in Kelpie."
            }
            return
        }
        let action: PushAction = switch response.actionIdentifier {
        case PushCategories.approve: .approve
        case PushCategories.deny: .deny
        case PushCategories.reply: .reply((response as? UNTextInputNotificationResponse)?.userText ?? "")
        default: .open
        }
        await model.handle(action, for: message)
    }
}

/// A local notification with the text alone.
enum LocalNotice {
    static func post(_ text: String) {
        let content = UNMutableNotificationContent()
        content.title = "Kelpie"
        content.body = text
        let request = UNNotificationRequest(identifier: "answer-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { Diagnostics.note("push: local notification failed: \(error)") }
        }
    }
}

enum PushAction: Equatable {
    case approve, deny, open
    case reply(String)
}

/// The lock-screen buttons. Approve, Deny and Reply need the phone unlocked (Face ID) and
/// open the app, which unlocks the SSH key and checks the prompt is still the one shown
/// before typing anything.
enum PushCategories {
    static let approve = "HERDR_APPROVE"
    static let deny = "HERDR_DENY"
    static let reply = "HERDR_REPLY"
    static let open = "HERDR_OPEN"

    static var all: Set<UNNotificationCategory> {
        let approve = UNNotificationAction(identifier: approve, title: "Approve", options: [.authenticationRequired, .foreground],
                                           icon: UNNotificationActionIcon(systemImageName: "checkmark.circle"))
        let deny = UNNotificationAction(identifier: deny, title: "Deny", options: [.authenticationRequired, .destructive, .foreground],
                                        icon: UNNotificationActionIcon(systemImageName: "xmark.circle"))
        let open = UNNotificationAction(identifier: open, title: "Open in Kelpie", options: [.foreground],
                                        icon: UNNotificationActionIcon(systemImageName: "terminal"))
        let reply = UNTextInputNotificationAction(identifier: reply, title: "Reply", options: [.authenticationRequired, .foreground],
                                                  textInputButtonTitle: "Send", textInputPlaceholder: "Answer")
        return [
            UNNotificationCategory(identifier: "HERDR_PERMISSION", actions: [approve, deny, open], intentIdentifiers: []),
            UNNotificationCategory(identifier: "HERDR_QUESTION", actions: [reply, open], intentIdentifiers: []),
            UNNotificationCategory(identifier: "HERDR_INFO", actions: [open], intentIdentifiers: []),
        ]
    }
}

/// Which APNs host this build's push token belongs to.
enum PushEnvironment {
    /// TestFlight and App Store builds carry no provisioning profile and use production;
    /// development builds name their environment in the embedded profile.
    static let current: String = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .isoLatin1) else { return "production" }
        guard let start = text.range(of: "<plist"), let end = text.range(of: "</plist>") else { return "production" }
        let plistText = String(text[start.lowerBound..<end.upperBound])
        guard let plist = try? PropertyListSerialization.propertyList(from: Data(plistText.utf8), format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let aps = entitlements["aps-environment"] as? String else { return "production" }
        return aps == "development" ? "sandbox" : "production"
    }()
}
