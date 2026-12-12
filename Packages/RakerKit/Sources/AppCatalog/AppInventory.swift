import Darwin
import FileSystemKit
import Foundation
import RakerFoundation
import RakerModel
import SystemKit

/// An app bundle on disk, with what its bundle says about it.
public struct AppBundleInfo: Codable, Sendable, Hashable, Identifiable {
    public enum Source: String, Codable, Sendable {
        case appStore
        case setapp
        /// Part of macOS: on the system volume, or protected by System Integrity Protection.
        /// It can't be removed.
        case apple
        case direct
        /// Installed by Homebrew as a cask, as its Caskroom records.
        case homebrew
    }

    public enum Architecture: String, Codable, Sendable {
        case universal
        case appleSilicon
        /// Runs through Rosetta 2 on Apple silicon.
        case intel
        case unknown
    }

    /// What the app was made for.
    public enum Platform: String, Codable, Sendable {
        case mac
        /// An iPhone or iPad app, which a Mac with Apple silicon runs from a wrapper.
        case iPhoneOrIPad
    }

    /// Where the app is.
    public enum Location: String, Codable, Sendable {
        /// In /Applications or ~/Applications, in a folder inside them, or in another
        /// volume's Applications folder.
        case applications
        /// On the system volume, such as in /System/Applications: part of macOS.
        case system
        /// Anywhere else, such as Downloads, the Desktop or another volume.
        case elsewhere
    }

    public var path: String
    public var bundleID: String
    public var name: String
    public var version: String?
    public var source: Source
    public var architecture: Architecture
    public var platform: Platform
    public var location: Location
    /// The volume the app is on, when it isn't the startup disk.
    public var volume: String?

    public var id: String { path }

    /// Names the app might use for its folders: its display name, bundle name and file name.
    public var names: [String]

    public init(path: String, bundleID: String, name: String, version: String?, source: Source,
                architecture: Architecture, names: [String], platform: Platform = .mac,
                location: Location = .applications, volume: String? = nil) {
        self.path = path
        self.bundleID = bundleID
        self.name = name
        self.version = version
        self.source = source
        self.architecture = architecture
        self.names = names
        self.platform = platform
        self.location = location
        self.volume = volume
    }

    /// Part of macOS. Raker lists it so its data and caches can be looked at, and never
    /// removes it.
    public var isPartOfMacOS: Bool { source == .apple || location == .system }

    /// Whether Raker may offer to remove it. Apps that are part of macOS are protected by
    /// the system, and removing them isn't supported.
    public var isRemovable: Bool { !isPartOfMacOS }

    /// A removable app outside the Applications folders, such as one still in Downloads
    /// after it was copied off its disk image.
    public var isOutsideApplications: Bool { location == .elsewhere && isRemovable }
}

/// Which apps a list shows.
public enum AppFilter: String, CaseIterable, Sendable {
    /// Every app Raker can remove, wherever it is.
    case removable
    /// The removable apps outside the Applications folders.
    case outsideApplications
    /// Apps that are part of macOS, listed only so their data and caches can be looked at.
    case partOfMacOS

    /// What a list shows first: every app that can be removed, and none that's part of macOS.
    public static let `default` = AppFilter.removable

    public func includes(_ app: AppBundleInfo) -> Bool {
        switch self {
        case .removable: app.isRemovable
        case .outsideApplications: app.isOutsideApplications
        case .partOfMacOS: app.isPartOfMacOS
        }
    }
}

/// Finds the apps on the Mac: the ones in the Applications folders and the folders inside
/// them, the ones that are part of macOS, and through Spotlight any others, such as an app
/// still in Downloads or one on another volume. Each app is listed once, however many paths
/// lead to it.
public struct AppInventory: Sendable {
    /// What a look found, and where it looked.
    public struct Report: Sendable {
        /// Every app found, once each, by name.
        public var apps: [AppBundleInfo]
        /// The Applications folders Raker read, with the folders inside them.
        public var folders: [String]
        /// The folders of macOS's own apps Raker read.
        public var systemFolders: [String]
        public var spotlight: SpotlightOutcome
    }

    public enum SpotlightOutcome: Sendable, Equatable {
        /// The look didn't ask Spotlight.
        case notAsked
        /// Spotlight couldn't be asked, failed, or didn't answer in time.
        case noAnswer
        case answered(SpotlightResults)
    }

    /// What became of the app bundles Spotlight returned.
    public struct SpotlightResults: Sendable, Equatable {
        public var total = 0
        /// Apps a folder had already listed, under this path or another.
        public var alreadyFound = 0
        /// Apps only Spotlight knew, now listed.
        public var added = 0
        /// The rest, as Spotlight gave them, by why each was left out.
        public var skippedPaths: [Skip: [String]] = [:]

        /// How many were left out for each reason.
        public var skipped: [Skip: Int] { skippedPaths.mapValues(\.count) }
    }

    /// Why an app bundle Spotlight returned isn't listed.
    public enum Skip: String, CaseIterable, Sendable {
        /// Inside another bundle, such as an app's helper (`.app/Contents/…`).
        case insideBundle
        /// In the Trash.
        case trash
        /// In a Library folder: helpers, updaters, CoreServices, frameworks and caches.
        case library
        /// Build output, such as `build`, `.build`, `DerivedData` or `node_modules`.
        case buildOutput
        /// In a Time Machine backup.
        case backup
        /// In a hidden folder.
        case hidden
        /// In /usr, /bin, /sbin, /opt or /nix, which macOS or a package manager looks after.
        case managed
        /// On a volume nothing can change, such as a mounted disk image.
        case readOnlyVolume
        /// Not an app bundle Raker can read: gone, or without an Info.plist naming a bundle ID.
        case unreadable
    }

    /// How many folders deep below an Applications folder apps are found, such as a suite in
    /// a vendor's folder: /Applications/Vendor/Suite/Tool.app is two deep.
    public static let maximumDepth = 5
    /// The most folders read below any one folder, so a huge tree can't stall the list.
    static let folderBudget = 5_000

    /// Folders apps never sit inside: other bundles.
    static let bundleExtensions: Set<String> = [
        "app", "appex", "bundle", "component", "framework", "kext", "pkg", "plugin", "prefpane",
        "systemextension", "xcarchive", "xpc",
    ]
    /// Folders that hold build output, compared lowercased.
    static let buildFolders: Set<String> = ["build", ".build", "deriveddata", "node_modules", "dist", "out", "target"]
    static let backupFolders: Set<String> = ["Backups.backupdb", "com.apple.TimeMachine.localsnapshots"]
    static let managedFolders = ["/usr/", "/bin/", "/sbin/", "/opt/", "/nix/"]

    private let folders: [String]
    private let systemFolders: [String]
    private let search: (any AppBundleSearch)?
    private let systemRoots: [String]
    private let volumesFolder: String
    private let casks: HomebrewCasks?

    /// - Parameters:
    ///   - folders: The Applications folders: /Applications and ~/Applications.
    ///   - systemFolders: Folders of apps that are part of macOS.
    ///   - search: Finds apps anywhere else; nil looks in the folders only.
    ///   - systemRoots: The system volume: everything inside is part of macOS, except the
    ///     data volume at `Volumes/Data` inside it.
    ///   - volumesFolder: Where other volumes are mounted.
    ///   - casks: The casks Homebrew installed; an app one of them put in place comes from Homebrew.
    public init(folders: [String] = AppInventory.standardFolders(),
                systemFolders: [String] = AppInventory.systemFolders,
                search: (any AppBundleSearch)? = SpotlightAppSearch(),
                systemRoots: [String] = ["/System"],
                volumesFolder: String = "/Volumes",
                casks: HomebrewCasks? = nil) {
        self.folders = folders
        self.systemFolders = systemFolders
        self.search = search
        self.systemRoots = systemRoots
        self.volumesFolder = volumesFolder
        self.casks = casks
    }

    public static func standardFolders(home: String = NSHomeDirectory()) -> [String] {
        ["/Applications", Paths.join(home, "Applications")]
    }

    /// macOS's own apps: /System/Applications with Utilities, and the utilities kept in
    /// CoreServices, such as Keychain Access and Archive Utility.
    public static let systemFolders = ["/System/Applications", "/System/Library/CoreServices/Applications"]

    /// Every app, once each, sorted by name.
    public func apps() -> [AppBundleInfo] {
        find().apps
    }

    /// Reads macOS's folders and the Applications folders, then asks Spotlight for the rest.
    public func find() -> Report {
        let places = Places(applications: folders, system: systemRoots, volumes: volumesFolder)
        var found = Found()
        var looked: (system: [String], applications: [String]) = ([], [])
        for (folder, isApplications) in systemFolders.map({ ($0, false) }) + folders.map({ ($0, true) }) {
            guard Self.isFolder((try? FileStatus.resolvedPath(folder)) ?? folder) else { continue }
            if isApplications {
                looked.applications.append(folder)
            } else {
                looked.system.append(folder)
            }
            for bundle in Self.bundles(in: folder) {
                _ = add(bundle.path, linkIsRestricted: bundle.linkIsRestricted, listedIn: isApplications ? .applications : .system,
                        places: places, to: &found)
            }
        }

        var spotlight = SpotlightOutcome.notAsked
        if let search {
            if let paths = search.appBundlePaths() {
                var results = SpotlightResults(total: paths.count)
                for path in paths {
                    switch add(Self.wrapper(around: path) ?? path, linkIsRestricted: false, listedIn: nil,
                               places: places, to: &found, checking: true) {
                    case .added: results.added += 1
                    case .alreadyFound: results.alreadyFound += 1
                    case .skipped(let reason): results.skippedPaths[reason, default: []].append(path)
                    }
                }
                spotlight = .answered(results)
            } else {
                spotlight = .noAnswer
            }
        }

        var apps = found.apps.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.path < $1.path : order == .orderedAscending
        }
        if let casks, !casks.casks.isEmpty {
            for index in apps.indices where apps[index].source == .direct
                && casks.cask(forAppAt: apps[index].path, bundleID: apps[index].bundleID) != nil {
                apps[index].source = .homebrew
            }
        }
        return Report(apps: apps, folders: looked.applications, systemFolders: looked.system, spotlight: spotlight)
    }

    // MARK: Finding bundles

    private struct Found {
        var apps: [AppBundleInfo] = []
        var seen: Set<BundleIdentity> = []
    }

    /// The same bundle, whichever path leads to it.
    private struct BundleIdentity: Hashable {
        let device: Int32
        let inode: UInt64
    }

    private enum Outcome {
        case added
        case alreadyFound
        case skipped(Skip)
    }

    /// Lists the app at `path` unless a path to it was listed already.
    /// - Parameters:
    ///   - listedIn: The kind of folder that holds the app or a link to it: macOS's own folders
    ///     or the Applications folders. Nil for an app Spotlight found.
    ///   - checking: Whether to leave out what isn't an app people use, as Spotlight's results
    ///     need: helpers inside bundles, Library folders, build output and so on.
    private func add(_ path: String, linkIsRestricted: Bool, listedIn: AppBundleInfo.Location?, places: Places,
                     to found: inout Found, checking: Bool = false) -> Outcome {
        guard let real = try? FileStatus.resolvedPath(path) else { return .skipped(.unreadable) }
        let resolved = places.visiblePath(real)
        var info = stat()
        guard stat(resolved, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              Paths.pathExtension(Paths.lastComponent(resolved)) == "app"
        else { return .skipped(.unreadable) }
        let identity = BundleIdentity(device: info.st_dev, inode: info.st_ino)
        guard !found.seen.contains(identity) else { return .alreadyFound }
        if checking, let reason = Self.reasonToSkip(resolved) { return .skipped(reason) }

        let isRestricted = linkIsRestricted || info.st_flags & UInt32(SF_RESTRICTED) != 0
        let location = places.location(of: resolved, isRestricted: isRestricted, listedIn: listedIn)
        if checking, location != .system, Self.isOnReadOnlyVolume(resolved) { return .skipped(.readOnlyVolume) }
        guard let app = Self.info(at: resolved, location: location, volume: places.volume(of: resolved)) else {
            return .skipped(.unreadable)
        }
        found.apps.append(app)
        found.seen.insert(identity)
        return .added
    }

    /// App bundles in a folder and the folders inside it, down to `maximumDepth`, without
    /// walking into bundles. A link counts when it leads to an app, as /Applications/Safari.app
    /// does; links to folders aren't followed.
    static func bundles(in folder: String) -> [(path: String, linkIsRestricted: Bool)] {
        var found: [(path: String, linkIsRestricted: Bool)] = []
        var budget = folderBudget
        func walk(_ folder: String, depth: Int) {
            for name in entries(of: folder).sorted() {
                let path = Paths.join(folder, name)
                var info = stat()
                guard lstat(path, &info) == 0 else { continue }
                switch info.st_mode & S_IFMT {
                case S_IFLNK:
                    guard let target = try? FileStatus.resolvedPath(path), isFolder(target),
                          Paths.pathExtension(Paths.lastComponent(target)) == "app"
                    else { continue }
                    found.append((target, info.st_flags & UInt32(SF_RESTRICTED) != 0))
                case S_IFDIR:
                    let pathExtension = Paths.pathExtension(name)
                    if pathExtension == "app" {
                        found.append((path, false))
                    } else if !bundleExtensions.contains(pathExtension), depth < maximumDepth, budget > 0 {
                        budget -= 1
                        walk(path, depth: depth + 1)
                    }
                default:
                    continue
                }
            }
        }
        walk(folder, depth: 0)
        return found
    }

    /// The app around an iPhone or iPad app's inner bundle (`Game.app/Wrapper/Game.app`).
    static func wrapper(around path: String) -> String? {
        let folder = (path as NSString).deletingLastPathComponent
        guard Paths.lastComponent(folder) == "Wrapper" else { return nil }
        let wrapper = (folder as NSString).deletingLastPathComponent
        return Paths.pathExtension(Paths.lastComponent(wrapper)) == "app" ? wrapper : nil
    }

    /// Why an app bundle found by Spotlight isn't one to list, if it isn't.
    static func reasonToSkip(_ path: String) -> Skip? {
        let components = path.split(separator: "/").map(String.init)
        let folders = components.dropLast()
        if folders.contains(where: { bundleExtensions.contains(Paths.pathExtension($0)) }) { return .insideBundle }
        if folders.contains(where: { $0 == ".Trash" || $0 == ".Trashes" }) { return .trash }
        if folders.contains(where: { $0.caseInsensitiveCompare("Library") == .orderedSame }) { return .library }
        if folders.contains(where: { buildFolders.contains($0.lowercased()) }) { return .buildOutput }
        if folders.contains(where: { backupFolders.contains($0) }) { return .backup }
        if components.contains(where: { $0.hasPrefix(".") }) { return .hidden }
        if managedFolders.contains(where: { path.hasPrefix($0) }) { return .managed }
        return nil
    }

    static func isOnReadOnlyVolume(_ path: String) -> Bool {
        var volume = statfs()
        return statfs(path, &volume) == 0 && volume.f_flags & UInt32(MNT_RDONLY) != 0
    }

    /// Where Raker looks, with every link resolved, to tell where an app is.
    private struct Places {
        let applications: [String]
        let system: [String]
        /// The data volume, mounted inside the system volume.
        let data: [String]
        let volumes: String

        init(applications: [String], system: [String], volumes: String) {
            func resolved(_ path: String) -> String { (try? FileStatus.resolvedPath(path)) ?? path }
            self.applications = applications.map(resolved)
            self.system = system.map(resolved)
            data = self.system.map { Paths.join($0, "Volumes/Data") }
            self.volumes = resolved(volumes)
        }

        /// The path people see: /Applications rather than /System/Volumes/Data/Applications.
        func visiblePath(_ path: String) -> String {
            for root in data where path.hasPrefix(root + "/") {
                let visible = String(path.dropFirst(root.count))
                return FileManager.default.fileExists(atPath: visible) ? visible : path
            }
            return path
        }

        /// Part of macOS when macOS's own folders hold it, or it's on the system volume or protected
        /// by System Integrity Protection; in Applications when an Applications folder holds it or
        /// a link to it; elsewhere otherwise.
        func location(of path: String, isRestricted: Bool, listedIn: AppBundleInfo.Location?) -> AppBundleInfo.Location {
            let onSystemVolume = system.contains { Self.isInside(path, $0) } && !data.contains { Self.isInside(path, $0) }
            if listedIn == .system || onSystemVolume || isRestricted { return .system }
            if listedIn == .applications || applications.contains(where: { Self.isInside(path, $0) }) { return .applications }
            // Another volume's Applications folder.
            if let volume = volume(of: path), Self.isInside(path, Paths.join(Paths.join(volumes, volume), "Applications")) {
                return .applications
            }
            return .elsewhere
        }

        /// The name of the volume holding `path`, when it's mounted in the volumes folder.
        func volume(of path: String) -> String? {
            guard path.hasPrefix(volumes + "/") else { return nil }
            return path.dropFirst(volumes.count + 1).split(separator: "/").first.map(String.init)
        }

        static func isInside(_ path: String, _ folder: String) -> Bool {
            path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
        }
    }

    // MARK: Reading bundles

    /// Reads an app bundle's Info.plist, receipt and executable: a Mac app's, or an iPhone or
    /// iPad app's inside its wrapper.
    /// - Parameters:
    ///   - location: Where the app is; nil works it out from the path, with macOS's own folders
    ///     as the system volume and /Applications and ~/Applications as the Applications folders.
    ///   - volume: The volume it's on, when that isn't the startup disk.
    public static func info(at path: String, location: AppBundleInfo.Location? = nil,
                            volume: String? = nil) -> AppBundleInfo? {
        guard isFolder(path), !isSymlink(path), let bundle = BundleContents(app: path),
              let bundleID = bundle.plist["CFBundleIdentifier"] as? String, !bundleID.isEmpty
        else { return nil }
        let fileName = String(Paths.lastComponent(path).dropLast(4))
        let displayName = bundle.plist["CFBundleDisplayName"] as? String
        let bundleName = bundle.plist["CFBundleName"] as? String
        let name = [displayName, bundleName].compactMap { $0 }.first { !$0.isEmpty } ?? fileName
        var names: [String] = []
        for candidate in [fileName, displayName, bundleName].compactMap({ $0 }) where !names.contains(candidate) {
            names.append(candidate)
        }

        let location = location ?? {
            let places = Places(applications: standardFolders(), system: ["/System"], volumes: "/Volumes")
            var info = stat()
            let isRestricted = stat(path, &info) == 0 && info.st_flags & UInt32(SF_RESTRICTED) != 0
            return places.location(of: (try? FileStatus.resolvedPath(path)) ?? path, isRestricted: isRestricted,
                                   listedIn: nil)
        }()
        let source: AppBundleInfo.Source
        if location == .system {
            source = .apple
        } else if bundle.hasReceipt {
            source = .appStore
        } else if path.hasPrefix("/Applications/Setapp/") {
            source = .setapp
        } else {
            source = .direct
        }

        var architecture = AppBundleInfo.Architecture.unknown
        if let executable = bundle.plist["CFBundleExecutable"] as? String {
            architecture = MachO.architecture(ofExecutableAt: Paths.join(bundle.executableFolder, executable))
        }
        return AppBundleInfo(path: path, bundleID: bundleID, name: name,
                             version: bundle.plist["CFBundleShortVersionString"] as? String,
                             source: source, architecture: architecture, names: names,
                             platform: bundle.platform, location: location, volume: volume)
    }

    static func entries(of folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { !$0.hasPrefix(".") }
    }

    static func isFolder(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    private static func isSymlink(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
    }
}

/// Where an app bundle keeps its Info.plist and executable: a Mac app in Contents, and an
/// iPhone or iPad app in the bundle its wrapper holds.
struct BundleContents {
    let plist: [String: Any]
    let executableFolder: String
    let platform: AppBundleInfo.Platform
    let hasReceipt: Bool

    init?(app path: String) {
        let fileManager = FileManager.default
        if let plist = NSDictionary(contentsOfFile: Paths.join(path, "Contents/Info.plist")) as? [String: Any] {
            self.plist = plist
            executableFolder = Paths.join(path, "Contents/MacOS")
            platform = .mac
            hasReceipt = fileManager.fileExists(atPath: Paths.join(path, "Contents/_MASReceipt/receipt"))
        } else if let inner = Self.wrappedApp(in: path),
                  let plist = NSDictionary(contentsOfFile: Paths.join(inner, "Info.plist")) as? [String: Any] {
            self.plist = plist
            executableFolder = inner
            platform = .iPhoneOrIPad
            // The App Store leaves its metadata beside the app it wraps.
            hasReceipt = fileManager.fileExists(atPath: Paths.join(path, "Wrapper/iTunesMetadata.plist"))
                || fileManager.fileExists(atPath: Paths.join(inner, "_MASReceipt/receipt"))
        } else {
            return nil
        }
    }

    /// The iPhone or iPad app in a wrapper: `Wrapper/<name>.app`, which `WrappedBundle` names.
    static func wrappedApp(in path: String) -> String? {
        let wrapper = Paths.join(path, "Wrapper")
        let apps = AppInventory.entries(of: wrapper).filter {
            Paths.pathExtension($0) == "app" && AppInventory.isFolder(Paths.join(wrapper, $0))
        }.sorted()
        let link = (try? FileManager.default.destinationOfSymbolicLink(atPath: Paths.join(path, "WrappedBundle")))
            .map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        let named = link.flatMap { link in apps.first { $0 == Paths.lastComponent(link) } }
        return (named ?? apps.first).map { Paths.join(wrapper, $0) }
    }
}

/// Reads which processors an executable was built for, from its Mach-O header.
enum MachO {
    private static let arm64: UInt32 = 0x0100_000C
    private static let x86_64: UInt32 = 0x0100_0007

    static func architecture(ofExecutableAt path: String) -> AppBundleInfo.Architecture {
        guard let handle = FileHandle(forReadingAtPath: path) else { return .unknown }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4096), header.count >= 8 else { return .unknown }
        let types = cpuTypes(in: header)
        switch (types.contains(arm64), types.contains(x86_64)) {
        case (true, true): return .universal
        case (true, false): return .appleSilicon
        case (false, true): return .intel
        case (false, false): return .unknown
        }
    }

    static func cpuTypes(in header: Data) -> Set<UInt32> {
        let bytes = [UInt8](header)
        func bigEndian(_ offset: Int) -> UInt32? {
            guard offset + 4 <= bytes.count else { return nil }
            return bytes[offset ..< offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
        }
        func littleEndian(_ offset: Int) -> UInt32? {
            guard offset + 4 <= bytes.count else { return nil }
            return bytes[offset ..< offset + 4].reversed().reduce(0) { $0 << 8 | UInt32($1) }
        }
        guard let magic = bigEndian(0) else { return [] }
        switch magic {
        case 0xCAFE_BABE, 0xCAFE_BABF:
            // A universal binary: a big-endian table of slices, 20 or 32 bytes each.
            let entrySize = magic == 0xCAFE_BABE ? 20 : 32
            guard let count = bigEndian(4), count < 32 else { return [] }
            return Set((0 ..< Int(count)).compactMap { bigEndian(8 + $0 * entrySize) })
        case 0xCFFA_EDFE, 0xCEFA_EDFE:
            // A single little-endian slice.
            return littleEndian(4).map { [$0] } ?? []
        default:
            return []
        }
    }
}
