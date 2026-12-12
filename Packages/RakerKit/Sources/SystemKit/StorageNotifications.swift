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

/// Where clicking one of Raker's notifications takes the person. A notification carries it as a
/// value in its `userInfo`, and the app opens it without knowing which notification it was, so a
/// new kind of alert adds a case here and its handling in the app, and nothing else.
public enum NotificationRoute: Codable, Sendable, Hashable {
    /// Raker's window.
    case mainWindow
    /// Leftovers, for an app that was just moved to the Trash: its files, to review.
    case leftovers(appName: String, bundleID: String?, trashedPath: String)
    /// The Overview, scanning this folder, or the whole startup disk at "/": a scan reminder's.
    case scan(path: String)
    /// What Grew, comparing the saved scans of this folder: a scheduled scan's, or a growth alert's.
    case whatGrew(folder: String)

    static let userInfoKey = "raker.route"

    /// The route as a notification's `userInfo` carries it.
    public var userInfo: [String: String] {
        guard let data = try? JSONEncoder().encode(self) else { return [:] }
        return [Self.userInfoKey: String(decoding: data, as: UTF8.self)]
    }

    /// The route a notification carries; nil for one without a route, such as the low-space alert.
    public init?(userInfo: [AnyHashable: Any]) {
        guard let text = userInfo[Self.userInfoKey] as? String,
              let route = try? JSONDecoder().decode(NotificationRoute.self, from: Data(text.utf8))
        else { return nil }
        self = route
    }
}

/// Offers to review what an app left behind once it's moved to the Trash.
public protocol AppTrashNotifying: Sendable {
    /// Asks macOS to let Raker show notifications; macOS asks the person only the first time.
    func requestPermission() async throws -> Bool
    /// "Slack moved to the Trash. Review its leftovers?", which opens `route` when clicked.
    func showAppMovedToTrash(appName: String, route: NotificationRoute) async throws
}

/// Scan reminders, what a scheduled scan found, and growth alerts. None of them removes anything.
public protocol ScheduleNotifying: Sendable {
    /// Asks macOS to let Raker show notifications; macOS asks the person only the first time.
    func requestPermission() async throws -> Bool
    /// Shows a notification that opens `route` when clicked. One with the same `identifier`
    /// that's still listed is replaced, so a weekly reminder never piles up.
    func showSchedule(identifier: String, title: String, body: String, route: NotificationRoute) async throws
}

public struct StorageNotifications: StorageNotifying, AppTrashNotifying, ScheduleNotifying {
    static let identifier = "raker.low-space"
    static let appTrashedIdentifier = "raker.app-trashed"
    static let scheduleIdentifier = "raker.schedule"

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

    public func showAppMovedToTrash(appName: String, route: NotificationRoute) async throws {
        guard Self.isAppBundle else { throw StorageMonitorError.notificationsNeedApp }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
            throw StorageMonitorError.notificationsDenied
        }
        let content = UNMutableNotificationContent()
        content.title = "\(appName) moved to the Trash"
        content.body = "Review its leftovers?"
        content.userInfo = route.userInfo
        // One per app: moving it again replaces the notification instead of adding another.
        let identifier = Self.appTrashedIdentifier + "." + appName
        try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }

    public func showSchedule(identifier: String, title: String, body: String, route: NotificationRoute) async throws {
        guard Self.isAppBundle else { throw StorageMonitorError.notificationsNeedApp }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
            throw StorageMonitorError.notificationsDenied
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.userInfo = route.userInfo
        try await center.add(UNNotificationRequest(
            identifier: Self.scheduleIdentifier + "." + identifier, content: content, trigger: nil))
    }

    /// Notifications need an app bundle; the bare executable that `swift run` starts has none,
    /// and asking for the notification center there stops the process.
    private static var isAppBundle: Bool { Bundle.main.bundleURL.pathExtension == "app" }
}
