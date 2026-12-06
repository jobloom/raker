import Foundation
import RakerModel
import UserNotifications

/// Shows the storage monitor's notifications.
public protocol StorageNotifying: Sendable {
    /// Asks macOS to let Raker show notifications. macOS asks the person only the first time;
    /// call this only when they turn notifications on.
    func requestPermission() async throws -> Bool
    /// Shows the low-space notification, replacing an earlier one that's still listed.
    func showLowSpace(title: String, body: String) async throws
}

public struct StorageNotifications: StorageNotifying {
    static let identifier = "raker.low-space"

    public init() {}

    public func requestPermission() async throws -> Bool {
        guard Self.isAppBundle else { throw StorageMonitorError.notificationsNeedApp }
        return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    public func showLowSpace(title: String, body: String) async throws {
        guard Self.isAppBundle else { throw StorageMonitorError.notificationsNeedApp }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
            throw StorageMonitorError.notificationsDenied
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        try await center.add(UNNotificationRequest(identifier: Self.identifier, content: content, trigger: nil))
    }

    /// Notifications need an app bundle; the bare executable that `swift run` starts has none,
    /// and asking for the notification center there stops the process.
    private static var isAppBundle: Bool { Bundle.main.bundleURL.pathExtension == "app" }
}
