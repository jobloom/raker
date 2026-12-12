import Darwin
import FileSystemKit
import Foundation
import RakerFoundation
import RakerModel
import SafetyPolicy

// System Settings › General › Storage files each byte of the startup disk under a category, and
// what no other category takes under System Data: it adds the other categories up and shows the
// rest of the used space as System Data, leaving purgeable space out, as available. Raker does the
// same sum with what it can measure, then names what that rest is made of.

/// What System Settings › General › Storage files under a category of its own, so not under
/// System Data.
public enum StorageCategory: String, CaseIterable, Sendable, Codable {
    case macOS
    case applications
    case personalFiles
    case iCloudDrive
    case mail
    case messages
    case developer
    case iOSFiles
    case musicCreation
    case trash
    case otherUsers

    public var title: String {
        switch self {
        case .macOS: "macOS"
        case .applications: "Applications"
        case .personalFiles: "Your files"
        case .iCloudDrive: "iCloud Drive"
        case .mail: "Mail"
        case .messages: "Messages"
        case .developer: "Developer"
        case .iOSFiles: "iOS Files"
        case .musicCreation: "Music Creation"
        case .trash: "Trash"
        case .otherUsers: "Other Users & Shared"
        }
    }

    /// What Raker counts in it.
    public var detail: String {
        switch self {
        case .macOS: "The sealed system volume, and the assets macOS keeps beside it, such as Apple Intelligence's models and voices."
        case .applications: "/Applications, and the Applications folder in your home folder."
        case .personalFiles: "The folders in your home folder: Documents, Desktop, Downloads, Pictures with the Photos library, Music, Movies and any you made."
        case .iCloudDrive: "What iCloud Drive keeps downloaded on this Mac."
        case .mail: "Mail's mailboxes and the attachments in them."
        case .messages: "Messages and their attachments."
        case .developer: "Xcode's build data, device support and simulator devices, in your Library's Developer folder."
        case .iOSFiles: "iPhone and iPad backups, and the software updates downloaded for them."
        case .musicCreation: "GarageBand's and Logic's sound libraries and Apple Loops."
        case .trash: "What's in your Trash."
        case .otherUsers: "Other accounts' home folders, and the Shared folder."
        }
    }
}

/// A part of System Data Raker can name.
public enum SystemDataPart: String, CaseIterable, Sendable, Codable {
    // In the order places are attributed: the most specific first. The sleep image can be on the
    // VM volume, which swap counts whole.
    case sleepImage
    case swap
    case simulatorRuntimes
    case virtualMachines
    case mailDownloads
    case caches
    case logs
    case indexes
    case macOSVolumes
    case systemDatabases
    case libraryData
    case packages
    case hiddenItems
    case appData
    case localSnapshots

    public var title: String {
        switch self {
        case .swap: "Swap"
        case .sleepImage: "Sleep image"
        case .simulatorRuntimes: "Simulator runtimes"
        case .virtualMachines: "VM and container disks"
        case .mailDownloads: "Mail downloads"
        case .caches: "Caches and temporary files"
        case .logs: "Logs"
        case .indexes: "Indexes and document versions"
        case .macOSVolumes: "Startup, recovery and update volumes"
        case .systemDatabases: "macOS's databases"
        case .libraryData: "App data for every account"
        case .packages: "Packages in /opt and /usr/local"
        case .hiddenItems: "Hidden items in your home folder"
        case .appData: "App data in your Library"
        case .localSnapshots: "Local snapshots"
        }
    }

    /// What it is, and what can be done about it.
    public var explanation: String {
        switch self {
        case .swap:
            "Memory macOS moved to the disk to make room in RAM. macOS frees it as apps quit and when the Mac restarts."
        case .sleepImage:
            "A copy of memory the Mac writes before it goes into deep sleep, so it wakes up where it left off. macOS keeps and reuses it."
        case .simulatorRuntimes:
            "The iOS, watchOS, tvOS and visionOS systems Xcode's Simulator runs. Xcode downloads them and removes them in Xcode › Settings › Components."
        case .virtualMachines:
            "Disks of virtual machines and containers: Docker Desktop, OrbStack, UTM, Colima, Lima, Podman, Tart, Vagrant and Android emulators. Each is removed in its own app."
        case .mailDownloads:
            "Copies of attachments Mail saved when you opened them. Mail can download them again."
        case .caches:
            "Files apps and macOS keep so they work faster, and temporary files: in your Library, in apps' containers, in the system Library, and in the folders macOS keeps for each user. Apps rebuild what's missing; Clean › Caches & Temporary Files finds what can go."
        case .logs:
            "Records apps and macOS write as they run, macOS's own unified log included, which macOS trims on its own."
        case .indexes:
            "Spotlight's index, the record of file changes that apps and Time Machine read, and the earlier versions of documents apps keep as you work. Only root can read them, so measuring them asks for an administrator's password."
        case .macOSVolumes:
            "Volumes macOS keeps beside the system volume: Preboot, with what the Mac needs to start up and parts of macOS that update on their own; Recovery; and Update, for an update on its way. macOS manages them."
        case .systemDatabases:
            "/private/var/db, where macOS keeps records of its own, such as installer receipts and its services' settings, besides its logs. No root operation touches it, so Raker reads what you can."
        case .libraryData:
            "What apps and macOS keep in /Library, the Library every account shares: support files, plug-ins, frameworks and the Command Line Tools, besides its caches and logs."
        case .packages:
            "Tools installed for the command line, such as Homebrew's or MacPorts', which their package manager updates and removes."
        case .hiddenItems:
            "Folders and files whose names start with a dot, where tools such as npm, Visual Studio Code or Docker keep their data and caches."
        case .appData:
            "What apps keep in your Library besides their caches and logs: support files, sandbox and group containers, settings and saved state."
        case .localSnapshots:
            LocalSnapshots.systemDataNote
        }
    }

    /// What isn't attributed to any part.
    public static let unaccountedTitle = "Not attributed"
    public static let unaccountedExplanation = "The rest of what System Settings counts as System Data: what only root "
        + "can read, such as the protected parts of /private/var/db; blocks two places share as clones, which count as "
        + "neither one's own; what local snapshots hold; and the file system's own records."
}

/// One place Raker measures for the explanation, and what it counts toward.
public struct SystemDataLocation: Sendable, Hashable {
    public enum Owner: Sendable, Hashable {
        /// A category System Settings shows apart from System Data.
        case category(StorageCategory)
        case part(SystemDataPart)
    }

    public enum Place: Sendable, Hashable, Codable {
        /// A file or folder, by its path as the root shows it.
        case path(String)
        /// A volume of the startup disk's container, by where it's mounted, sized from what macOS
        /// reports. The system volume, mounted at "/", holds none of the paths: everything else
        /// the root shows is on the Data volume.
        case volume(String)

        /// The path, or the volume's mount point.
        public var path: String {
            switch self {
            case .path(let path), .volume(let path): path
            }
        }
    }

    public let owner: Owner
    public let place: Place

    public init(_ owner: Owner, _ place: Place) {
        self.owner = owner
        self.place = place
    }
}

/// Where the explanation measures: the person's home folder, and the disk.
public struct SystemDataEnvironment: Sendable, Hashable {
    /// The person's home folder, as the root shows it.
    public var home: String
    /// "" for the real disk. Tests lay a disk out in a folder that stands in for "/".
    public var rootPrefix: String
    /// The Data volume's own folders, such as Spotlight's index, are here: /System/Volumes/Data.
    public var dataVolume: String
    /// The startup disk's volumes as macOS reported them: the system volume and the others. Nil
    /// when the disk isn't laid out as a system volume and a Data volume.
    public var volumes: StartupDisk.Volumes?

    public init(home: String, rootPrefix: String = "", dataVolume: String = "/System/Volumes/Data",
                volumes: StartupDisk.Volumes?) {
        self.home = home
        self.rootPrefix = rootPrefix
        self.dataVolume = dataVolume
        self.volumes = volumes
    }

    /// This Mac: the person's home folder and the startup disk, its volumes measured now.
    public static func current() -> SystemDataEnvironment {
        let home = (try? FileStatus.resolvedPath(NSHomeDirectory())) ?? NSHomeDirectory()
        return SystemDataEnvironment(home: home, volumes: StartupDisk.current()?.measuredVolumes())
    }

    /// Where a path, as the root shows it, is on disk.
    public func diskPath(_ path: String) -> String {
        rootPrefix.isEmpty ? path : rootPrefix + path
    }

    func isInHome(_ path: String) -> Bool {
        path == home || path.hasPrefix(home.hasSuffix("/") ? home : home + "/")
    }
}

/// What one place measured.
public struct SystemDataSize: Sendable, Hashable, Codable {
    public enum Source: String, Sendable, Hashable, Codable {
        /// Read as the person.
        case person
        /// Read as root, through `raker root measure` after an administrator's password.
        case administrator
        /// What macOS reports the volume uses.
        case volume
    }

    /// Blocks on disk, every item counted once.
    public var allocated: UInt64
    /// What only this place uses: blocks shared with a clone elsewhere, held by a snapshot, or
    /// reached through a hard link from elsewhere left out, as removing it would free (private
    /// size). A clone of an app, such as the copy a browser keeps to check its own signature,
    /// shares its blocks with the app and so takes no space of its own.
    public var own: UInt64
    /// Part of it couldn't be read, so the sizes are lower bounds.
    public var isPartial: Bool
    /// It couldn't be read at all: macOS privacy protection or permissions refused it.
    public var isRefused: Bool
    public var source: Source

    public init(allocated: UInt64, own: UInt64, isPartial: Bool = false, isRefused: Bool = false, source: Source = .person) {
        self.allocated = allocated
        self.own = min(own, allocated)
        self.isPartial = isPartial
        self.isRefused = isRefused
        self.source = source
    }
}

/// A folder as `raker root measure --json` prints it.
public struct RootFolderMeasurement: Codable, Sendable, Hashable {
    public var path: String
    public var allocatedBytes: UInt64?
    public var logicalBytes: UInt64?
    public var items: Int?
    /// Folders inside it couldn't be read, by root either.
    public var partial: Bool?
    /// Why root didn't measure it.
    public var refusal: String?

    public init(path: String, allocatedBytes: UInt64?, logicalBytes: UInt64? = nil, items: Int? = nil, partial: Bool? = nil,
                refusal: String? = nil) {
        self.path = path
        self.allocatedBytes = allocatedBytes
        self.logicalBytes = logicalBytes
        self.items = items
        self.partial = partial
        self.refusal = refusal
    }

    /// The folders in what `raker root measure --json` printed.
    public static func decode(_ text: String) throws -> [RootFolderMeasurement] {
        try JSONDecoder().decode([RootFolderMeasurement].self, from: Data(text.utf8))
    }
}

/// Everything measured for one explanation; `report` explains it.
public struct SystemDataMeasurement: Sendable {
    public var environment: SystemDataEnvironment
    /// Every place, with what it counts toward, in the order they're attributed.
    public var locations: [SystemDataLocation]
    public var sizes: [SystemDataLocation.Place: SystemDataSize]
    /// The startup disk's space, as macOS reports it.
    public var space: VolumeSpace
    /// The startup disk's local snapshots; nil when they weren't listed.
    public var snapshots: Result<[LocalSnapshot], LocalSnapshots.Problem>?
    public var measuredAt: Date
    /// Folders an administrator's measuring didn't measure, with why, by path.
    public var rootRefusals: [String: String] = [:]

    public init(environment: SystemDataEnvironment, locations: [SystemDataLocation], sizes: [SystemDataLocation.Place: SystemDataSize],
                space: VolumeSpace, snapshots: Result<[LocalSnapshot], LocalSnapshots.Problem>?, measuredAt: Date = Date()) {
        self.environment = environment
        self.locations = locations
        self.sizes = sizes
        self.space = space
        self.snapshots = snapshots
        self.measuredAt = measuredAt
    }

    public var report: SystemDataReport { SystemDataExplainer.report(for: self) }

    /// Takes in what root measured: a folder root read more of than the person could gets root's
    /// size. What root read beyond the person counts as the folder's own, since what the person
    /// read already says what's shared. A folder root read less of keeps the person's size, as
    /// one inside what Raker never asks root to read.
    public mutating func merge(_ measured: [RootFolderMeasurement]) {
        for folder in measured {
            let place = SystemDataLocation.Place.path(folder.path)
            guard locations.contains(where: { $0.place == place }) else { continue }
            guard folder.refusal == nil, let allocated = folder.allocatedBytes else {
                rootRefusals[folder.path] = folder.refusal ?? "it wasn't measured"
                continue
            }
            rootRefusals[folder.path] = nil
            var size = sizes[place] ?? SystemDataSize(allocated: 0, own: 0, isRefused: true)
            guard allocated > size.allocated || (allocated == size.allocated && size.isRefused) else {
                if allocated == size.allocated, folder.partial == false { size.isPartial = false }
                sizes[place] = size
                continue
            }
            size.own += allocated - size.allocated
            size.allocated = allocated
            size.isPartial = folder.partial ?? false
            size.isRefused = false
            size.source = .administrator
            sizes[place] = size
        }
    }
}

/// System Data explained: how much there is, what it's made of, and what's left unattributed.
public struct SystemDataReport: Sendable {
    /// One place's share.
    public struct Location: Sendable, Hashable {
        public var path: String
        /// What it adds: its size, less what's inside it that counts elsewhere.
        public var bytes: UInt64
        public var isPartial: Bool
        public var isRefused: Bool
        public var source: SystemDataSize.Source
    }

    /// A part of System Data.
    public struct Segment: Sendable, Identifiable {
        public var part: SystemDataPart
        public var bytes: UInt64
        /// Its places that add something or couldn't be read, largest first.
        public var locations: [Location]
        public var id: SystemDataPart { part }

        /// Part of it couldn't be read, so it may be larger.
        public var isPartial: Bool { locations.contains { $0.isPartial || $0.isRefused } }
        public var measuredByAdministrator: Bool { locations.contains { $0.source == .administrator } }
    }

    /// A category System Settings shows apart.
    public struct Category: Sendable, Identifiable {
        public var category: StorageCategory
        public var bytes: UInt64
        public var locations: [Location]
        public var id: StorageCategory { category }

        public var isPartial: Bool { locations.contains { $0.isPartial || $0.isRefused } }
    }

    public var space: VolumeSpace
    /// The used space System Settings shows: purgeable space counts as available there.
    public var used: UInt64
    public var categories: [Category]
    public var categoriesBytes: UInt64
    /// System Data as System Settings works it out: what's used, less every other category.
    public var estimate: UInt64
    /// Every part, in the order places are attributed.
    public var segments: [Segment]
    public var partsBytes: UInt64
    /// What no part takes: the estimate less the parts.
    public var unaccounted: UInt64
    /// The parts and what's unaccounted, together: the estimate, or the parts alone when what
    /// they measured comes to more.
    public var total: UInt64
    /// The parts measured more than the estimate leaves, as when System Settings would count part
    /// of them as purgeable.
    public var partsExceedEstimate: Bool
    public var snapshots: Result<[LocalSnapshot], LocalSnapshots.Problem>?
    /// Folders an administrator's measuring can read more of, as the root shows them.
    public var rootFolders: [String]
    /// Folders an administrator's measuring didn't measure, with why.
    public var rootRefusals: [String: String]
    /// Places in the home folder macOS privacy protection kept Raker out of: Full Disk Access opens them.
    public var refusedInHome: [String]
    public var measuredAt: Date

    public func segment(_ part: SystemDataPart) -> Segment? { segments.first { $0.part == part } }
    public func category(_ category: StorageCategory) -> Category? { categories.first { $0.category == category } }

    /// The parts with something in them, largest first.
    public var largestSegments: [Segment] {
        segments.filter { $0.bytes > 0 }.sorted { $0.bytes > $1.bytes }
    }
}

/// Measures what System Data is made of and explains it (architecture §10.1).
public enum SystemDataExplainer {
    /// Measures System Data on this Mac, as the person: every place Raker attributes, the disk's
    /// space and volumes, and the local snapshots. Reads metadata only, and changes nothing.
    /// Blocks; call it off the main thread.
    /// - Returns: Nil when cancelled.
    public static func measure(
        environment: SystemDataEnvironment = .current(), space: VolumeSpace,
        snapshots: Result<[LocalSnapshot], LocalSnapshots.Problem>?, cancellation: CancellationFlag = CancellationFlag(),
        progress: @Sendable (_ measured: Int, _ total: Int) -> Void = { _, _ in }
    ) -> SystemDataMeasurement? {
        let locations = locations(in: environment)
        guard let sizes = measure(locations, in: environment, cancellation: cancellation, progress: progress) else { return nil }
        return SystemDataMeasurement(environment: environment, locations: locations, sizes: sizes, space: space, snapshots: snapshots)
    }

    // MARK: Where

    /// Every place to measure, with what it counts toward, in the order places are attributed:
    /// the categories System Settings shows apart first, then the parts of System Data, the most
    /// specific first. A place inside one listed before it adds nothing of its own; a place
    /// holding one listed before it adds what's left around it.
    /// - Parameter listing: The names in a folder on disk; nil when it can't be read.
    public static func locations(in environment: SystemDataEnvironment,
                                 listing: (String) -> [String]? = names(in:)) -> [SystemDataLocation] {
        let home = environment.home
        var result: [SystemDataLocation] = []
        func add(_ owner: SystemDataLocation.Owner, _ paths: [String]) {
            result += paths.map { SystemDataLocation(owner, .path($0)) }
        }
        /// The items in a folder, or the folder itself when it can't be listed.
        func children(of folder: String, where include: (String) -> Bool = { _ in true }) -> [String] {
            guard let names = listing(environment.diskPath(folder)) else { return [folder] }
            return names.filter(include).sorted().map { Paths.join(folder, $0) }
        }
        func inHome(_ relative: String) -> String { Paths.join(home, relative) }
        let personName = Paths.lastComponent(home)
        let otherVolumes = environment.volumes?.others ?? []
        let vmVolume = otherVolumes.first { Paths.lastComponent($0.mountPath) == "VM" }

        // What System Settings shows apart.
        if environment.volumes?.system != nil { result.append(SystemDataLocation(.category(.macOS), .volume("/"))) }
        add(.category(.macOS), children(of: "/System/Library/AssetsV2") { !isSimulatorRuntimeAsset($0) }
            + ["/System/Library/Assets", "/System/Library/PreinstalledAssets", "/System/Library/PreinstalledAssetsV2",
               "/System/Library/Speech"])
        add(.category(.applications), ["/Applications", inHome("Applications")])
        add(.category(.personalFiles), children(of: home) { !$0.hasPrefix(".") && $0 != "Library" })
        add(.category(.iCloudDrive), [inHome("Library/Mobile Documents")])
        add(.category(.mail), [inHome("Library/Mail")])
        add(.category(.messages), [inHome("Library/Messages")])
        add(.category(.developer), [inHome("Library/Developer")])
        add(.category(.iOSFiles), [
            inHome("Library/Application Support/MobileSync/Backup"), inHome("Library/iTunes/iPhone Software Updates"),
            inHome("Library/iTunes/iPad Software Updates"), inHome("Library/iTunes/iPod Software Updates"),
        ])
        add(.category(.musicCreation), [
            "/Library/Application Support/GarageBand", "/Library/Application Support/Logic", "/Library/Audio/Apple Loops",
            "/Library/Audio/Apple Loops Index", "/Library/Audio/Impulse Responses",
        ])
        add(.category(.trash), [inHome(".Trash")])
        add(.category(.otherUsers), children(of: "/Users") { $0 != personName && $0 != ".localized" })

        // System Data's parts, the most specific first.
        if let vmVolume { result.append(SystemDataLocation(.part(.swap), .volume(vmVolume.mountPath))) }
        let vm = listing(environment.diskPath("/private/var/vm")) ?? []
        add(.part(.swap), vm.filter { $0.hasPrefix("swapfile") }.sorted().map { "/private/var/vm/" + $0 })
        add(.part(.sleepImage), ["/private/var/vm/sleepimage"] + (vmVolume.map { [$0.mountPath + "/sleepimage"] } ?? []))
        add(.part(.simulatorRuntimes), [
            "/Library/Developer/CoreSimulator/Images", "/Library/Developer/CoreSimulator/Profiles/Runtimes",
            "/Library/Developer/CoreSimulator/Cryptex",
        ] + (listing(environment.diskPath("/System/Library/AssetsV2")) ?? []).filter(isSimulatorRuntimeAsset).sorted()
            .map { "/System/Library/AssetsV2/" + $0 })
        add(.part(.virtualMachines), [
            inHome("Library/Containers/com.docker.docker/Data/vms"), inHome("Library/Group Containers/HUAQ24HBR6.dev.orbstack/data"),
            inHome(".orbstack"), inHome("Library/Containers/com.utmapp.UTM/Data/Documents"),
            inHome("Library/Application Support/com.apple.container"), inHome(".colima"), inHome(".lima"),
            inHome(".local/share/containers/podman/machine"), inHome(".tart"), inHome(".vagrant.d/boxes"), inHome(".android/avd"),
        ])
        add(.part(.mailDownloads), [inHome("Library/Containers/com.apple.mail/Data/Library/Mail Downloads"), inHome("Library/Mail Downloads")])
        add(.part(.caches), [inHome("Library/Caches")]
            + (listing(environment.diskPath(inHome("Library/Containers"))) ?? []).sorted()
            .map { inHome("Library/Containers/\($0)/Data/Library/Caches") }
            + (listing(environment.diskPath(inHome("Library/Group Containers"))) ?? []).sorted()
            .map { inHome("Library/Group Containers/\($0)/Library/Caches") }
            + ["/Library/Caches", "/System/Library/Caches", "/private/var/folders", "/private/tmp", "/private/var/tmp"])
        add(.part(.logs), [inHome("Library/Logs"), "/Library/Logs", "/private/var/log", "/private/var/db/diagnostics",
                           "/private/var/db/uuidtext"])
        let data = environment.dataVolume
        add(.part(.indexes), [data + "/.Spotlight-V100", data + "/.fseventsd", data + "/.DocumentRevisions-V100"])
        result += otherVolumes.filter { $0.mountPath != vmVolume?.mountPath }
            .map { SystemDataLocation(.part(.macOSVolumes), .volume($0.mountPath)) }
        add(.part(.systemDatabases), ["/private/var/db"])
        add(.part(.libraryData), children(of: "/Library"))
        add(.part(.packages), ["/opt", "/usr/local"])
        add(.part(.hiddenItems), children(of: home) { $0.hasPrefix(".") })
        add(.part(.appData), children(of: inHome("Library")))
        return result
    }

    /// A MobileAsset folder of simulator runtimes Xcode downloaded, such as
    /// com_apple_MobileAsset_iOSSimulatorRuntime.
    static func isSimulatorRuntimeAsset(_ name: String) -> Bool {
        name.hasPrefix("com_apple_MobileAsset_") && name.hasSuffix("SimulatorRuntime")
    }

    /// The names in a folder on disk, without following a symlink to it; nil when it isn't a
    /// folder or can't be read.
    public static func names(in path: String) -> [String]? {
        guard let status = try? FileStatus.of(path), status.isDirectory, !status.isSymlink else { return nil }
        return try? FileManager.default.contentsOfDirectory(atPath: path)
    }

    // MARK: Measuring

    /// Measures each place once, as the person: folders by walking them without following a
    /// symlink or leaving their volume, and volumes from what macOS reports.
    /// - Returns: Nil when cancelled.
    public static func measure(_ locations: [SystemDataLocation], in environment: SystemDataEnvironment,
                               cancellation: CancellationFlag = CancellationFlag(),
                               progress: @Sendable (_ measured: Int, _ total: Int) -> Void = { _, _ in })
        -> [SystemDataLocation.Place: SystemDataSize]? {
        var places: [SystemDataLocation.Place] = []
        var seen = Set<SystemDataLocation.Place>()
        for location in locations where seen.insert(location.place).inserted {
            places.append(location.place)
        }
        var sizes: [SystemDataLocation.Place: SystemDataSize] = [:]
        for (index, place) in places.enumerated() {
            guard !cancellation.isCancelled else { return nil }
            switch place {
            case .volume(let mountPath):
                if let bytes = volumeBytes(mountPath, in: environment) {
                    sizes[place] = SystemDataSize(allocated: bytes, own: bytes, source: .volume)
                }
            case .path(let path):
                let disk = environment.diskPath(path)
                if let measured = PathMeasurer.measure(disk, cancellation: cancellation) {
                    sizes[place] = SystemDataSize(allocated: measured.size.allocated,
                                                  own: measured.size.reclaimable ?? measured.size.allocated,
                                                  isPartial: measured.isPartial, isRefused: measured.isRefused)
                } else if cancellation.isCancelled {
                    return nil
                } else if isRefused(disk) {
                    sizes[place] = SystemDataSize(allocated: 0, own: 0, isRefused: true)
                }
            }
            progress(index + 1, places.count)
        }
        return sizes
    }

    static func volumeBytes(_ mountPath: String, in environment: SystemDataEnvironment) -> UInt64? {
        guard let volumes = environment.volumes else { return nil }
        if mountPath == "/" { return volumes.system }
        return volumes.others.first { $0.mountPath == mountPath }?.usedBytes
    }

    /// Whether looking at the item itself was refused, rather than it not being there.
    static func isRefused(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) != 0 else { return false }
        return errno == EACCES || errno == EPERM
    }

    // MARK: Explaining

    /// Explains a measurement: the categories System Settings shows apart, the estimate of System
    /// Data they leave, each part, and what's left. Pure: reads nothing from the disk.
    public static func report(for measurement: SystemDataMeasurement) -> SystemDataReport {
        let shares = shares(of: measurement.locations, sizes: measurement.sizes)
        /// A place that counts here: measured, and not inside one counted before it.
        func location(_ index: Int) -> SystemDataReport.Location? {
            let place = measurement.locations[index].place
            guard let share = shares[index], let size = measurement.sizes[place] else { return nil }
            return SystemDataReport.Location(path: place.path, bytes: share, isPartial: size.isPartial,
                                             isRefused: size.isRefused, source: size.source)
        }
        func locations(of owner: SystemDataLocation.Owner) -> [SystemDataReport.Location] {
            measurement.locations.indices.filter { measurement.locations[$0].owner == owner }
                .compactMap(location)
                .filter { $0.bytes > 0 || $0.isRefused || $0.isPartial }
                .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.path < $1.path }
        }

        let categories = StorageCategory.allCases.map { category in
            let found = locations(of: .category(category))
            return SystemDataReport.Category(category: category, bytes: found.reduce(0) { $0 &+ $1.bytes }, locations: found)
        }
        let segments = SystemDataPart.allCases.map { part in
            let found = locations(of: .part(part))
            return SystemDataReport.Segment(part: part, bytes: found.reduce(0) { $0 &+ $1.bytes }, locations: found)
        }
        let space = measurement.space
        let used = space.total > space.availableIncludingPurgeable ? space.total - space.availableIncludingPurgeable : 0
        let categoriesBytes = categories.reduce(0) { $0 &+ $1.bytes }
        let estimate = used > categoriesBytes ? used - categoriesBytes : 0
        let partsBytes = segments.reduce(0) { $0 &+ $1.bytes }
        let total = max(estimate, partsBytes)
        return SystemDataReport(
            space: space, used: used, categories: categories, categoriesBytes: categoriesBytes, estimate: estimate,
            segments: segments, partsBytes: partsBytes, unaccounted: total - partsBytes, total: total,
            partsExceedEstimate: partsBytes > estimate, snapshots: measurement.snapshots,
            rootFolders: rootFolders(measurement), rootRefusals: measurement.rootRefusals,
            refusedInHome: refusedInHome(measurement), measuredAt: measurement.measuredAt)
    }

    /// What each place adds, by its index in `locations`, in the order they're attributed:
    /// categories in the order they're declared, then parts. A place inside one before it has no
    /// share, since that one counted it; otherwise it adds its size less the places before it
    /// that it holds, each subtracted once, at the outermost. Categories count every block a
    /// place holds, as System Settings does; parts count what's the place's own, so blocks a part
    /// shares with an app or a document count with them. A place that wasn't measured, because
    /// it isn't there, has no share and holds nothing.
    static func shares(of locations: [SystemDataLocation], sizes: [SystemDataLocation.Place: SystemDataSize]) -> [Int: UInt64] {
        let order = locations.indices.sorted { first, second in
            let a = rank(locations[first].owner)
            let b = rank(locations[second].owner)
            return a != b ? a < b : first < second
        }
        var shares: [Int: UInt64] = [:]
        var earlier: [SystemDataLocation.Place] = []
        for index in order {
            let location = locations[index]
            guard let size = sizes[location.place] else { continue }
            defer { earlier.append(location.place) }
            if earlier.contains(where: { holds($0, location.place) }) { continue }
            let inside = Set(earlier.filter { $0 != location.place && holds(location.place, $0) })
            let outermost = inside.filter { place in !inside.contains { $0 != place && holds($0, place) } }
            let held = outermost.reduce(UInt64(0)) { total, place in
                total &+ (sizes[place].map { value($0, for: location.owner) } ?? 0)
            }
            let own = value(size, for: location.owner)
            shares[index] = own > held ? own - held : 0
        }
        return shares
    }

    static func rank(_ owner: SystemDataLocation.Owner) -> Int {
        switch owner {
        case .category(let category): StorageCategory.allCases.firstIndex(of: category) ?? 0
        case .part(let part): StorageCategory.allCases.count + (SystemDataPart.allCases.firstIndex(of: part) ?? 0)
        }
    }

    static func value(_ size: SystemDataSize, for owner: SystemDataLocation.Owner) -> UInt64 {
        switch owner {
        case .category: size.allocated
        case .part: size.own
        }
    }

    /// Whether `outer` is `inner` or holds it. A volume other than the system volume holds what's
    /// below its mount point; the system volume holds none of the paths.
    static func holds(_ outer: SystemDataLocation.Place, _ inner: SystemDataLocation.Place) -> Bool {
        switch (outer, inner) {
        case let (.path(a), .path(b)):
            return a == b || b.hasPrefix(a.hasSuffix("/") ? a : a + "/")
        case let (.volume(mount), .path(path)):
            return mount != "/" && (path == mount || path.hasPrefix(mount + "/"))
        case let (.volume(a), .volume(b)):
            return a == b
        case (.path, .volume):
            return false
        }
    }

    /// Folders measured as the person that root could read more of, outside the person's home
    /// folder (macOS privacy protection there is for Full Disk Access to open, not root), and
    /// that root's measuring may read. Not the per-user folders in /private/var/folders: System
    /// Integrity Protection marks them, so root's measuring leaves them unread, and the person's
    /// own is read in full.
    static func rootFolders(_ measurement: SystemDataMeasurement) -> [String] {
        var seen = Set<String>()
        return measurement.locations.compactMap { location -> String? in
            guard case .path(let path) = location.place, let size = measurement.sizes[location.place],
                  size.source == .person, size.isPartial || size.isRefused,
                  !measurement.environment.isInHome(path), path != "/private/var/folders",
                  measurement.rootRefusals[path] == nil,
                  case .success = SafetyPolicy.rootTarget(path, in: .measure),
                  seen.insert(path).inserted
            else { return nil }
            return path
        }
    }

    /// Places in the home folder that couldn't be read at all.
    static func refusedInHome(_ measurement: SystemDataMeasurement) -> [String] {
        var seen = Set<String>()
        return measurement.locations.compactMap { location -> String? in
            guard case .path(let path) = location.place, measurement.sizes[location.place]?.isRefused == true,
                  measurement.environment.isInHome(path), seen.insert(path).inserted
            else { return nil }
            return path
        }
    }

    /// The arguments for `raker root measure`, after `raker`, for these folders: one prompt
    /// measures them all.
    public static func rootMeasureArguments(personUID: uid_t, folders: [String]) -> [String] {
        ["root", "measure", "--json", "--user", String(personUID)] + folders
    }
}
