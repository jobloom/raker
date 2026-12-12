import SystemKit

extension AppModel {
    /// Opens what a clicked notification is about, in Raker's window. The app hands over the
    /// route the notification carries, whichever notification it was (`NotificationRoute`).
    public func follow(_ route: NotificationRoute) {
        showMainWindow()
        open(route)
    }

    /// Shows what the route leads to, in the window that's open.
    func open(_ route: NotificationRoute) {
        switch route {
        case .mainWindow:
            return
        case .leftovers(let appName, let bundleID, let trashedPath):
            reviewLeftovers(ofTrashedAppAt: trashedPath, bundleID: bundleID, name: appName)
        }
    }
}
