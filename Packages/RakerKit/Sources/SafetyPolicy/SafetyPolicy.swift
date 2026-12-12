import Foundation

/// Decides whether a path may ever be removed, independently of any rule or screen.
///
/// The policy lives in code, not in rule packs, and the app and the privileged helper
/// both run it, so neither has to trust the other's checks. It works on canonical,
/// case-folded paths and never touches the disk.
public struct SafetyPolicy: Sendable {
    public enum Verdict: Sendable, Equatable {
        /// Rules may target this path.
        case allowed
        /// Only an explicit user selection may remove this path; rules never target it.
        case selectionOnly(Reason)
        /// Nothing may remove this path.
        case denied(Reason)

        public var permitsRules: Bool { self == .allowed }

        public var permitsUserSelection: Bool {
            if case .denied = self { return false }
            return true
        }
    }

    public enum Reason: String, Sendable, Equatable {
        case notAbsolute
        case volumeRoot
        case systemLocation
        case protectedFolder
        case credentials
        case appDatabases
        case photosLibraryInternals
        case otherUserData
        case personalFiles
        case installedApps
        case syncedFolder
        case userExcluded
        case lockedOriginal
        /// A folder that holds something the person excluded: removing it would remove that too.
        case holdsExcludedItem
        /// A folder that holds an original the person locked: removing it would remove that too.
        case holdsLockedOriginal
        /// An app manages it, such as its library or database: removing it here breaks the app.
        case managedByApp
        /// It's inside a library package an app manages, which is only ever removed whole.
        case insideAppLibrary
        /// Finder's iPhone, iPad and iPod backups, or the folder holding them: a backup may be the
        /// only copy of what was on a device, so only the person chooses one, never a rule.
        case deviceBackups
    }

    /// Something the person keeps: a path they excluded, or an original they locked.
    public struct KeptItem: Sendable, Hashable {
        /// The path as the person's rule gives it.
        public let path: String
        /// A locked original; otherwise an exclusion.
        public let isLockedOriginal: Bool

        public init(path: String, isLockedOriginal: Bool) {
            self.path = path
            self.isLockedOriginal = isLockedOriginal
        }
    }

    public let homeDirectory: String
    private let homeKey: String
    private let exclusionKeys: [String]
    private let lockedKeys: [String]
    /// The person's rules as they gave them, locked originals first, with their keys.
    private let kept: [(key: String, item: KeptItem)]
    private let managed: ManagedIndex

    /// - Parameters:
    ///   - homeDirectory: The home folder of the user the cleanup is for.
    ///   - exclusions: Paths the user excluded from scans and cleanup.
    ///   - lockedOriginals: Files or folders the user marked as originals to keep.
    ///   - managedData: The rule pack's list of data apps manage, with paths expanded
    ///     (`RulePack.managedData(in:)`). Sandbox containers count whether or not it's given.
    public init(homeDirectory: String, exclusions: [String] = [], lockedOriginals: [String] = [],
                managedData: [ManagedLocation] = []) {
        self.homeDirectory = homeDirectory
        // An unusable home path must not match anything.
        self.homeKey = PathCanonicalizer.comparisonKey(for: homeDirectory) ?? "/\u{0}"
        self.exclusionKeys = exclusions.compactMap(PathCanonicalizer.comparisonKey(for:))
        self.lockedKeys = lockedOriginals.compactMap(PathCanonicalizer.comparisonKey(for:))
        let rules = lockedOriginals.map { KeptItem(path: $0, isLockedOriginal: true) }
            + exclusions.map { KeptItem(path: $0, isLockedOriginal: false) }
        self.kept = rules.compactMap { item in PathCanonicalizer.comparisonKey(for: item.path).map { ($0, item) } }
        self.managed = ManagedIndex(managedData)
    }

    /// The person's exclusions and locked originals, locked originals first.
    public var keptItems: [KeptItem] { kept.map(\.item) }

    public func evaluate(_ path: String) -> Verdict {
        guard let key = PathCanonicalizer.comparisonKey(for: path) else { return .denied(.notAbsolute) }

        if lockedKeys.contains(where: { Self.isSameOrInside(key, $0) }) { return .denied(.lockedOriginal) }
        if exclusionKeys.contains(where: { Self.isSameOrInside(key, $0) }) { return .denied(.userExcluded) }
        let verdict = evaluateLocation(key)
        // Removing a folder removes everything in it, what the person keeps included.
        guard verdict.permitsUserSelection, let held = keptItem(insideKey: key) else { return verdict }
        return .denied(held.isLockedOriginal ? .holdsLockedOriginal : .holdsExcludedItem)
    }

    /// What the person excluded or locked that's inside `path`, at any depth: removing `path`
    /// would remove it too. A locked original comes first. Nil when `path` holds neither, and for
    /// what's excluded or locked itself. It compares paths as written, as `evaluate` does; a rule
    /// that names its item through a symlink is the executor's to resolve, on disk.
    public func keptItem(inside path: String) -> KeptItem? {
        PathCanonicalizer.comparisonKey(for: path).flatMap(keptItem(insideKey:))
    }

    /// What the person keeps that removing `path` would take along: what they excluded or locked,
    /// when `path` is that or is inside it, and otherwise the first such item inside `path`. A
    /// locked original comes first, as `evaluate` has it. Nil when removing `path` takes none.
    public func keptItem(affecting path: String) -> KeptItem? {
        guard let key = PathCanonicalizer.comparisonKey(for: path) else { return nil }
        return kept.first { Self.isSameOrInside(key, $0.key) }?.item ?? keptItem(insideKey: key)
    }

    private func keptItem(insideKey key: String) -> KeptItem? {
        guard !kept.isEmpty else { return nil }
        let inside = key == "/" ? "/" : key + "/"
        return kept.first { $0.key.hasPrefix(inside) }?.item
    }

    /// The verdict for where a path is, before the person's rules: what macOS, sign-ins, synced
    /// folders and the data apps manage call for.
    private func evaluateLocation(_ key: String) -> Verdict {
        if key == "/" { return .denied(.volumeRoot) }
        if Self.isInsidePhotosLibrary(key) { return .denied(.photosLibraryInternals) }
        let components = key.split(separator: "/")
        // A library package is one item: what's inside goes only with it.
        if managed.package(around: components) != nil { return .denied(.insideAppLibrary) }
        if Self.protectedFolders.contains(key) { return .denied(.protectedFolder) }
        if Self.isSystemLocation(key) { return .denied(.systemLocation) }

        if Self.isSameOrInside(key, homeKey) {
            return key == homeKey ? .denied(.protectedFolder) : evaluateInHome(String(key.dropFirst(homeKey.count + 1)), components)
        }
        if key.hasPrefix("/users/") {
            guard key.hasPrefix("/users/shared/") else { return .denied(.otherUserData) }
            return isManaged(components) ? .selectionOnly(.managedByApp) : .selectionOnly(.personalFiles)
        }
        if key.hasPrefix("/volumes/") {
            let rest = key.dropFirst("/volumes/".count)
            guard rest.contains("/") else { return .denied(.volumeRoot) }
            return isManaged(components) ? .selectionOnly(.managedByApp) : .selectionOnly(.personalFiles)
        }
        if key.hasPrefix("/applications/") { return .selectionOnly(.installedApps) }
        // The root's other folders are macOS's: the Data volume's own, such as MobileSoftwareUpdate,
        // mnt and sw, folders macOS links in, and where other volumes are mounted. Root owns them,
        // so a cleanup couldn't remove them anyway.
        if let top = components.first, !Self.foldersOpenAtRoot.contains(String(top)) { return .denied(.systemLocation) }
        return isManaged(components) ? .selectionOnly(.managedByApp) : .allowed
    }

    /// The data an app manages that `path` is, is inside, or holds: what removing it would break.
    /// A listed location comes first, so a sandbox container that holds an app's library is named
    /// after the library. Nil when no app manages anything there, as far as the path tells: a
    /// folder can still hold a library package somewhere inside, which only its contents tell.
    public func managedLocation(of path: String) -> ManagedLocation? {
        guard let key = PathCanonicalizer.comparisonKey(for: path), let canonical = PathCanonicalizer.canonicalize(path)
        else { return nil }
        let components = key.split(separator: "/")
        if let listed = managed.location(containing: components) { return listed }
        if let package = components.lazy.compactMap({ managed.location(named: $0) }).first { return package }
        if let held = managed.location(inside: components) { return held }
        guard Self.isSameOrInside(key, homeKey), key != homeKey else { return nil }
        let offset = homeKey.split(separator: "/").count
        guard let container = Self.container(Array(components.dropFirst(offset))) else { return nil }
        let original = canonical.split(separator: "/")
        let identifier = String(original[offset + container.index])
        let root = "/" + original.prefix(offset + container.index + 1).joined(separator: "/")
        return .sandbox(identifier, path: root, isGroup: container.isGroup)
    }

    /// Whether a file or folder with this name is a library package, or catalog file, an app
    /// manages, such as `Photos Library.photoslibrary`. Lists and comparisons treat such a
    /// package as one item and never look inside it.
    public func isLibraryPackage(named name: String) -> Bool {
        managed.location(named: Substring(PathCanonicalizer.fold(name))) != nil
    }

    // MARK: - Home folder

    private func evaluateInHome(_ relative: String, _ components: [Substring]) -> Verdict {
        if Self.protectedFoldersInHome.contains(relative) { return .denied(.protectedFolder) }
        if Self.credentialTreesInHome.contains(where: { Self.isSameOrInside(relative, $0) }) {
            return .denied(.credentials)
        }
        if Self.appDatabaseTreesInHome.contains(where: { Self.isSameOrInside(relative, $0) }) {
            return .denied(.appDatabases)
        }
        if Self.syncedTreesInHome.contains(where: { Self.isSameOrInside(relative, $0) })
            || Self.isLegacySyncFolder(relative.prefix { $0 != "/" }) {
            return .selectionOnly(.syncedFolder)
        }
        if relative.hasPrefix(".trash/") { return .selectionOnly(.personalFiles) }
        // Device backups may be the only copy of what was on a device: never a rule's target, and
        // neither is a folder holding them, which removing would take them with it.
        if Self.deviceBackupFoldersInHome.contains(relative)
            || Self.isSameOrInside(relative, Self.deviceBackupTreeInHome) {
            return .selectionOnly(.deviceBackups)
        }
        // Data an app manages is never a rule's target, wherever it is in the home folder.
        if isManaged(components) || Self.container(relative.split(separator: "/")) != nil {
            return .selectionOnly(.managedByApp)
        }
        // The Library and tool folders such as ~/.npm hold app data that reviewed rules may target.
        if relative.hasPrefix("library/") || relative.hasPrefix(".") { return .allowed }
        if Self.toolCachesInHome.contains(where: { Self.isSameOrInside(relative, $0) }) { return .allowed }
        return .selectionOnly(.personalFiles)
    }

    // MARK: - Data apps manage

    /// Whether a listed location, or a library package, is at, around or inside these components.
    private func isManaged(_ components: [Substring]) -> Bool {
        guard !managed.isEmpty else { return false }
        return managed.location(containing: components) != nil
            || components.last.map { managed.location(named: $0) != nil } == true
            || managed.location(inside: components) != nil
    }

    /// The sandbox container a home-relative, case-folded path is in: `Library/Containers/<id>`
    /// or `Library/Group Containers/<id>`, and where `<id>` is among the components. Nil outside
    /// one, and for the container's caches (`Library/Caches`) and temporary files (`tmp`), the
    /// only parts of it that may ever count as cache or temporary.
    static func container(_ relative: [Substring]) -> (index: Int, isGroup: Bool)? {
        guard relative.count >= 3, relative[0] == "library" else { return nil }
        let rest = relative.dropFirst(3)
        switch relative[1] {
        case "containers":
            if rest.starts(with: ["data", "library", "caches"]) || rest.starts(with: ["data", "tmp"]) { return nil }
            return (2, false)
        case "group containers":
            if rest.starts(with: ["library", "caches"]) || rest.starts(with: ["tmp"]) { return nil }
            return (2, true)
        default:
            return nil
        }
    }

    // MARK: - Tables (comparison keys: canonical and case-folded)

    /// Folders that must never be removed themselves, whatever happens to their contents.
    static let protectedFolders: Set<String> = [
        "/applications", "/library", "/users", "/users/shared", "/volumes", "/private",
        "/private/var", "/private/tmp", "/private/var/folders", "/opt", "/usr/local",
    ]

    /// System trees that are never removable, with the exceptions below.
    static let systemTrees: [String] = [
        "/system", "/bin", "/sbin", "/usr", "/dev", "/cores", "/private/etc", "/private/var/db",
        "/private/var/vm", "/library/apple", "/.spotlight-v100", "/.fseventsd",
        "/.documentrevisions-v100", "/.vol", "/.file",
    ]

    static let systemTreeExceptions: [String] = ["/usr/local"]

    /// The folders at the root that hold what people and rules may reach: everything else there
    /// is macOS's. /usr is here only for /usr/local, the rest of it being a system tree.
    static let foldersOpenAtRoot: Set<String> = ["applications", "library", "users", "volumes", "private", "opt", "usr"]

    static let protectedFoldersInHome: Set<String> = [
        "library", "documents", "desktop", "downloads", "pictures", "movies", "music", "public",
        "applications", ".trash", "library/application support", "library/caches",
        "library/containers", "library/group containers", "library/preferences", "library/logs",
        "library/developer", "library/launchagents", "library/saved application state",
        "library/httpstorages", "library/webkit", "library/cookies", "library/mobile documents",
        "library/cloudstorage",
    ]

    static let credentialTreesInHome: [String] = [
        ".ssh", ".gnupg", "library/keychains", "library/application support/com.apple.tcc",
    ]

    static let appDatabaseTreesInHome: [String] = [
        "library/mail", "library/messages", "library/accounts", "library/safari",
        "library/calendars", "library/application support/addressbook",
    ]

    static let syncedTreesInHome: [String] = ["library/mobile documents", "library/cloudstorage"]

    /// Where Finder keeps device backups, home-relative and case-folded: everything in it is the
    /// person's to choose, never a rule's (`Reason.deviceBackups`).
    static let deviceBackupTreeInHome = "library/application support/mobilesync/backup"

    /// The folder holding Finder's backup folder, which a rule taking it whole would take them with.
    static let deviceBackupFoldersInHome: Set<String> = ["library/application support/mobilesync"]

    /// The default folders of sync clients in the home folder: Dropbox, OneDrive, Google Drive
    /// and Box Drive from before they moved to ~/Library/CloudStorage, Box Sync, and Creative
    /// Cloud ("Creative Cloud Files", or with the account after it in newer versions). Their files
    /// carry no iCloud metadata, so only the location says they're synced. Folders the person
    /// put elsewhere are found from the clients' own settings and marker files when an item is
    /// checked (FileSystemKit's `SyncFolders`), since that needs the disk.
    static func isLegacySyncFolder(_ name: Substring) -> Bool {
        name == "dropbox" || (name.hasPrefix("dropbox (") && name.hasSuffix(")"))
            || name == "onedrive" || name.hasPrefix("onedrive - ")
            || name == "google drive"
            || name == "box" || name == "box sync"
            || name == "creative cloud files" || name.hasPrefix("creative cloud files ")
    }

    /// Tool caches in ordinary folders of the home folder, which otherwise hold personal files:
    /// Go keeps its module cache in ~/go, next to code people write.
    static let toolCachesInHome: [String] = ["go/pkg/mod"]

    // MARK: - Helpers

    static func isSameOrInside(_ key: String, _ base: String) -> Bool {
        key == base || key.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }

    static func isSystemLocation(_ key: String) -> Bool {
        if systemTreeExceptions.contains(where: { isSameOrInside(key, $0) }) { return false }
        return systemTrees.contains(where: { isSameOrInside(key, $0) })
    }

    /// True for items inside a Photos library package (the package itself is a personal file).
    static func isInsidePhotosLibrary(_ key: String) -> Bool {
        let components = key.split(separator: "/")
        return components.dropLast().contains { $0.hasSuffix(".photoslibrary") }
    }
}

// MARK: - Root operations

/// Where `sudo raker root …` may act: one fixed allow-list for each kind of operation, so a root
/// operation reaches nothing else, however a path is spelled.
///
/// These checks are lexical, like the rest of the policy: they take the canonical spelling, with
/// `/var`, `/tmp`, `/etc` and the Data volume's `/System/Volumes/Data` mapped to the root's own
/// folders, and compare it case- and normalization-insensitively. A path with a `.` or `..`
/// component is refused outright, since a symlink on the way would make the disk resolve it
/// differently. The disk is checked again right before acting (`CleanEngine`'s `RootOperations`):
/// no symlink on the way, nothing protected by System Integrity Protection, nothing on another
/// volume.
extension SafetyPolicy {
    /// What a root operation may reach.
    public enum RootScope: String, Sendable, Hashable, CaseIterable, Codable {
        /// Sizes only, of folders a person can't read: in the system Library, /private/var and
        /// /private/tmp, other accounts' folders, apps, /opt and /usr/local, crash dumps, the Data
        /// volume's Spotlight, file-event and document-version stores, and other disks.
        case measure
        /// Items in the system's caches and logs: /Library/Caches, /Library/Logs and /private/var/log.
        case systemCaches
        /// Launch daemons' property lists, directly in /Library/LaunchDaemons, never Apple's.
        case launchDaemons
        /// Privileged helper tools, directly in /Library/PrivilegedHelperTools, never Apple's.
        case privilegedHelpers
        /// Launch agents for every user's session: property lists directly in /Library/LaunchAgents,
        /// never Apple's. The folder is root's, so only root operations remove them.
        case launchAgents

        /// The scopes whose operations remove items.
        public static let removal: [RootScope] = [.systemCaches, .launchDaemons, .launchAgents, .privilegedHelpers]

        /// The allow-listed folders, spelled as the root shows them.
        public var folders: [String] {
            switch self {
            case .measure: SafetyPolicy.measurableFolders
            case .systemCaches: ["/Library/Caches", "/Library/Logs", "/private/var/log"]
            case .launchDaemons: ["/Library/LaunchDaemons"]
            case .privilegedHelpers: ["/Library/PrivilegedHelperTools"]
            case .launchAgents: ["/Library/LaunchAgents"]
            }
        }

        /// Whether the scope takes launchd's property lists, each of which names a job.
        public var holdsLaunchJobs: Bool { self == .launchDaemons || self == .launchAgents }

        /// Whether an operation in this scope changes anything.
        public var removes: Bool { self != .measure }
    }

    /// Why a root operation refuses a path, from the path alone.
    public enum RootRefusal: String, Error, Sendable, Hashable, Codable {
        /// Not an absolute path.
        case notAbsolute
        /// It has a `.` or `..` component, or a NUL: only plain paths are taken.
        case notPlain
        /// macOS's own: /System, /usr (but not /usr/local), /bin, /sbin, /private/var/db or
        /// /Library/Apple, or something inside one. No root operation ever touches them.
        case neverTouched
        /// A folder that holds one of those, such as /Library or /private/var: measuring it would
        /// read inside.
        case holdsNeverTouched
        /// Not in the operation's allow-list.
        case outsideAllowList
        /// One of the allow-listed folders itself, which always stays.
        case allowListFolder
        /// Not directly in its folder: launch daemons, launch agents and helper tools are taken only
        /// from the top.
        case notDirectlyInside
        /// A launch daemon or agent is taken only as its property list, `<label>.plist`.
        case notPropertyList
        /// Apple's own daemon or helper tool (`com.apple.…`), which macOS manages.
        case applesOwn
    }

    /// A path a root operation may act on.
    public struct RootTarget: Sendable, Hashable {
        /// The canonical spelling, to act on: aliases mapped to the root's own folders, with the
        /// case and normalization it was given.
        public let path: String
        /// The allow-listed folder it's in, as `RootScope.folders` spells it.
        public let folder: String
        public let scope: RootScope

        /// The names on the way from `folder` to the item, the item's own last.
        public var componentsBelowFolder: [String] {
            let all = path.split(separator: "/").map(String.init)
            return Array(all.dropFirst(folder.split(separator: "/").count))
        }

        /// Where `folder` is on disk: the root's own spelling, except for the folders only the Data
        /// volume has, which no firmlink brings to the root, such as /System/Volumes/Data/.fseventsd.
        public var diskFolder: String {
            SafetyPolicy.dataVolumeOnlyFolders.contains(folder) ? "/System/Volumes/Data" + folder : folder
        }
    }

    /// Where a root operation in `scope` may act on `path`, or why it may not, from the path alone.
    public static func rootTarget(_ path: String, in scope: RootScope) -> Result<RootTarget, RootRefusal> {
        guard path.hasPrefix("/") else { return .failure(.notAbsolute) }
        let raw = path.split(separator: "/", omittingEmptySubsequences: true)
        guard !path.contains("\0"), !raw.contains("."), !raw.contains("..") else { return .failure(.notPlain) }
        guard let canonical = PathCanonicalizer.canonicalize(path), let key = PathCanonicalizer.comparisonKey(for: path)
        else { return .failure(.notAbsolute) }
        if isNeverTouchedByRoot(key) { return .failure(.neverTouched) }

        for folder in scope.folders {
            let folderKey = PathCanonicalizer.comparisonKey(for: folder) ?? folder
            guard isSameOrInside(key, folderKey) else { continue }
            let target = RootTarget(path: canonical, folder: folder, scope: scope)
            switch scope {
            case .measure:
                // Measuring reads everything below, so nothing below may be a folder no root
                // operation touches.
                if neverTouchedByRoot.contains(where: { $0.hasPrefix(key == "/" ? "/" : key + "/") }) {
                    return .failure(.holdsNeverTouched)
                }
                return .success(target)
            case .systemCaches:
                return key == folderKey ? .failure(.allowListFolder) : .success(target)
            case .launchDaemons, .launchAgents, .privilegedHelpers:
                if key == folderKey { return .failure(.allowListFolder) }
                let below = target.componentsBelowFolder
                guard below.count == 1, let name = below.first else { return .failure(.notDirectlyInside) }
                let folded = PathCanonicalizer.fold(name)
                if folded.hasPrefix("com.apple.") { return .failure(.applesOwn) }
                if scope.holdsLaunchJobs, !folded.hasSuffix(".plist") || folded == ".plist" {
                    return .failure(.notPropertyList)
                }
                return .success(target)
            }
        }
        return .failure(.outsideAllowList)
    }

    /// Where a root operation may act on `path` in the first of `scopes` that takes it; otherwise
    /// the refusal of the scope that came closest, so a path in an allow-listed folder is told why
    /// that folder refuses it.
    public static func rootTarget(_ path: String, inAny scopes: some Sequence<RootScope>) -> Result<RootTarget, RootRefusal> {
        var refusal = RootRefusal.outsideAllowList
        for scope in scopes {
            switch rootTarget(path, in: scope) {
            case .success(let target): return .success(target)
            case .failure(.outsideAllowList): continue
            case .failure(let other): refusal = other
            }
        }
        return .failure(refusal)
    }

    /// Folders no root operation ever touches, measuring included, as comparison keys: macOS's own.
    static let neverTouchedByRoot: [String] = ["/system", "/usr", "/bin", "/sbin", "/private/var/db", "/library/apple"]

    /// Inside a folder no root operation touches, and not in /usr/local.
    static func isNeverTouchedByRoot(_ key: String) -> Bool {
        if isSameOrInside(key, "/usr/local") { return false }
        return neverTouchedByRoot.contains { isSameOrInside(key, $0) }
    }

    /// Where measuring may read, as the root shows each folder.
    static let measurableFolders: [String] = [
        "/Library", "/private/var", "/private/tmp", "/Users", "/Applications", "/opt", "/usr/local", "/cores",
        "/.Spotlight-V100", "/.fseventsd", "/.DocumentRevisions-V100", "/Volumes",
    ]

    /// Allow-listed folders only the Data volume has: canonical paths spell them at the root, where
    /// nothing is, so they're opened at /System/Volumes/Data.
    static let dataVolumeOnlyFolders: Set<String> = ["/.Spotlight-V100", "/.fseventsd", "/.DocumentRevisions-V100"]
}
