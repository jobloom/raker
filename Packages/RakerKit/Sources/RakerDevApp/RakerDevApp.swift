import AppKit
import AppShell
import SwiftUI
import UserNotifications

/// Development runner for the SwiftUI shell, until the Xcode app target exists.
/// `Scripts/run-dev-app.sh` wraps it in an app bundle so macOS treats it as a normal app.
@main
struct RakerDevApp: App {
    @NSApplicationDelegateAdaptor(DevAppDelegate.self) private var appDelegate
    private let model = AppModel.live()

    var body: some Scene {
        RakerScenes(model: model, onMainWindowAppear: {
            appDelegate.model = model
        })
    }
}

@MainActor
final class DevAppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var model: AppModel?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Set before launching finishes, so clicking a notification that opens Raker reaches it.
        // Only an app bundle has a notification center; the bare executable stops when asked.
        if Bundle.main.bundleURL.pathExtension == "app" {
            UNUserNotificationCenter.current().delegate = self
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // SwiftPM and debugger launches have no app bundle to supply a Dock icon.
        if Bundle.main.bundleURL.pathExtension != "app" {
            NSApp.setActivationPolicy(.regular)
            if let url = Bundle.module.url(forResource: "Raker", withExtension: "icns"),
               let icon = NSImage(contentsOf: url) {
                NSApp.applicationIconImage = icon
            }
        }
        NSApp.activate()
    }

    /// Shows the low-space notification while Raker is in front, too.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    /// Clicking the notification opens Raker's window, also when Raker is only in the menu bar.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        await MainActor.run { self.model?.showMainWindow() }
    }

    /// With the storage monitor on, closing the last window keeps Raker in the menu bar, without
    /// a Dock icon.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard let model, model.keepRunningInMenuBar() else { return true }
        NSApp.setActivationPolicy(.accessory)
        return false
    }
}
