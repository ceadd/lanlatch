import Foundation
import UserNotifications

/// Posts user notifications through the Notification Center, shown as banners even while LanLatch is frontmost.
public struct Notifier: Sendable {
    private static let presenter = ForegroundPresenter()

    public init() {}

    /// Asks once; macOS answers at once, without asking the user, once they have decided.
    public func requestAuthorization() async -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = Self.presenter
        return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    }

    /// False when notifications for LanLatch are turned off in System Settings › Notifications.
    public func isAllowed() async -> Bool {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        return status == .authorized || status == .provisional
    }

    /// LanLatch's page in System Settings › Notifications.
    public static let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=app.lanlatch.LanLatch")!

    /// Posting again with the same `identifier` replaces the earlier notification (one per server, so
    /// "Switching…" becomes "Switched" instead of piling up).
    public func post(title: String, body: String, identifier: String = UUID().uuidString) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }
}

/// Without a delegate, notifications posted while the app is active are dropped.
private final class ForegroundPresenter: NSObject, UNUserNotificationCenterDelegate, Sendable {
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}
