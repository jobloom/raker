import Foundation
import RakerModel
import UserNotifications

public protocol StorageNotifying: Sendable {
    func requestPermission() async throws -> Bool
    func sendLowSpace(_ sample: StorageObservation) async throws
}

public struct StorageNotifications: StorageNotifying {
    public init() {}

    public func requestPermission() async throws -> Bool {
        guard Bundle.main.bundleURL.pathExtension == "app" else { throw StorageMonitorError.bundleRequired }
        return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    public func sendLowSpace(_ sample: StorageObservation) async throws {
        guard Bundle.main.bundleURL.pathExtension == "app" else { throw StorageMonitorError.bundleRequired }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
            throw StorageMonitorError.notificationsDenied
        }
        let content = UNMutableNotificationContent()
        content.title = "Storage is running low"
        let bytes = ByteCountFormatter.string(
            fromByteCount: Int64(clamping: sample.space.availableIncludingPurgeable), countStyle: .file)
        content.body =
            "\(sample.name) has \(bytes) available, including purgeable space. Open Raker to review your storage."
        content.sound = .default
        // A fixed identifier replaces this monitor's previous request, not other app notifications.
        try await center.add(UNNotificationRequest(identifier: "raker.low-storage", content: content, trigger: nil))
    }
}
