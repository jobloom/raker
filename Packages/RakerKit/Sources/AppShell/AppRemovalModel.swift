import AppCatalog
import FileSystemKit
import Foundation
import Observation
import RakerModel
import RuleEngine
import SystemKit

/// What removing apps needs besides the lists in `AppModel`: Homebrew's record of the casks,
/// the question asked before an app is quit, why macOS refused removing one, and the Trash
/// watcher. The Apps area makes it (`AppModel.appRemoval`); tests replace what it talks to.
@MainActor
@Observable
public final class AppRemovalModel {
    /// What the person asked for when an app had to quit first.
    public enum Action: Sendable, Hashable {
        case uninstall
        case reset
    }

    /// The question asked before an app is quit so it can be uninstalled or reset: to quit it,
    /// and if it doesn't, to force it.
    public struct QuitQuestion: Identifiable, Equatable {
        public let id = UUID()
        public let appName: String
        /// The app being uninstalled or reset, which must still be the one shown when it's done.
        public let appPath: String
        /// The running apps to quit: the app, and any its Homebrew cask quits.
        public let bundleIDs: [String]
        public let action: Action
        /// The app didn't quit when asked; this asks to force it to.
        public let isForcing: Bool

        public var title: String {
            isForcing ? "\(appName) didn't quit" : "Quit \(appName)?"
        }

        public var message: String {
            let doing = action == .uninstall ? "uninstalling it" : "resetting it"
            return isForcing
                ? "Force it to quit to go on \(doing)? Anything not saved in \(appName) is lost."
                : "\(appName) is open. Raker asks it to quit before \(doing), so it can save your work first."
        }

        public var confirmTitle: String { isForcing ? "Force Quit" : "Quit" }
    }

    /// Why macOS refused to let an app go to the Trash, and what to do about it.
    public struct Refusal: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            /// App Management in Privacy & Security keeps apps from being changed by other apps.
            case appManagement
            /// The app was installed for all users, so moving it needs an administrator.
            case needsAdministrator
        }

        public let kind: Kind
        public let appNames: [String]

        public var title: String {
            let apps = appNames.formatted(.list(type: .and))
            return kind == .appManagement ? "macOS kept Raker from removing \(apps)" : "\(apps) needs an administrator to remove"
        }

        public var message: String {
            switch kind {
            case .appManagement:
                "macOS protects apps from being changed or removed by other apps unless you allow it. Turn on Raker under "
                    + "System Settings › Privacy & Security › App Management, then uninstall again. Nothing else was removed "
                    + "while the app stayed."
            case .needsAdministrator:
                "It was installed for all users of this Mac, so moving it needs an administrator's password. Drag it to the "
                    + "Trash in Finder, which asks for one; Raker doesn't remove what needs an administrator yet."
            }
        }

        /// The pane of System Settings that allows it, where there is one.
        public var settingsURL: URL? {
            kind == .appManagement ? URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles") : nil
        }
    }

    public internal(set) var quitQuestion: QuitQuestion?
    /// An app is being asked to quit, or forced to.
    public internal(set) var isQuitting = false
    /// Why macOS refused removing apps in the last cleanup; nil once dismissed.
    public internal(set) var refusal: Refusal?
    /// Launch agents the last cleanup removed and Raker then unloaded, by label.
    public internal(set) var unloadedAgents: [String] = []
    /// What the selected app's Homebrew cask names outside the home folder, which needs an
    /// administrator to remove: listed, never staged.
    public internal(set) var outsideHome: [String] = []

    /// Leftovers offers to review what an app left behind once it's moved to the Trash: a
    /// notification, whose click opens them. On until the person turns it off; kept across launches.
    public var watchesTrash: Bool {
        didSet {
            guard watchesTrash != oldValue else { return }
            preferences.set(watchesTrash, forKey: Self.watchesTrashKey)
            watchesTrash ? startWatching() : watcher?.stop()
        }
    }

    static let watchesTrashKey = "apps.watchTrash"

    // What it talks to, replaced in tests.
    @ObservationIgnored var environment: PathEnvironment = .current()
    @ObservationIgnored var caskrooms: [String] = HomebrewCasks.standardCaskrooms
    @ObservationIgnored var runningApps: any RunningAppControlling = RunningApps()
    /// Tells whether another copy of a trashed app is still installed; a fresh one each time, so
    /// what Launch Services knew before the app moved doesn't count.
    @ObservationIgnored var appDirectory: () -> any AppDirectory = { LaunchServicesAppDirectory() }
    @ObservationIgnored var launchAgents = LaunchAgents()
    @ObservationIgnored var notifier: any AppTrashNotifying = StorageNotifications()
    @ObservationIgnored var trashFolder = NSHomeDirectory() + "/.Trash"
    @ObservationIgnored var makeEventSource: () -> any FolderEventSource = { FSEventsSource() }
    /// How long an app gets to quit when asked, and when forced.
    @ObservationIgnored var quitTimeout: Duration = .seconds(10)
    @ObservationIgnored var forceQuitTimeout: Duration = .seconds(3)
    /// Where the watcher's switch is kept: UserDefaults in the app, memory in tests.
    @ObservationIgnored var preferences: any PreferenceStore

    /// The casks Homebrew installed, read once from its Caskroom and again on Look Again.
    @ObservationIgnored private var loadedCasks: HomebrewCasks?
    /// Watches the Trash while `watchesTrash` is on.
    @ObservationIgnored var watcher: TrashWatcher?
    /// Receives each app the watcher reports; the Apps area sets it.
    @ObservationIgnored var onTrashedApp: (@MainActor (TrashWatcher.TrashedApp) -> Void)?
    /// Apps that landed in the Trash while a cleanup ran, decided once it finishes.
    @ObservationIgnored var pendingTrashed: [TrashWatcher.TrashedApp] = []
    /// Apps moved to the Trash whose leftovers the person opened, by lowercased bundle ID, so
    /// looking for leftovers again keeps them listed while they're in the Trash.
    @ObservationIgnored var trashedApps: [String: AppBundleInfo] = [:]
    /// The routes of the notifications offered, newest last.
    public internal(set) var offered: [NotificationRoute] = []

    public init(preferences: any PreferenceStore = UserDefaults.standard) {
        self.preferences = preferences
        watchesTrash = preferences.object(forKey: Self.watchesTrashKey) as? Bool ?? true
    }

    /// The casks Homebrew installed, read from its Caskroom the first time they're needed.
    var casks: HomebrewCasks {
        if let loadedCasks { return loadedCasks }
        let casks = HomebrewCasks.installed(caskrooms: caskrooms)
        loadedCasks = casks
        return casks
    }

    /// Reads the Caskroom again, as Look Again does after the person installs or removes casks.
    func reloadCasks() {
        loadedCasks = nil
    }

    /// Lets go of the refusal notice.
    public func dismissRefusal() {
        refusal = nil
    }

    /// Starts the Trash watcher if it's on and not running yet.
    func startWatching() {
        guard watchesTrash else { return }
        if watcher == nil {
            watcher = TrashWatcher(folder: trashFolder, source: makeEventSource()) { [weak self] app in
                Task { @MainActor in self?.onTrashedApp?(app) }
            }
        }
        watcher?.start()
    }

    /// Asks macOS to let Raker show notifications, for the Trash watcher's offers.
    func requestNotificationPermission() {
        let notifier = notifier
        Task { _ = try? await notifier.requestPermission() }
    }
}
