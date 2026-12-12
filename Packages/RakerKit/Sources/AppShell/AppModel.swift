import AppCatalog
import AppKit
import CleanEngine
import DuplicateEngine
import FileSystemKit
import Foundation
import Observation
import Persistence
import QuickLookThumbnailing
import RakerFoundation
import RakerModel
import RuleEngine
import SafetyPolicy
import ScanEngine
import SpaceIndex
import SystemKit
import VisualizationKit

/// What the user chose to scan.
public enum ScanScopeChoice: Hashable, Sendable {
    case downloads
    case home
    case folder(URL)
    /// The whole startup disk, such as Macintosh HD: every folder on it once, and macOS and the
    /// disk's other volumes as one item each.
    case startupDisk

    var path: String {
        switch self {
        case .downloads:
            FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path
                ?? Paths.join(NSHomeDirectory(), "Downloads")
        case .home:
            NSHomeDirectory()
        case .folder(let url):
            url.path
        case .startupDisk:
            "/"
        }
    }

    var title: String {
        switch self {
        case .downloads: "Downloads"
        case .home: "Home"
        case .folder(let url): url.lastPathComponent
        case .startupDisk: Self.startupDiskName
        }
    }

    /// The startup disk's name, as Finder shows it.
    static let startupDiskName = VolumeInfo.name(containing: "/").flatMap { $0.isEmpty ? nil : $0 } ?? "Macintosh HD"
}

/// App-wide state: navigation, the current scope and the latest scan.
@MainActor
@Observable
public final class AppModel {
    // `Section`, and each area's sections and screens, are in Areas/.

    public enum Phase: Equatable {
        case idle
        case scanning
        case finished
        case failed(String)
    }

    public var selection: Section? = .overview {
        didSet { inspect() }
    }
    public var scope: ScanScopeChoice = .downloads
    /// The startup disk the scope picker offers to scan whole; nil where macOS doesn't lay it out
    /// as a system volume and a Data volume. Tests point it at a folder laid out the same way.
    public var startupDisk: StartupDisk? = StartupDisk.current()

    // View state lives in the model rather than in views, so screens stay declarative and their
    // state is testable. Swift keeps stored properties in the class itself, so the state of each
    // area's screens is declared here, under the area's name, and what the area does with it is
    // in its file in Areas/. A screen added later keeps its state in a feature model of its own
    // (`featureModel(_:)`), so it needs nothing here.

    // Explore (Areas/ExploreArea.swift): Largest Items and Space Lens.
    /// Largest Items as a ranked list or as Space Lens; both show the same folder and selection.
    public var largestMode: LargestMode = .list
    public var lensColoring: LensColoring = .folder
    public var lensHovered: SunburstSegment<SizeTree.Index>.Key?
    @ObservationIgnored var lensCache: (folder: SizeTree.Index, segments: [SunburstSegment<SizeTree.Index>])?

    /// The folder shown in Largest Items.
    public var browsedIndex: SizeTree.Index? {
        didSet {
            inspectLocation()
            // Matches from another folder would be wrong here, even for a moment.
            if browsedIndex != oldValue { refreshLargestSearch(keepingMatches: false) }
        }
    }

    /// Largest Items' filters. With a name, kind, size or age, the list shows matches from every
    /// folder below the one shown; hidden items and package contents only on request.
    public var largestFilter = TreeFilter<StorageKind>() {
        didSet {
            if largestFilter != oldValue { refreshLargestSearch(keepingMatches: true) }
        }
    }
    /// What the filters found below the folder shown, largest first; nil while they don't narrow
    /// the list, or before the first search in this folder finishes.
    public internal(set) var largestMatches: [SizeTree.Index]?
    public internal(set) var isFilteringLargest = false
    /// When the items listed were last opened and where they came from, by path, read once each.
    public internal(set) var largestDetails: [String: ItemDetails] = [:]
    /// The order Largest Items lists its rows in: the largest first, unless a column is chosen.
    /// The rows are always the folder's largest items; this only orders them.
    var largestSortOrder = [KeyPathComparator(\LargestItemRow.bytes, order: .reverse)]
    @ObservationIgnored var largestSearchTask: Task<Void, Never>?
    @ObservationIgnored var largestSearchCancellation: CancellationFlag?
    /// Ignores a search whose scan or folder has since been replaced.
    @ObservationIgnored var largestSearchGeneration = 0

    public var largestSelection: Set<SizeTree.Index> = [] {
        didSet { inspectLocation() }
    }
    public var previewURL: URL?
    public var isChoosingFolder = false

    // The Overview's scan (Areas/OverviewArea.swift), which the areas read.
    public private(set) var phase: Phase = .idle
    public private(set) var progress: ScanProgress?
    public private(set) var report: ScanReport?
    public private(set) var breakdown: [StorageKind: UInt64] = [:]
    /// Each kind's three largest items in the last scan, as Largest Items lists that kind.
    public private(set) var kindLeaders: [StorageKind: [SizeTree.Index]] = [:]
    /// The Overview ring's segment under the pointer, or whose legend row is: a kind's raw value,
    /// or `unreadableSegment`.
    public var ringHovered: String?
    /// Whether the pointer is on the ring itself, which shows the hovered kind's card; on the
    /// legend, the row is enough.
    public var isPointerOnRing = false
    /// The ring's segment for locations the scan couldn't read, whose size is unknown.
    public static let unreadableSegment = "unreadable"
    /// Free space on the volume shown at the end of its previous scan, so the Overview can say
    /// how it changed since: the scan before the one shown, or, before any scan since launch,
    /// the last one. Nil until a volume has a scan to compare with.
    public private(set) var spaceAtPreviousScan: ScanSpace?

    /// Free space on a volume at the end of a scan.
    public struct ScanSpace: Equatable, Sendable {
        public let volumeID: String
        public let date: Date
        public let available: UInt64
    }

    /// How free space on the volume shown changed since its previous scan, and when that scan
    /// finished. Positive when there's more free space now.
    public var freeSpaceChange: (bytes: Int64, since: Date)? {
        guard let previous = spaceAtPreviousScan, previous.volumeID == volumeID, let volume else { return nil }
        return (Int64(clamping: volume.availableIncludingPurgeable) - Int64(clamping: previous.available), previous.date)
    }
    public private(set) var volume: VolumeSpace?
    public private(set) var volumeName = "Macintosh HD"
    /// The UUID of the volume shown, when it has one.
    public private(set) var volumeID: String?
    // Clean (Areas/CleanArea.swift): Caches & Temporary Files.
    public internal(set) var cleanupPhase: Phase = .idle
    public internal(set) var cleanupReport: RuleScanReport?
    // Cleaning the Tray, whichever areas its items came from.
    /// Settings › Cleanup: delete items a rule marks as rebuilding themselves (caches, temporary
    /// files, logs) permanently instead of moving them to the Trash. Off unless the person turns
    /// it on, and kept across launches. Even then each cleanup asks first, and nothing else is
    /// ever deleted permanently.
    public var permanentlyDeleteRebuildable: Bool {
        didSet {
            guard permanentlyDeleteRebuildable != oldValue else { return }
            preferences.set(permanentlyDeleteRebuildable, forKey: Self.permanentDeletionKey)
        }
    }
    public var isReviewingTray = false
    /// The question asked before a cleanup deletes anything permanently.
    public var isConfirmingPermanentDeletion = false
    public var isShowingReceipt = false
    public private(set) var isCleaning = false
    public private(set) var cleanupProgress: CleanupExecutor.Progress?
    public internal(set) var lastReceipt: CleanupReceipt?
    // History (Areas/HistoryArea.swift): Receipts.
    public internal(set) var receipts: [CleanupReceipt] = []
    /// Items History lists as in the Trash that are confirmed gone from it.
    public internal(set) var missingTrashItems: Set<UUID> = []
    public var restoreMessage: String?
    public internal(set) var isRestoring = false
    var historyGeneration = 0
    /// Settings › Saved Scans: save each full scan the Overview finishes, once, for What Grew.
    /// On in the app until the person turns it off (`live()`), and kept across launches.
    public var savesScansAutomatically: Bool {
        didSet {
            guard savesScansAutomatically != oldValue else { return }
            preferences.set(savesScansAutomatically, forKey: Self.savesScansKey)
        }
    }

    // Explore: Downloads & Installers, and Large & Old.
    public internal(set) var downloadsPhase: Phase = .idle
    public internal(set) var downloadsFindings: [Finding] = []
    public internal(set) var downloadsSkipped: [SkippedLocation] = []
    /// Chat apps' download folders listed with Downloads in the last scan.
    public internal(set) var chatDownloadFolders: [ChatDownloadFolder] = []
    public internal(set) var largePhase: Phase = .idle
    public internal(set) var largeFindings: [Finding] = []
    public var largeCriteria = PersonalFileFinder.LargeFileCriteria() {
        didSet { refreshLargeFiles() }
    }
    /// The order each group of Downloads and Large & Old is listed in: the largest first, unless
    /// a column is chosen.
    var personalSortOrder: [PersonalList: [KeyPathComparator<Finding>]] = [:]
    /// Groups of Downloads and Large & Old the person closed, by list and kind.
    public var collapsedFindingGroups: Set<String> = []

    // Explore: Duplicates.
    public internal(set) var duplicatesPhase: Phase = .idle
    public internal(set) var duplicateSets: [DuplicateSet] = []
    public internal(set) var duplicateProgress: DuplicateFinder.Progress?
    public var duplicateStrategy: SurvivorStrategy = .original {
        didSet {
            keeperOverrides = [:]
            stageDuplicates(duplicatesSelection)
        }
    }
    /// Copies the user chose to keep instead of the strategy's choice, by set ID.
    public internal(set) var keeperOverrides: [String: String] = [:]
    var duplicatesTask: Task<Void, Never>?

    // Across the areas: the person's rules, the Tray, access, Settings and the first run.
    /// Exclusions and locked originals, applied to every scan and cleanup.
    public private(set) var userRules: [UserRule] = []
    /// Folders whose duplicates stay, highest-ranked first.
    public private(set) var preferredFolders: [UserRule] = []
    public var isShowingPreferredFolders = false
    public var isChoosingPreferredFolder = false

    /// Items staged for cleaning from every section, kept across relaunches. Checking an item
    /// in any list stages it.
    public private(set) var tray = Tray()
    public var isChoosingExclusion = false

    /// What Raker knows about each protected area.
    public private(set) var access: AccessMap
    public var settingsTab: SettingsTab = .access
    public var isShowingSkipped = false
    public var isShowingUnreadable = false

    public enum SettingsTab: Hashable {
        case access
        case exclusions
        case cleanup
        case savedScans
        case storageMonitor
    }

    /// First run: a welcome, then what to scan first. The scan itself, on the Overview, is the
    /// last step.
    public var isShowingFirstRun: Bool
    public var firstRunStep: FirstRunStep = .welcome
    public var firstRunChoice: FirstRunChoice = .downloads
    public var isChoosingFirstRunFolder = false

    public enum FirstRunStep: Hashable {
        case welcome
        case chooseScope
    }

    public enum FirstRunChoice: Hashable {
        case downloads
        case home
        case folder
    }

    private static let accessKey = "access.remembered"
    private static let firstRunKey = "firstRun.completed"
    static let permanentDeletionKey = "cleanup.permanentlyDeleteRebuildable"
    static let savesScansKey = "savedScans.saveAutomatically"
    /// Free space at the end of the last scan of each volume, by the volume's UUID.
    static let scanSpaceKey = "overview.spaceAtLastScan"
    @ObservationIgnored private var activationObserver: (any NSObjectProtocol)?
    /// Where Settings › Cleanup and Saved Scans are kept: UserDefaults in the app, memory in tests.
    @ObservationIgnored let preferences: any PreferenceStore

    let engine = ScanEngine()
    let apps = LaunchServicesAppDirectory()
    let database: AppDatabase?
    /// The folder for `database`'s saved-scan files; nil turns saved scans off.
    let snapshotDirectory: URL?
    /// Free space in the menu bar, and notifications when it runs low.
    public let storageMonitor: StorageMonitorModel
    /// The main window last shown, so the menu bar can bring it forward instead of opening another.
    @ObservationIgnored public weak var mainWindow: NSWindow?
    /// Opens a main window. The main window and the menu bar set it from their environment.
    @ObservationIgnored public var openMainWindow: (@MainActor () -> Void)?
    var journal: JournalStore? { database?.journal }
    let metadata = SystemFileMetadata()
    let cloudFiles: any CloudFileChecking
    let rulePack = Result { () throws(RulePackError) -> RulePack in try RulePackLoader.baseline() }
    /// The rule pack's list of data apps manage, expanded for this Mac. Every list, comparison
    /// and cleanup gets it, so app data is never suggested and staging it always asks.
    let managedData: [ManagedLocation] = (try? RulePackLoader.baseline())?.managedData(in: .current()) ?? []
    /// The areas' feature models, by type, each made the first time its area asks for it.
    @ObservationIgnored private var featureModels: [ObjectIdentifier: AnyObject] = [:]
    private var scanTask: Task<Void, Never>?
    var cleanupScanTask: Task<Void, Never>?
    var downloadsTask: Task<Void, Never>?
    var downloadsCancellation: CancellationFlag?
    var largeTask: Task<Void, Never>?
    var largeCancellation: CancellationFlag?
    /// Ignores progress from a scan that has since been replaced.
    private var generation = 0
    /// What `report` scanned, to go back to when a later scan is stopped.
    private var reportScope: ScanScopeChoice?

    /// - Parameters:
    ///   - database: Where history, rules and the Tray are kept. Previews and tests pass one in
    ///     memory.
    ///   - snapshotDirectory: The folder for `database`'s saved-scan files: `AppPaths.snapshots`
    ///     for the database at `AppPaths.database`, and a folder of its own for any other. Nil
    ///     turns saved scans off. Opening the store removes files its index doesn't list, so a
    ///     folder never goes with another database.
    ///   - storageMonitor: The menu bar's storage monitor. By default it keeps its readings in
    ///     `database` and its settings in the standard UserDefaults; tests pass their own.
    ///   - preferences: Where Settings › Cleanup and Saved Scans are kept: the standard
    ///     UserDefaults. Tests keep them in memory.
    ///   - savesScansByDefault: Whether full scans are saved for What Grew until the person
    ///     chooses: yes in the app (`live()`), and no for a model made otherwise, as in tests.
    public init(
        database: AppDatabase? = try? AppDatabase.open(), snapshotDirectory: URL? = nil,
        cloudFiles: any CloudFileChecking = CloudFileProbe(), storageMonitor: StorageMonitorModel? = nil,
        preferences: any PreferenceStore = UserDefaults.standard, savesScansByDefault: Bool = false
    ) {
        self.database = database
        self.snapshotDirectory = snapshotDirectory
        self.storageMonitor = storageMonitor ?? StorageMonitorModel(store: database?.storageSamples)
        self.cloudFiles = cloudFiles
        self.preferences = preferences
        // Only a stored yes turns permanent deletion on; anything else leaves it off.
        permanentlyDeleteRebuildable = preferences.object(forKey: Self.permanentDeletionKey) as? Bool == true
        savesScansAutomatically = preferences.object(forKey: Self.savesScansKey) as? Bool ?? savesScansByDefault
        let defaults = UserDefaults.standard
        access = AccessMap(remembered: defaults.dictionary(forKey: Self.accessKey) as? [String: String] ?? [:])
        isShowingFirstRun = !defaults.bool(forKey: Self.firstRunKey)
        refreshVolume()
        spaceAtPreviousScan = lastScanSpace()
        refreshHistory()
        refreshUserRules()
        tray = Tray(items: (try? database?.tray.all()) ?? [])
        revalidateTray()
        refreshAccess()
        // Access given in System Settings shows up as soon as the person comes back.
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAccess() }
        }
    }

    /// The app's own model: the database in Application Support, with that database's folder
    /// of saved scans, saving each full scan for What Grew unless the person turned that off.
    /// The storage monitor starts reading if it's on, and each area starts what runs from launch.
    public static func live() -> AppModel {
        let model = AppModel(database: try? AppDatabase.open(), snapshotDirectory: AppPaths.snapshots,
                             savesScansByDefault: true)
        model.storageMonitor.start()
        for area in Sidebar.areas { area.launched(model) }
        return model
    }

    /// The app's one model of a type, made by `make` the first time it's asked for and kept for
    /// the app's lifetime. Areas declare their feature models with it in their own files, so a
    /// screen added later needs no stored property here:
    /// `var performance: PerformanceModel { featureModel { PerformanceModel() } }`.
    func featureModel<Model: AnyObject>(_ make: () -> Model) -> Model {
        let key = ObjectIdentifier(Model.self)
        if let model = featureModels[key] as? Model { return model }
        let model = make()
        featureModels[key] = model
        return model
    }

    // MARK: Menu bar

    /// Brings the main window forward, or opens one when none is open, and shows Raker in the
    /// Dock again.
    public func showMainWindow() {
        NSApp.setActivationPolicy(.regular)
        if let mainWindow, mainWindow.isVisible || mainWindow.isMiniaturized {
            if mainWindow.isMiniaturized { mainWindow.deminiaturize(nil) }
            mainWindow.makeKeyAndOrderFront(nil)
        } else {
            openMainWindow?()
        }
        NSApp.activate()
    }

    /// Called when the last window has closed. With the storage monitor on, Raker stays in the
    /// menu bar and lets go of what only a window shows; otherwise it quits.
    /// - Returns: Whether to keep running.
    public func keepRunningInMenuBar() -> Bool {
        guard storageMonitor.isEnabled else { return false }
        releaseIdleScanDetails()
        return true
    }

    /// Lets go of the last scan's tree, and of what the areas show only in a window, such as
    /// What Grew's comparison, while no window shows them. A scan or cleanup under way keeps its
    /// scan. The Tray stays as it is, and so do saved scans: their store stays open, so this
    /// never sweeps its folder again.
    public func releaseIdleScanDetails() {
        for area in Sidebar.areas { area.windowsClosed(self) }
        guard phase != .scanning, cleanupPhase != .scanning, downloadsPhase != .scanning,
              largePhase != .scanning, duplicatesPhase != .scanning, !isCleaning
        else { return }
        largestSelection = []
        lensHovered = nil
        lensCache = nil
        report = nil
        reportScope = nil
        browsedIndex = nil
        refreshLargestSearch(keepingMatches: false)
        largestDetails = [:]
        breakdown = [:]
        kindLeaders = [:]
        ringHovered = nil
        progress = nil
        phase = .idle
    }

    public var isScanning: Bool { phase == .scanning }

    public func toggleScan() {
        isScanning ? cancelScan() : startScan()
    }

    public func startScan() {
        scanTask?.cancel()
        generation += 1
        let current = generation
        let choice = self.scope
        // The whole disk walks its Data volume once; without one, it's a scan of the root.
        let scope = if choice == .startupDisk, let startupDisk { ScanScope.wholeDisk(startupDisk) } else { ScanScope(path: choice.path) }
        phase = .scanning
        progress = nil

        scanTask = Task {
            do throws(ScanError) {
                let report = try await engine.scan(scope, tallyingKinds: true) { progress in
                    Task { @MainActor in
                        guard self.generation == current, self.phase == .scanning else { return }
                        self.progress = progress
                    }
                }
                // A stopped scan read only part of the folder. Go back to the last complete one.
                guard report.completed else {
                    guard generation == current else { return }
                    if let reportScope { self.scope = reportScope }
                    phase = self.report == nil ? .idle : .finished
                    return
                }
                let tree = report.tree
                learnAccess { $0.learn(fromScanOf: tree.rootPath, skipped: report.skipped, homeDirectory: NSHomeDirectory()) }
                let summary = await Task.detached(priority: .userInitiated) {
                    StorageKindClassifier.summary(of: tree, under: tree.root, largest: 3)
                }.value
                guard generation == current else { return }
                // Indices into the old tree would point at other items in the new one.
                self.largestSelection = []
                self.lensHovered = nil
                self.lensCache = nil
                self.largestDetails = [:]
                self.largestMatches = nil
                self.report = report
                self.reportScope = choice
                self.breakdown = summary.bytes
                self.kindLeaders = summary.largest
                self.ringHovered = nil
                self.browsedIndex = tree.root
                // A filter kept from the last scan looks again in this one. The root's index is
                // the same in every tree, so setting it above may not have.
                refreshLargestSearch(keepingMatches: false)
                self.phase = .finished
                // Each area takes the new scan in, as Large & Old does, which lists from it.
                for area in Sidebar.areas { area.scanFinished(self, report) }
                refreshVolume()
                recordSpace(atEndOf: report)
            } catch {
                learnAccess(from: error)
                guard generation == current else { return }
                phase = .failed(Self.describe(error))
            }
            refreshVolume()
        }
    }

    /// While a scan runs: the total of the last scan of the same folder, which the ring fills
    /// toward. Nil for a folder not scanned before, whose ring shows only proportions.
    public var expectedScanTotal: UInt64? {
        guard phase == .scanning, reportScope == scope, !breakdown.isEmpty else { return nil }
        return breakdown.values.reduce(0, &+)
    }

    /// For a finished scan of the whole startup disk: what it counted, next to what macOS
    /// reports as used.
    public struct DiskAccounting: Equatable, Sendable {
        /// What the scan counted: every file it read, and each volume it measured as one item.
        public let counted: UInt64
        /// What macOS reports as used, as Finder shows it: the disk's size less what's
        /// available, with space macOS can free on its own counted as available.
        public let used: UInt64
        /// The sealed system volume, shown as one item, "macOS"; nil when macOS didn't say.
        public let system: UInt64?
        /// The disk's other volumes, measured as one item each, such as Preboot and VM.
        public let volumes: [StartupDisk.Volume]

        /// The counted share of what's used: 1 when the scan found all of it.
        public var share: Double { used > 0 ? Double(counted) / Double(used) : 0 }
    }

    /// What the last scan of the whole startup disk counted, next to what macOS reports as used;
    /// nil for a folder, and while a scan runs.
    public var diskAccounting: DiskAccounting? {
        guard phase == .finished, let report, let volumes = report.scope.startupDisk?.volumes, let volume else { return nil }
        return DiskAccounting(counted: report.tree.allocatedSize(of: report.tree.root),
                              used: volume.total - min(volume.total, volume.availableIncludingPurgeable),
                              system: volumes.system, volumes: volumes.others)
    }

    /// Keeps the free space at the end of this scan, and makes the one before it the space the
    /// Overview compares with.
    private func recordSpace(atEndOf report: ScanReport) {
        guard let volume, let id = report.volumeID, id == volumeID else { return }
        var records = preferences.object(forKey: Self.scanSpaceKey) as? [String: [String: Any]] ?? [:]
        spaceAtPreviousScan = Self.scanSpace(records[id], volumeID: id)
        records[id] = ["date": report.finishedAt.timeIntervalSince1970,
                       "available": NSNumber(value: volume.availableIncludingPurgeable)]
        preferences.set(records, forKey: Self.scanSpaceKey)
    }

    /// The free space kept at the end of the last scan of the volume shown.
    private func lastScanSpace() -> ScanSpace? {
        guard let id = volumeID, let records = preferences.object(forKey: Self.scanSpaceKey) as? [String: [String: Any]]
        else { return nil }
        return Self.scanSpace(records[id], volumeID: id)
    }

    private static func scanSpace(_ record: [String: Any]?, volumeID: String) -> ScanSpace? {
        guard let seconds = (record?["date"] as? NSNumber)?.doubleValue,
              let available = (record?["available"] as? NSNumber)?.uint64Value
        else { return nil }
        return ScanSpace(volumeID: volumeID, date: Date(timeIntervalSince1970: seconds), available: available)
    }

    public func cancelScan() {
        scanTask?.cancel()
    }

    /// An installed app's name, or the bundle ID when no app is installed for it.
    public func appName(for bundleID: String) -> String {
        apps.installedApp(bundleID: bundleID)?.name ?? bundleID
    }

    // MARK: Cleaning

    /// Apps that must quit before some staged items can be cleaned.
    public var appsBlockingTray: [String] {
        let bundleIDs = Set(tray.findings.flatMap(\.constraints).compactMap { constraint -> String? in
            if case .requiresQuit(let bundleID) = constraint, apps.isRunning(bundleID: bundleID) { return bundleID }
            return nil
        })
        return bundleIDs.map(appName(for:)).sorted()
    }

    /// Where an item goes if it's cleaned now: the Trash, unless permanent deletion is on and a
    /// rule marks the item as rebuilding itself.
    public func destination(of finding: Finding) -> Destination {
        PlanBuilder.destination(of: finding, permanentlyDeleteRebuildable: permanentlyDeleteRebuildable)
    }

    /// The plan cleaning the Tray runs. Without `permanentDeletionConfirmed` everything goes to
    /// the Trash, whatever the setting: deleting permanently takes the setting and, each time,
    /// the person's answer to `permanentDeletionNotice`.
    func trayPlan(permanentDeletionConfirmed: Bool, spaceBefore: VolumeSpace? = nil) -> CleanupPlan {
        PlanBuilder.plan(for: tray.findings,
                         permanentlyDeleteRebuildable: permanentlyDeleteRebuildable && permanentDeletionConfirmed,
                         spaceBefore: spaceBefore)
    }

    /// What to ask before cleaning the Tray deletes anything permanently, naming how many items
    /// and how much space. Nil when nothing would be, as always while the setting is off.
    public var permanentDeletionNotice: PermanentDeletionNotice? {
        PermanentDeletionNotice(plan: trayPlan(permanentDeletionConfirmed: true))
    }

    /// Cleans everything in the Tray, then shows the receipt. Everything goes to the Trash,
    /// except that items a rule marks as rebuilding themselves are deleted permanently when the
    /// setting is on and the person confirmed `permanentDeletionNotice`.
    /// - Parameter permanentDeletionConfirmed: The person confirmed `permanentDeletionNotice`.
    public func cleanTray(permanentDeletionConfirmed: Bool = false) {
        isConfirmingPermanentDeletion = false
        unstageReinstalledLeftovers()
        guard !tray.isEmpty, !isCleaning else { return }
        let sources = Set(tray.items.map(\.source))
        isReviewingTray = false
        isCleaning = true
        let plan = trayPlan(permanentDeletionConfirmed: permanentDeletionConfirmed,
                            spaceBefore: try? VolumeInfo.space(containing: NSHomeDirectory()))
        let executor = makeExecutor()
        let started = ContinuousClock.now
        Task {
            let receipt = await executor.execute(plan) { progress in
                Task { @MainActor in self.cleanupProgress = progress }
            }
            // Let the review sheet finish closing before the receipt opens.
            let elapsed = ContinuousClock.now - started
            if elapsed < .milliseconds(450) {
                try? await Task.sleep(for: .milliseconds(450) - elapsed)
            }
            isCleaning = false
            cleanupProgress = nil
            lastReceipt = receipt
            isShowingReceipt = true
            // Each area takes what's gone out of its lists, and looks again where it should.
            let cleaned = CleanedItems(receipt, stagedFrom: sources)
            for area in Sidebar.areas { area.cleaned(self, cleaned) }
            unstageCompleted(in: receipt)
            refreshVolume()
            refreshHistory()
            // The ring and Largest Items show the scanned folder; keep them true.
            let removed = receipt.items.filter { item in
                if case .movedToTrash = item.outcome { return true }
                return item.outcome == .deleted
            }
            if let root = report?.tree.rootPath, removed.contains(where: { $0.path == root || $0.path.hasPrefix(root + "/") }) {
                startScan()
            }
        }
    }

    public func clearTray() {
        updateTray { $0.removeAll() }
    }

    public func unstage(_ id: String) {
        updateTray { $0.unstage(id) }
    }

    // MARK: Dragging to the Tray

    /// What a row dragged from a list carries: the finding's ID, marked as Raker's own, so text
    /// dropped from elsewhere never stages anything.
    nonisolated static func dragPayload(for finding: Finding) -> String {
        dragPrefix + finding.id
    }

    private nonisolated static let dragPrefix = "raker-item:"

    /// Highlights the Tray while a row is dragged over it.
    public var isTrayDropTarget = false

    /// Stages the rows dropped on the Tray, from whichever list shows them, as checking them
    /// would: a synced item never, data an app manages after asking.
    /// - Returns: Whether the Tray takes any of them; otherwise the drop is refused.
    @discardableResult
    public func stageDropped(_ payloads: [String]) -> Bool {
        let ids = payloads.compactMap { $0.hasPrefix(Self.dragPrefix) ? String($0.dropFirst(Self.dragPrefix.count)) : nil }
        var taken = false
        // The first area that lists the item stages it.
        for id in ids where Sidebar.areas.contains(where: { $0.stageDropped(self, id) }) {
            taken = true
        }
        return taken
    }

    /// The executor for the Tray. It checks each item against the person's rules as the database
    /// has them right before acting on it, so one added since, here or with `raker exclude`, counts.
    private func makeExecutor() -> CleanupExecutor {
        var currentRules: (@Sendable () throws -> [UserRule])?
        if let store = database?.userRules {
            currentRules = { try store.all() }
        }
        // Items in system folders that aren't the person's go to `raker root` through macOS's
        // administrator prompt, when the app carries its command-line tool.
        // What the areas' lists noted about their items, such as a backup's Status.plist, is checked
        // right before each goes.
        return CleanupExecutor(exclusions: userRules.exclusions, lockedOriginals: userRules.lockedOriginals,
                               managedData: managedData, currentRules: currentRules,
                               apps: apps, journal: journal, cloudFiles: cloudFiles,
                               administrator: AdministratorPrompt.forThisApp(), witnesses: Sidebar.witnesses)
    }

    // MARK: Exclusions and locked originals

    /// Adds a rule and takes matching items out of every list right away.
    public func addUserRule(_ kind: UserRule.Kind, for path: String) {
        try? database?.userRules.add(UserRule(path: path, kind: kind))
        refreshUserRules()
        applyUserRules()
    }

    public func removeUserRule(_ rule: UserRule) {
        try? database?.userRules.remove(id: rule.id)
        refreshUserRules()
    }

    func refreshUserRules() {
        let rules = (try? database?.userRules.all()) ?? []
        userRules = rules.filter { $0.kind != .preferFolder }
        preferredFolders = rules.filter { $0.kind == .preferFolder }.sorted { $0.createdAt < $1.createdAt }
    }

    /// The policy with the person's rules and the list of data apps manage. Lists ask it about
    /// every row they draw, so it's made again only when the rules change.
    var userRulePolicy: SafetyPolicy {
        if let cached = userRulePolicyCache, cached.rules == userRules { return cached.policy }
        let policy = SafetyPolicy(homeDirectory: NSHomeDirectory(), exclusions: userRules.exclusions,
                                  lockedOriginals: userRules.lockedOriginals, managedData: managedData)
        userRulePolicyCache = (userRules, policy)
        return policy
    }
    @ObservationIgnored private var userRulePolicyCache: (rules: [UserRule], policy: SafetyPolicy)?

    func isLocked(_ path: String) -> Bool {
        userRulePolicy.evaluate(path) == .denied(.lockedOriginal)
    }

    /// Excluded and locked items leave the Tray, then each area's lists.
    private func applyUserRules() {
        let policy = userRulePolicy
        updateTray { $0.unstage { Self.isBlocked($0.finding.path, by: policy) } }
        for area in Sidebar.areas { area.userRulesChanged(self) }
    }

    /// Whether the person's rules keep an item out of every list: they excluded it, or locked it
    /// as an original, or it's a folder holding something they did, which removing it would take.
    static func isBlocked(_ path: String, by policy: SafetyPolicy) -> Bool {
        switch policy.evaluate(path) {
        case .denied(.userExcluded), .denied(.lockedOriginal), .denied(.holdsExcludedItem), .denied(.holdsLockedOriginal):
            true
        default:
            false
        }
    }

    /// Whether an item may go in the Tray, whichever list it's from: the safety policy lets the
    /// person choose it, with their exclusions and locked originals, so never a folder holding
    /// something they keep; and it isn't synced. Data an app manages may, after asking.
    public func mayStage(_ finding: Finding) -> Bool {
        !finding.isSynced && userRulePolicy.evaluate(finding.path).permitsUserSelection
    }

    /// Why an item can't go in the Tray, as the inspector says it: synced, a folder holding
    /// something the person keeps, or protected. Nil when it can.
    public func stagingRefusal(for finding: Finding) -> String? {
        guard !mayStage(finding) else { return nil }
        if finding.isSynced { return "Synced: remove it in its cloud app" }
        if let held = userRulePolicy.keptItem(inside: finding.path) {
            let name = SkipReason.name(of: held.path)
            return held.isLockedOriginal ? "It holds “\(name)”, a locked original" : "It holds “\(name)”, which you excluded"
        }
        return "Raker won't remove this"
    }

    // MARK: Apps state (Areas/AppsArea.swift)

    public internal(set) var appsPhase: Phase = .idle
    /// Every app Raker found, the ones that are part of macOS included.
    public internal(set) var installedApps: [AppBundleInfo] = []
    /// Where the last look for apps looked, and what Spotlight added.
    public internal(set) var appsReport: AppInventory.Report?
    /// Which apps the list shows: every app that can be removed, unless another filter is picked.
    public var appFilter: AppFilter = .default {
        didSet {
            if let selectedApp, !appFilter.includes(selectedApp) { selectedAppPath = nil }
        }
    }
    /// Sizes of app bundles, filled in as they're measured.
    public internal(set) var appSizes: [String: UInt64] = [:]
    public internal(set) var appLastOpened: [String: Date] = [:]
    public var appSort: AppSort = .size
    public var appSearch = ""
    public var selectedAppPath: String? {
        didSet {
            if selectedAppPath != oldValue { loadAppFiles() }
        }
    }
    public internal(set) var appFilesPhase: Phase = .idle
    /// The selected app's bundle and files.
    public internal(set) var appFiles: [AppFile] = []
    public internal(set) var appFileMeasurements: [String: PathMeasurement] = [:]
    var appFilesTask: Task<Void, Never>?

    // Apps: Leftovers.
    public internal(set) var leftoversPhase: Phase = .idle
    /// What removed apps left behind, the largest first once measured.
    public internal(set) var leftovers: [Leftovers] = []
    public internal(set) var leftoverMeasurements: [String: PathMeasurement] = [:]

    // MARK: Inspector

    public var isShowingInspector = true
    /// The row in focus in each list, so each section keeps its place.
    public var inspectedIDs: [Section: String] = [:] {
        didSet { loadThumbnail() }
    }
    /// A Quick Look thumbnail of the inspected file, once it's ready.
    public private(set) var inspectorThumbnail: InspectorThumbnail?

    public struct InspectorThumbnail {
        public let path: String
        public let image: NSImage
    }

    /// Whether the current section has rows to inspect. A section refreshing its results
    /// keeps the inspector, so the window doesn't close and reopen the column.
    public var hasInspector: Bool {
        (selection ?? .overview).screen.hasInspector(self)
    }

    /// Results are on hand once a section finishes, and stay while it looks again.
    func hasResults(_ phase: Phase) -> Bool {
        phase == .finished || phase == .scanning
    }

    /// What Raker knows about the location in focus in Largest Items.
    public internal(set) var locationExplanation: LocationExplanation?
    /// The location in focus as a finding, so it can be staged like anything else.
    var explorerFinding: Finding?

    /// The finding in focus in the current section.
    public var inspectedFinding: Finding? {
        selection?.screen.inspectedFinding(self)
    }

    /// What happens if the item is removed: its rule says, or where it goes does.
    public func ifRemoved(_ finding: Finding) -> String {
        for evidence in finding.evidence {
            if case .rule(let id) = evidence, case .success(let pack) = rulePack,
               let rule = pack.rules.first(where: { $0.id == id }) {
                return rule.ifRemoved
            }
        }
        return "It goes to the Trash, and you can put it back from Receipts until the Trash is emptied."
    }

    /// Stages the item if it isn't staged, and unstages it if it is.
    public func toggleStaged(_ finding: Finding) {
        guard !finding.isSynced else { return }
        (selection ?? .overview).screen.toggleStaged(self, finding)
    }

    private func inspect() {
        selection == .largest ? inspectLocation() : loadThumbnail()
    }

    /// Asks Quick Look for a thumbnail of the inspected file. Files in the cloud are left
    /// alone, so nothing is downloaded just to draw a picture.
    func loadThumbnail() {
        guard let finding = inspectedFinding, case .file(let ref) = finding.subject, !finding.isSynced else {
            inspectorThumbnail = nil
            return
        }
        guard inspectorThumbnail?.path != ref.path else { return }
        inspectorThumbnail = nil
        let path = ref.path
        let request = QLThumbnailGenerator.Request(
            fileAt: URL(fileURLWithPath: path), size: CGSize(width: 160, height: 160), scale: 2,
            representationTypes: .thumbnail
        )
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
            guard let image = representation?.nsImage else { return }
            Task { @MainActor in
                guard self.inspectedFinding?.path == path else { return }
                self.inspectorThumbnail = InspectorThumbnail(path: path, image: image)
            }
        }
    }

    // MARK: Tray

    /// Makes the listed items staged from `source` exactly those in `ids`. Staged items that
    /// aren't listed, such as ones a filter hides, stay.
    func stage(_ ids: Set<String>, from source: TrayItem.Source, among listed: [Finding]) {
        let listedIDs = Set(listed.map(\.id))
        var newItems: [TrayItem] = []
        updateTray { tray in
            tray.unstage { $0.source == source && listedIDs.contains($0.id) && !ids.contains($0.id) }
            for finding in listed where ids.contains(finding.id) && !tray.contains(finding.id) {
                newItems.append(TrayItem(finding: finding, source: source))
            }
        }
        stageAsking(newItems)
    }

    // MARK: App data

    /// Data an app manages that the person asked to stage, waiting for them to confirm.
    public struct AppDataConfirmation {
        let items: [TrayItem]
        /// The app that manages the items, as people know it; nil when several apps do.
        public let appName: String?
        /// What the question asks.
        public let title: String
        /// That removing the items here breaks the app's library, and what to do instead.
        public let message: String
        /// The first item, which "Open" opens the app with.
        let path: String
    }

    /// The question asked before app data goes in the Tray.
    public private(set) var appDataConfirmation: AppDataConfirmation?

    public var isConfirmingAppData: Bool {
        get { appDataConfirmation != nil }
        set { if !newValue { appDataConfirmation = nil } }
    }

    /// Stages the items, except data an app manages: for that, it asks first. Whatever list they
    /// come from, items the safety policy refuses never go in (`mayStage(_:)`), such as a folder
    /// holding something the person excluded or locked.
    func stageAsking(_ proposed: [TrayItem]) {
        let items = proposed.filter { mayStage($0.finding) }
        let appData = items.filter { $0.finding.managingApp != nil && !$0.finding.isAppDataRemovalConfirmed }
        let others = items.filter { item in !appData.contains { $0.id == item.id } }
        if !others.isEmpty {
            updateTray { tray in
                for item in others { tray.stage(item) }
            }
        }
        guard let first = appData.first, let owner = first.finding.managingApp else { return }
        let names = Set(appData.compactMap { $0.finding.managingApp.map { managingAppName($0.name, bundleIDs: $0.bundleIDs) } })
        let app = names.count == 1 ? managingAppName(owner.name, bundleIDs: owner.bundleIDs) : nil
        let one = appData.count == 1
        let what = one ? "“\(first.finding.displayName)”" : "these \(appData.count.formatted()) items"
        let it = one ? "it" : "them"
        // A removed app's data: there's no app left to remove it in, so say what's lost instead.
        if appData.allSatisfy({ $0.source == .leftovers }) {
            appDataConfirmation = AppDataConfirmation(
                items: appData,
                appName: app,
                title: app.map { "Remove \($0)'s data?" } ?? "Remove these apps' data?",
                message: app.map {
                    "\($0) isn't installed any more. Removing \(it) loses its library and settings, so if you install \($0) again it starts without them."
                } ?? "These apps aren't installed any more. Removing \(it) loses their libraries and settings, so an app you install again starts without them.",
                path: first.finding.path
            )
            return
        }
        appDataConfirmation = AppDataConfirmation(
            items: appData,
            appName: app,
            title: app.map { "\($0) manages \(what)" } ?? "Apps manage \(what)",
            message: app.map {
                "Removing \(it) here breaks \($0)'s library: \($0) keeps its own record of what's in it. It's better to remove \(it) inside \($0)."
            } ?? "Removing \(it) here breaks those apps' libraries: each keeps its own record of what's in it. It's better to remove \(it) inside each app.",
            path: first.finding.path
        )
    }

    /// Stages the app data the person was asked about, marked as confirmed. It's skipped while
    /// the app that manages it runs.
    public func confirmAppDataStaging() {
        guard let confirmation = appDataConfirmation else { return }
        appDataConfirmation = nil
        updateTray { tray in
            for item in confirmation.items where mayStage(item.finding) {
                tray.stage(TrayItem(finding: Self.confirmingAppData(item.finding), source: item.source, stagedAt: item.stagedAt))
            }
        }
    }

    /// The finding with the person's confirmation, and its app's bundle IDs to quit first.
    static func confirmingAppData(_ finding: Finding) -> Finding {
        var confirmed = finding
        if !confirmed.isAppDataRemovalConfirmed { confirmed.constraints.append(.appDataRemovalConfirmed) }
        for bundleID in finding.managingApp?.bundleIDs ?? [] where !confirmed.constraints.contains(.requiresQuit(bundleID: bundleID)) {
            confirmed.constraints.append(.requiresQuit(bundleID: bundleID))
        }
        return confirmed
    }

    /// The name people know the managing app by: an installed app's name for one of its bundle
    /// IDs, otherwise the name the list or the sandbox gives.
    public func managingAppName(_ name: String, bundleIDs: [String]) -> String {
        let key = ([name] + bundleIDs).joined(separator: "\n")
        if let known = appNameCache[key] { return known }
        let found = bundleIDs.lazy.compactMap { self.apps.installedApp(bundleID: $0)?.name }.first ?? name
        appNameCache[key] = found
        return found
    }
    /// Names of the apps that manage data, as people know them, looked up once each.
    @ObservationIgnored private var appNameCache: [String: String] = [:]

    /// The app that manages the item at `path`, as people know it, or nil when no app does.
    public func managingAppName(atPath path: String) -> String? {
        userRulePolicy.managedLocation(of: path).map { managingAppName($0.app, bundleIDs: $0.bundleIDs) }
    }

    /// The app data list the rule pack ships, for Settings.
    public var appDataList: [ManagedLocation] { managedData }

    /// Whether the app that manages the item at `path` is installed, so it can be opened.
    public func canOpenManagingApp(for path: String) -> Bool {
        managingAppURL(for: path) != nil
    }

    /// Opens the app that manages the item, with the item when it's one of the app's library
    /// packages, such as a Photos library: the app is where to remove what's in it.
    public func openManagingApp(for path: String) {
        guard let appURL = managingAppURL(for: path) else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        if userRulePolicy.isLibraryPackage(named: Paths.lastComponent(path)) {
            NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: appURL, configuration: configuration)
        } else {
            NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
        }
    }

    /// Opens the app the pending question is about, instead of staging.
    public func openAppInsteadOfStaging() {
        guard let confirmation = appDataConfirmation else { return }
        appDataConfirmation = nil
        openManagingApp(for: confirmation.path)
    }

    private func managingAppURL(for path: String) -> URL? {
        userRulePolicy.managedLocation(of: path)?.bundleIDs.lazy
            .compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
    }

    /// After a fresh scan of a section: refreshes staged items that are still there, and, when
    /// `keepingOnly` is given, unstages the ones that aren't.
    func restage(from source: TrayItem.Source, keepingOnly present: [Finding]?, updating listed: [Finding]? = nil) {
        let current = Dictionary((present ?? listed ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        updateTray { tray in
            if present != nil {
                tray.unstage { $0.source == source && current[$0.id] == nil }
            }
            for item in tray.items(from: source) {
                if let finding = current[item.id] {
                    // App data the person confirmed stays confirmed when a scan finds it again.
                    let refreshed = item.finding.isAppDataRemovalConfirmed ? Self.confirmingAppData(finding) : finding
                    tray.stage(TrayItem(finding: refreshed, source: source))
                }
            }
        }
    }

    /// Takes out what a cleanup moved to the Trash or deleted. Skipped and failed items stay.
    private func unstageCompleted(in receipt: CleanupReceipt) {
        let done = Set(receipt.items.compactMap { item -> String? in
            switch item.outcome {
            case .movedToTrash, .deleted: item.findingID
            case .skipped, .failed, .interrupted: nil
            }
        })
        updateTray { $0.unstage { done.contains($0.id) } }
    }

    /// Drops staged items that changed or disappeared while Raker was closed, or that the
    /// person excluded since. Items blocked only by a running app stay.
    private func revalidateTray() {
        guard !tray.isEmpty else { return }
        let findings = tray.findings
        let executor = makeExecutor()
        Task {
            let stale = await Task.detached(priority: .utility) { () -> Set<String> in
                let plan = PlanBuilder.plan(for: findings, spaceBefore: nil)
                var stale = Set<String>()
                for (item, reason) in zip(plan.items, executor.preview(plan)) {
                    guard let reason else { continue }
                    if case .appRunning = reason { continue }
                    stale.insert(item.finding.id)
                }
                return stale
            }.value
            updateTray { $0.unstage { stale.contains($0.id) } }
        }
    }

    func updateTray(_ update: (inout Tray) -> Void) {
        var updated = tray
        update(&updated)
        guard updated != tray else { return }
        tray = updated
        try? database?.tray.save(updated.items)
    }

    // MARK: Access

    /// Checks again what can be checked without macOS asking anything.
    public func refreshAccess() {
        let areas = access.areasToCheck
        let probe = AccessProbe()
        Task {
            let states = await Task.detached(priority: .utility) { probe.check(areas) }.value
            learnAccess { map in
                for (area, state) in states { map[area] = state }
            }
        }
    }

    /// Reads a Files & Folders area, which makes macOS ask if it hasn't already.
    public func requestAccess(to area: ProtectedArea) {
        let probe = AccessProbe()
        Task {
            let state = await Task.detached(priority: .userInitiated) { probe.check(area) }.value
            learnAccess { $0[area] = state }
        }
    }

    func learnAccess(_ update: (inout AccessMap) -> Void) {
        var updated = access
        update(&updated)
        guard updated != access else { return }
        access = updated
        UserDefaults.standard.set(updated.remembered, forKey: Self.accessKey)
    }

    func learnAccess(from error: ScanError) {
        if case .rootUnreadable(let path, let code) = error, code == .EPERM || code == .EACCES {
            learnAccess { $0.learn(unreadableRoot: path, homeDirectory: NSHomeDirectory()) }
        }
    }

    // MARK: First run

    /// Starts the scan chosen on the second screen, asking for the folder first if needed.
    public func startFirstScan() {
        switch firstRunChoice {
        case .downloads: finishFirstRun(scanning: .downloads)
        case .home: finishFirstRun(scanning: .home)
        case .folder: isChoosingFirstRunFolder = true
        }
    }

    public func showFirstRun() {
        firstRunStep = .welcome
        isShowingFirstRun = true
    }

    public func finishFirstRun(scanning scope: ScanScopeChoice) {
        UserDefaults.standard.set(true, forKey: Self.firstRunKey)
        self.scope = scope
        selection = .overview
        isShowingFirstRun = false
        startScan()
    }

    public func refreshVolume() {
        // Ask about the home folder, not Downloads: touching a protected folder would show a
        // privacy prompt before the user has asked for anything. A chosen folder was granted
        // by the user's own selection.
        let path: String
        switch scope {
        case .folder(let url): path = url.path
        case .downloads, .home: path = NSHomeDirectory()
        case .startupDisk: path = startupDisk?.root ?? "/"
        }
        volume = try? VolumeInfo.space(containing: path)
        volumeName = VolumeInfo.name(containing: path) ?? "Macintosh HD"
        volumeID = VolumeInfo.identifier(containing: path)
    }

    static func describe(_ error: ScanError) -> String {
        switch error {
        case .rootNotFound(let path): "Raker couldn't find \(path)."
        case .rootNotDirectory(let path): "\(path) isn't a folder."
        case .rootUnreadable(let path, _): "Raker doesn't have permission to read \(path)."
        }
    }
}
