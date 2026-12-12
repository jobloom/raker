import AppKit
import AppShell
import SwiftUI
import SystemKit
import UserNotifications

/// Development runner for the SwiftUI shell, until the Xcode app target exists.
/// `Scripts/run-dev-app.sh` wraps it in an app bundle so macOS treats it as a normal app.
@main
struct RakerDevApp: App {
    @NSApplicationDelegateAdaptor(DevAppDelegate.self) private var appDelegate

    var body: some Scene {
        RakerScenes(model: appDelegate.model)
    }
}

@MainActor
final class DevAppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    /// The app's model, here so that Raker opened at login, which shows no window, still has it
    /// for notification clicks and the menu bar.
    let model: AppModel

    override init() {
        model = AppModel.live()
        super.init()
    }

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
        // Opened at login (Settings → Storage Monitor), macOS opens no window. A window macOS
        // restored, because Raker's was open at logout, stays.
        if LoginItem.launchedAtLogin(), !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) {
            if model.storageMonitor.isEnabled {
                // In the menu bar only, without a Dock icon, until its window is opened.
                NSApp.setActivationPolicy(.accessory)
                return
            }
            // Without the menu bar item, such as when Raker was added to Login Items by hand,
            // open the window an ordinary launch opens, so Raker never runs with nothing on
            // screen. SwiftUI opens its first window when asked for an untitled one.
            _ = NSApp.delegate?.applicationOpenUntitledFile?(NSApp)
        }
        NSApp.activate()
    }

    /// Shows Raker's notifications while Raker is in front, too.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    /// Clicking a notification opens Raker's window, also when Raker is only in the menu bar,
    /// opened at login: the menu bar item hands the model a way to open one as soon as it's drawn.
    /// The window then shows what the notification carries a route to, such as the leftovers of
    /// an app moved to the Trash; one without a route, such as the low-space alert, just opens it.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let route = NotificationRoute(userInfo: response.notification.request.content.userInfo) ?? .mainWindow
        await MainActor.run { self.model.follow(route) }
    }

    /// With the storage monitor on, closing the last window keeps Raker in the menu bar, without
    /// a Dock icon.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard model.keepRunningInMenuBar() else { return true }
        NSApp.setActivationPolicy(.accessory)
        return false
    }
}
