import AppKit
import Foundation
import ServiceManagement

/// Whether Raker opens when the person logs in.
public enum LoginItemState: Sendable, Equatable {
    case off
    case on
    /// Registered, but the person has to allow it in System Settings → General → Login Items.
    case needsApproval
}

/// Opens Raker at login, or stops doing so.
@MainActor
public protocol LoginItemControlling: AnyObject {
    var state: LoginItemState { get }
    func setEnabled(_ enabled: Bool) throws
    /// Opens System Settings → General → Login Items, where the person allows or removes it.
    func openSystemSettings()
}

/// Raker itself as a login item, through `SMAppService.mainApp`: it appears under Open at Login
/// in System Settings, where the person can also remove it. This works with the self-signed
/// development build: registering, the status, a rebuild signed with the same identity and
/// unregistering were all checked on the owner's Mac (docs/storage-monitor.md).
@MainActor
public final class LoginItem: LoginItemControlling {
    public init() {}

    /// Off without asking macOS when Raker isn't running as Raker.app.
    public var state: LoginItemState {
        guard Self.canOpenAtLogin(Bundle.main.bundleURL) else { return .off }
        switch SMAppService.mainApp.status {
        case .enabled: return .on
        case .requiresApproval: return .needsApproval
        case .notRegistered, .notFound: return .off
        @unknown default: return .off
        }
    }

    public func setEnabled(_ enabled: Bool) throws {
        guard Self.canOpenAtLogin(Bundle.main.bundleURL) else { throw LoginItemError.needsApp }
        if enabled {
            try SMAppService.mainApp.register()
        } else if state != .off {
            try SMAppService.mainApp.unregister()
        }
    }

    public func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// Only an app bundle can open at login. The bare executable `swift run` starts and the test
    /// runner aren't one, so they never ask macOS about login items, let alone register.
    nonisolated static func canOpenAtLogin(_ bundleURL: URL) -> Bool {
        bundleURL.pathExtension == "app"
    }

    /// Whether macOS opened Raker because the person logged in. macOS marks the open-application
    /// event of a login item this way; read it once launching has finished, while that event is
    /// still the current one.
    public static func launchedAtLogin(_ event: NSAppleEventDescriptor? = NSAppleEventManager.shared().currentAppleEvent) -> Bool {
        guard let event, event.eventClass == kCoreEventClass, event.eventID == kAEOpenApplication else { return false }
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }
}

public enum LoginItemError: LocalizedError, Equatable {
    /// The bare executable that `swift run` starts can't be a login item.
    case needsApp

    public var errorDescription: String? {
        switch self {
        case .needsApp: "Opening at login works only in Raker.app, not when Raker runs from the command line."
        }
    }
}
