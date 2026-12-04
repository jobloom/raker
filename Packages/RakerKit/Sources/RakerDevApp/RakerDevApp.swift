import AppKit
import AppShell
import SwiftUI
import UserNotifications

/// Development runner for the SwiftUI shell, until the Xcode app target exists.
/// `Scripts/run-dev-app.sh` wraps it in an app bundle so macOS treats it as a normal app.
@main
struct RakerDevApp: App {
    @NSApplicationDelegateAdaptor(DevAppDelegate.self) private var appDelegate
    private let model = AppModel()

    var body: some Scene {
        RakerScenes(model: model, onMainWindowAppear: {
            appDelegate.model = model
        })
    }
}

@MainActor
final class DevAppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var model: AppModel?
    func applicationDidFinishLaunching(_ notification: Notification) {
        // SwiftPM and debugger launches have no app bundle to supply a Dock icon.
        if Bundle.main.bundleURL.pathExtension != "app" {
            NSApp.setActivationPolicy(.regular)
            if let url = Bundle.module.url(forResource: "Raker", withExtension: "icns"),
               let icon = NSImage(contentsOf: url) {
                NSApp.applicationIconImage = icon
            }
        }
        if Bundle.main.bundleURL.pathExtension == "app" {
            UNUserNotificationCenter.current().delegate = self
        }
        NSApp.activate()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        if model?.storageMonitor.state.enabled == true && model?.storageMonitor.isAvailable == true {
            model?.releaseIdleScanDetails()
            NSApp.setActivationPolicy(.accessory)
            return false
        }
        return true
    }
}
