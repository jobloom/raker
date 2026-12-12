import AppKit

/// Quits apps before they're uninstalled: politely first, as choosing Quit in the app does, so
/// it can save its work, and by force only when the person says so. Tests use a fake.
@MainActor
public protocol RunningAppControlling: AnyObject {
    func isRunning(bundleID: String) -> Bool
    /// Asks every running copy of the app to quit. False when none could be asked.
    func askToQuit(bundleID: String) -> Bool
    /// Stops every running copy of the app at once; anything it hasn't saved is lost.
    func forceQuit(bundleID: String) -> Bool
}

/// The apps running in the person's session, through `NSRunningApplication`.
@MainActor
public final class RunningApps: RunningAppControlling {
    public init() {}

    public func isRunning(bundleID: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    public func askToQuit(bundleID: String) -> Bool {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        return running.reduce(false) { $1.terminate() || $0 }
    }

    public func forceQuit(bundleID: String) -> Bool {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        return running.reduce(false) { $1.forceTerminate() || $0 }
    }
}
