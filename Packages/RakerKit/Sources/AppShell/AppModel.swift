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

    var path: String {
        switch self {
        case .downloads:
            FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path
                ?? Paths.join(NSHomeDirectory(), "Downloads")
        case .home:
            NSHomeDirectory()
        case .folder(let url):
            url.path
        }
    }

    var title: String {
        switch self {
        case .downloads: "Downloads"
        case .home: "Home"
        case .folder(let url): url.lastPathComponent
        }
    }
}

/// App-wide state: navigation, the current scope and the latest scan.
@MainActor
@Observable
public final class AppModel {
    public enum Section: String, CaseIterable, Identifiable, Hashable {
        case overview
        case largest
        case downloads
        case largeAndOld
        case duplicates
        case cleanup
        case applications
        case leftovers
        /// The system monitor: CPU, memory, network, disk and battery readings.
        case performance
        case growth
        case history

        public var id: Self { self }

        var title: String {
            switch self {
            case .overview: "Overview"
            case .largest: "Largest Items"
            case .downloads: "Downloads & Installers"
            case .largeAndOld: "Large & Old"
            case .duplicates: "Duplicates"
            case .cleanup: "Caches & Temporary Files"
            case .applications: "Applications"
            case .leftovers: "Leftovers"
            case .performance: "Monitor"
            case .growth: "What Grew"
            case .history: "Receipts"
            }
        }

        var symbol: String {
            switch self {
            case .overview: "gauge.with.dots.needle.33percent"
            case .largest: "chart.bar.doc.horizontal"
            case .downloads: "arrow.down.circle"
            case .largeAndOld: "clock.badge.exclamationmark"
            case .duplicates: "square.on.square"
            case .cleanup: "sparkles"
            case .applications: "square.grid.2x2"
            case .leftovers: "app.dashed"
            case .performance: "waveform.path.ecg"
            case .growth: "chart.line.uptrend.xyaxis"
            case .history: "clock.arrow.circlepath"
            }
        }
    }

    public enum Phase: Equatable {
        case idle
        case scanning
        case finished
        case failed(String)
    }

    public var selection: Section? = .overview {
        didSet { inspect() }
    }
    let performance = PerformanceModel()
    public var scope: ScanScopeChoice = .downloads

    // View state lives in the model rather than in views, so screens stay declarative
    // and their state is testable.
    public enum LargestMode: Hashable {
        case list
        case lens
    }

    public enum LensColoring: Hashable {
        case folder
        case age
    }

    /// Largest Items as a ranked list or as Space Lens; both show the same folder and selection.
    public var largestMode: LargestMode = .list
    public var lensColoring: LensColoring = .folder
    public var lensHovered: SunburstSegment<SizeTree.Index>.Key?
    @ObservationIgnored private var lensCache: (folder: SizeTree.Index, segments: [SunburstSegment<SizeTree.Index>])?

    /// Space Lens for the folder shown, five rings deep, computed once per folder and scan.
    public var lensSegments: [SunburstSegment<SizeTree.Index>] {
        guard let tree = report?.tree else { return [] }
        let folder = browsedIndex ?? tree.root
        if let cache = lensCache, cache.folder == folder {
            return cache.segments
        }
        let segments = SunburstLayout.segments(
            root: folder,
            value: { Double(tree.allocatedSize(of: $0)) },
            children: { tree.largestChildren(of: $0) }
        )
        lensCache = (folder, segments)
        return segments
    }

    /// The hovered segment and the folders around it, back to the center.
    public var lensHighlight: Set<SunburstSegment<SizeTree.Index>.Key> {
        guard let hovered = lensHovered, let tree = report?.tree else { return [] }
        var keys: Set<SunburstSegment<SizeTree.Index>.Key> = [hovered]
        var current: SizeTree.Index?
        switch hovered {
        case .item(let index): current = tree.parent(of: index)
        case .smaller(let parent): current = parent
        }
        let folder = browsedIndex ?? tree.root
        while let index = current, index != folder {
            keys.insert(.item(index))
            current = tree.parent(of: index)
        }
        return keys
    }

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
    public private(set) var largestMatches: [SizeTree.Index]?
    public private(set) var isFilteringLargest = false
    /// When the items listed were last opened and where they came from, by path, read once each.
    public private(set) var largestDetails: [String: ItemDetails] = [:]
    /// The order Largest Items lists its rows in: the largest first, unless a column is chosen.
    /// The rows are always the folder's largest items; this only orders them.
    var largestSortOrder = [KeyPathComparator(\LargestItemRow.bytes, order: .reverse)]
    @ObservationIgnored private var largestSearchTask: Task<Void, Never>?
    @ObservationIgnored private var largestSearchCancellation: CancellationFlag?
    /// Ignores a search whose scan or folder has since been replaced.
    @ObservationIgnored private var largestSearchGeneration = 0

    /// The most rows Largest Items lists: the largest ones.
    public nonisolated static let largestRowLimit = 500

    /// What Spotlight and the download records say about an item in Largest Items.
    public struct ItemDetails: Sendable, Equatable {
        public let lastOpened: Date?
        public let source: String?
    }

    /// The rows of Largest Items, largest first: the filters' matches while they narrow the list
    /// (none until the first search finishes), otherwise the folder's own items, hidden ones only
    /// on request.
    public var largestRows: [SizeTree.Index] {
        guard let tree = report?.tree else { return [] }
        if largestFilter.isSearching { return largestMatches ?? [] }
        let folder = browsedIndex ?? tree.root
        return Array(tree.largestChildren(of: folder).lazy.filter { self.largestFilter.shows($0, in: tree) }
            .prefix(Self.largestRowLimit))
    }

    /// The hidden items the list leaves out of the folder shown, and the space they take; nil
    /// when there are none or hidden items are shown. Library and dot folders can be large, so
    /// the list says how much it isn't showing.
    public var largestHiddenItems: (count: Int, bytes: UInt64)? {
        guard !largestFilter.showsHidden, let tree = report?.tree else { return nil }
        var count = 0
        var bytes: UInt64 = 0
        for child in tree.children(of: browsedIndex ?? tree.root) where tree.flags(of: child).contains(.hidden) {
            count += 1
            bytes &+= tree.allocatedSize(of: child)
        }
        return count == 0 ? nil : (count, bytes)
    }

    /// Takes name, kind, size and age off the list, keeping whether hidden items and package
    /// contents show.
    public func clearLargestFilters() {
        largestFilter = largestFilter.cleared
    }

    /// Looks for the filters' matches off the main thread, a moment after the last change, so
    /// typing a name doesn't search at every key.
    /// - Parameter keepingMatches: Keep showing the last matches until the new ones are in, as
    ///   when a filter changes; otherwise the list waits empty, as for another folder or scan.
    private func refreshLargestSearch(keepingMatches: Bool) {
        largestSearchTask?.cancel()
        largestSearchCancellation?.cancel()
        largestSearchGeneration += 1
        guard let tree = report?.tree, largestFilter.isSearching else {
            largestMatches = nil
            isFilteringLargest = false
            let filter = largestFilter
            keepLargestSelection { tree, index in
                tree.parent(of: index) == (self.browsedIndex ?? tree.root) && filter.shows(index, in: tree)
            }
            return
        }
        if !keepingMatches { largestMatches = nil }
        let filter = largestFilter
        let folder = browsedIndex ?? tree.root
        let metadata = metadata
        let cancellation = CancellationFlag()
        let generation = largestSearchGeneration
        largestSearchCancellation = cancellation
        isFilteringLargest = true
        largestSearchTask = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let found = await Task.detached(priority: .userInitiated) {
                filter.matches(in: tree, under: folder, limit: Self.largestRowLimit,
                               kindOf: { StorageKindClassifier.kind(of: $0, in: tree) },
                               lastOpened: { metadata.lastOpened(tree.path(of: $0)) },
                               isCancelled: { cancellation.isCancelled })
            }.value
            guard !Task.isCancelled, !cancellation.isCancelled, generation == largestSearchGeneration else { return }
            largestMatches = found
            isFilteringLargest = false
            let listed = Set(found)
            keepLargestSelection { _, index in listed.contains(index) }
        }
    }

    /// Deselects rows the list no longer shows, so the inspector never describes an item that
    /// isn't on screen.
    private func keepLargestSelection(_ isListed: (SizeTree, SizeTree.Index) -> Bool) {
        guard let tree = report?.tree, !largestSelection.isEmpty else { return }
        let kept = largestSelection.filter { isListed(tree, $0) }
        if kept != largestSelection { largestSelection = kept }
    }

    /// Reads when each listed item was last opened and where it came from, for the ones not read
    /// yet. Folders that are just folders have neither; packages, such as apps, do.
    public func loadLargestDetails(for indices: [SizeTree.Index]) async {
        guard let tree = report?.tree else { return }
        let paths = indices.compactMap { index -> String? in
            guard tree.kind(of: index) != .directory || Packages.isPackage(named: tree.name(of: index))
            else { return nil }
            let path = tree.path(of: index)
            return largestDetails[path] == nil ? path : nil
        }
        guard !paths.isEmpty else { return }
        let metadata = metadata
        let read = await Task.detached(priority: .utility) {
            var details: [String: ItemDetails] = [:]
            for path in paths {
                details[path] = ItemDetails(lastOpened: metadata.lastOpened(path), source: metadata.downloadSource(path)?.site)
            }
            return details
        }.value
        // Another scan since: its rows ask for their own details.
        guard report?.tree.rootPath == tree.rootPath, report?.tree.count == tree.count else { return }
        largestDetails.merge(read) { _, new in new }
    }
    public var largestSelection: Set<SizeTree.Index> = [] {
        didSet { inspectLocation() }
    }
    public var previewURL: URL?
    public var isChoosingFolder = false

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
    public private(set) var cleanupPhase: Phase = .idle
    public private(set) var cleanupReport: RuleScanReport?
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
    public private(set) var lastReceipt: CleanupReceipt?
    public private(set) var receipts: [CleanupReceipt] = []
    /// Items History lists as in the Trash that are confirmed gone from it.
    public private(set) var missingTrashItems: Set<UUID> = []
    public var restoreMessage: String?
    public private(set) var isRestoring = false
    private var historyGeneration = 0

    /// The two lists of personal files: everything in Downloads, and large or old files.
    public enum PersonalList: Hashable, Sendable {
        case downloads
        case largeAndOld
    }

    public private(set) var downloadsPhase: Phase = .idle
    public private(set) var downloadsFindings: [Finding] = []
    public private(set) var downloadsSkipped: [SkippedLocation] = []
    /// Chat apps' download folders listed with Downloads in the last scan.
    public private(set) var chatDownloadFolders: [ChatDownloadFolder] = []
    public private(set) var largePhase: Phase = .idle
    public private(set) var largeFindings: [Finding] = []
    public var largeCriteria = PersonalFileFinder.LargeFileCriteria() {
        didSet { refreshLargeFiles() }
    }
    /// The order each group of Downloads and Large & Old is listed in: the largest first, unless
    /// a column is chosen.
    var personalSortOrder: [PersonalList: [KeyPathComparator<Finding>]] = [:]
    /// Groups of Downloads and Large & Old the person closed, by list and kind.
    public var collapsedFindingGroups: Set<String> = []

    public private(set) var duplicatesPhase: Phase = .idle
    public private(set) var duplicateSets: [DuplicateSet] = []
    public private(set) var duplicateProgress: DuplicateFinder.Progress?
    public var duplicateStrategy: SurvivorStrategy = .original {
        didSet {
            keeperOverrides = [:]
            stageDuplicates(duplicatesSelection)
        }
    }
    /// Copies the user chose to keep instead of the strategy's choice, by set ID.
    public private(set) var keeperOverrides: [String: String] = [:]
    private var duplicatesTask: Task<Void, Never>?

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
    /// Free space at the end of the last scan of each volume, by the volume's UUID.
    static let scanSpaceKey = "overview.spaceAtLastScan"
    @ObservationIgnored private var activationObserver: (any NSObjectProtocol)?
    /// Where Settings › Cleanup is kept: UserDefaults in the app, memory in tests.
    @ObservationIgnored private let preferences: any PreferenceStore

    private let engine = ScanEngine()
    private let apps = LaunchServicesAppDirectory()
    private let database: AppDatabase?
    /// Saved scans and What grew. Kept apart from the live scan, so nothing in them can be staged.
    public let savedScans: SavedScansModel
    /// Free space in the menu bar, and notifications when it runs low.
    public let storageMonitor: StorageMonitorModel
    /// The main window last shown, so the menu bar can bring it forward instead of opening another.
    @ObservationIgnored public weak var mainWindow: NSWindow?
    /// Opens a main window. The main window and the menu bar set it from their environment.
    @ObservationIgnored public var openMainWindow: (@MainActor () -> Void)?
    private var journal: JournalStore? { database?.journal }
    private let metadata = SystemFileMetadata()
    private let cloudFiles: any CloudFileChecking
    private let rulePack = Result { () throws(RulePackError) -> RulePack in try RulePackLoader.baseline() }
    /// The rule pack's list of data apps manage, expanded for this Mac. Every list, comparison
    /// and cleanup gets it, so app data is never suggested and staging it always asks.
    private let managedData: [ManagedLocation] = (try? RulePackLoader.baseline())?.managedData(in: .current()) ?? []
    private var scanTask: Task<Void, Never>?
    private var cleanupScanTask: Task<Void, Never>?
    private var downloadsTask: Task<Void, Never>?
    private var downloadsCancellation: CancellationFlag?
    private var largeTask: Task<Void, Never>?
    private var largeCancellation: CancellationFlag?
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
    ///   - preferences: Where Settings › Cleanup is kept: the standard UserDefaults. Tests keep
    ///     it in memory.
    public init(
        database: AppDatabase? = try? AppDatabase.open(), snapshotDirectory: URL? = nil,
        cloudFiles: any CloudFileChecking = CloudFileProbe(), storageMonitor: StorageMonitorModel? = nil,
        preferences: any PreferenceStore = UserDefaults.standard
    ) {
        self.database = database
        savedScans = SavedScansModel(database: database, directory: snapshotDirectory)
        self.storageMonitor = storageMonitor ?? StorageMonitorModel(store: database?.storageSamples)
        self.cloudFiles = cloudFiles
        self.preferences = preferences
        // Only a stored yes turns permanent deletion on; anything else leaves it off.
        permanentlyDeleteRebuildable = preferences.object(forKey: Self.permanentDeletionKey) as? Bool == true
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
    /// of saved scans. The storage monitor starts reading if it's on.
    public static func live() -> AppModel {
        let model = AppModel(database: try? AppDatabase.open(), snapshotDirectory: AppPaths.snapshots)
        model.storageMonitor.start()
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

    /// Lets go of the last scan's tree and What Grew's comparison while no window shows them.
    /// A scan or cleanup under way keeps its scan. The Tray stays as it is, and so do saved
    /// scans: their store stays open, so this never sweeps its folder again.
    public func releaseIdleScanDetails() {
        savedScans.releaseComparison()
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
        let scope = ScanScope(path: choice.path)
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
                refreshLargeFiles()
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

    /// Opens Largest Items on everything of one kind in the scanned folder, hidden items
    /// included, as the Overview's ring counts them.
    public func showLargest(of kind: StorageKind) {
        guard let tree = report?.tree else { return }
        largestFilter = TreeFilter(kind: kind, showsHidden: true)
        largestMode = .list
        largestSelection = []
        browsedIndex = tree.root
        ringHovered = nil
        isPointerOnRing = false
        selection = .largest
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

    /// Finds caches, temporary files and logs with the baseline rule pack.
    /// - Parameter preselect: Stage the items that rebuild automatically. Off when scanning
    ///   again right after a cleanup, so the Tray doesn't refill on its own.
    public func scanCleanup(preselect: Bool = true) {
        cleanupScanTask?.cancel()
        let pack: RulePack
        switch rulePack {
        case .success(let loaded): pack = loaded
        case .failure(let error):
            cleanupPhase = .failed(error.description)
            return
        }
        cleanupPhase = .scanning
        let scanner = RuleScanner(pack: pack, apps: apps, exclusions: userRules.exclusions, lockedOriginals: userRules.lockedOriginals)
        cleanupScanTask = Task {
            guard !Task.isCancelled else { return }
            let report = await scanner.scan()
            guard !Task.isCancelled, report.completed else { return }
            learnAccess { $0.learn(refused: report.unreadable) }
            cleanupReport = report
            updateTray { tray in
                tray.unstage { $0.source == .cleanup }
                for finding in report.findings where preselect && finding.preselected {
                    tray.stage(TrayItem(finding: finding, source: .cleanup))
                }
            }
            cleanupPhase = .finished
        }
    }

    public func cancelCleanupScan() {
        cleanupScanTask?.cancel()
        cleanupPhase = cleanupReport == nil ? .idle : .finished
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
            removeCleaned(in: receipt)
            unstageCompleted(in: receipt)
            refreshVolume()
            refreshHistory()
            if sources.contains(.cleanup) {
                scanCleanup(preselect: false)
            }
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

    /// Takes what a cleanup removed out of the lists that showed it.
    private func removeCleaned(in receipt: CleanupReceipt) {
        let removed = receipt.items.filter { item in
            switch item.outcome {
            case .movedToTrash, .deleted: true
            case .skipped, .failed, .interrupted: false
            }
        }
        let ids = Set(removed.map(\.findingID))
        let paths = Set(removed.map(\.path))
        downloadsFindings.removeAll { ids.contains($0.id) }
        largeFindings.removeAll { ids.contains($0.id) }
        appFiles.removeAll { paths.contains($0.path) }
        if let selected = selectedAppPath, paths.contains(selected) {
            selectedAppPath = nil
        }
        installedApps.removeAll { paths.contains($0.path) }
        duplicateSets = duplicateSets.compactMap { set in
            let files = set.files.filter { !paths.contains($0.path) }
            return files.count > 1 ? DuplicateSet(id: set.id, size: set.size, allocatedPerCopy: set.allocatedPerCopy, files: files) : nil
        }
    }

    /// Puts back everything a cleanup moved to the Trash.
    public func restore(_ receipt: CleanupReceipt) {
        guard !isRestoring else { return }
        isRestoring = true
        let restorer = Restorer(journal: journal)
        Task {
            let outcomes = await Task.detached(priority: .userInitiated) { restorer.restoreAll(in: receipt) }.value
            let restored = outcomes.values.filter { $0 == .restored }.count
            let missing = outcomes.values.filter { $0 == .notInTrash }.count
            let occupied = outcomes.values.filter { $0 == .originalLocationTaken }.count
            let failed = outcomes.values.filter { if case .failed = $0 { true } else { false } }.count
            let running = outcomes.values.filter { $0 == .cleanupRunning }.count
            var messages = ["\(restored) item\(restored == 1 ? "" : "s") put back."]
            if running > 0 { messages.append("\(running) left in the Trash because the cleanup is still running.") }
            if missing > 0 { messages.append("\(missing) no longer in the Trash.") }
            if occupied > 0 { messages.append("\(occupied) left in the Trash because the original location is occupied.") }
            if failed > 0 { messages.append("\(failed) couldn’t be restored. Check access in Settings.") }
            restoreMessage = messages.joined(separator: " ")
            isRestoring = false
            refreshHistory()
            if lastReceipt?.id == receipt.id {
                lastReceipt = receipts.first { $0.id == receipt.id }
            }
            refreshVolume()
        }
    }

    public func refreshHistory() {
        receipts = (try? journal?.receipts()) ?? []
        historyGeneration += 1
        let current = historyGeneration
        let saved = receipts
        Task {
            let missing = await Task.detached(priority: .utility) { Restorer.missingTrashItems(in: saved) }.value
            guard historyGeneration == current else { return }
            missingTrashItems = missing
        }
    }

    // MARK: Personal files

    /// Scans Downloads and lists what's there. Asking is what triggers macOS's prompt for
    /// access to Downloads, at the moment the user wants it.
    public func scanDownloads() {
        downloadsTask?.cancel()
        downloadsCancellation?.cancel()
        let cancellation = CancellationFlag()
        downloadsCancellation = cancellation
        downloadsPhase = .scanning
        let path = ScanScopeChoice.downloads.path
        let finder = makeFinder()
        // Chat apps' folders are in Documents: look only once Raker may read it, so scanning
        // Downloads never makes macOS ask about another folder.
        let lookInDocuments = access[.documents] == .granted
        downloadsTask = Task {
            guard !Task.isCancelled else { return }
            do throws(ScanError) {
                let report = try await engine.scan(ScanScope(path: path))
                guard !Task.isCancelled, report.completed else { return }
                let tree = report.tree
                learnAccess { $0.learn(fromScanOf: tree.rootPath, skipped: report.skipped, homeDirectory: NSHomeDirectory()) }
                var findings = await Task.detached(priority: .userInitiated) {
                    finder.downloads(in: tree, cancellation: cancellation)
                }.value
                var skipped = report.skipped
                var chatFolders: [ChatDownloadFolder] = []
                for folder in lookInDocuments ? PersonalFileFinder.chatDownloadFolders() : [] {
                    guard !Task.isCancelled,
                          let chat = try? await engine.scan(ScanScope(path: folder.path)), chat.completed
                    else { continue }
                    let chatTree = chat.tree
                    findings += await Task.detached(priority: .userInitiated) {
                        finder.chatDownloads(in: chatTree, from: folder, cancellation: cancellation)
                    }.value
                    skipped += chat.skipped
                    chatFolders.append(folder)
                }
                guard !Task.isCancelled else { return }
                findings.sort { $0.size.allocated > $1.size.allocated }
                downloadsFindings = findings
                downloadsSkipped = skipped
                chatDownloadFolders = chatFolders
                restage(from: .downloads, keepingOnly: findings)
                downloadsPhase = .finished
            } catch {
                guard !Task.isCancelled else { return }
                learnAccess(from: error)
                downloadsPhase = .failed(Self.describe(error))
            }
        }
    }

    /// Lists large or long-unopened files from the last scan of the current scope.
    public func refreshLargeFiles() {
        largeTask?.cancel()
        largeCancellation?.cancel()
        guard let tree = report?.tree else {
            largePhase = .idle
            largeFindings = []
            return
        }
        largePhase = .scanning
        let finder = makeFinder()
        let criteria = largeCriteria
        let cancellation = CancellationFlag()
        largeCancellation = cancellation
        largeTask = Task {
            let findings = await Task.detached(priority: .userInitiated) {
                finder.largeFiles(in: tree, criteria: criteria, cancellation: cancellation)
            }.value
            guard !Task.isCancelled else { return }
            largeFindings = findings
            // Items the new criteria leave out stay staged: the person chose them.
            restage(from: .largeAndOld, keepingOnly: nil, updating: findings)
            largePhase = .finished
        }
    }

    public func cancelPersonalScan(_ list: PersonalList) {
        switch list {
        case .downloads:
            downloadsTask?.cancel()
            downloadsCancellation?.cancel()
            downloadsPhase = downloadsFindings.isEmpty ? .idle : .finished
        case .largeAndOld:
            largeTask?.cancel()
            largeCancellation?.cancel()
            largePhase = largeFindings.isEmpty ? .idle : .finished
        }
    }

    public func findings(for list: PersonalList) -> [Finding] {
        list == .downloads ? downloadsFindings : largeFindings
    }

    /// Selects installers whose app is already installed, the safest things to remove from
    /// Downloads, adding to what's chosen. Never app data, whatever its name.
    public func selectInstallersOfInstalledApps() {
        downloadsSelection = BulkSelection.adding(downloadsFindings, where: { finding in
            finding.evidence.contains { if case .appInstalled = $0 { true } else { false } }
        }, to: downloadsSelection, keptCopies: keptCopyPaths)
    }

    // MARK: Bulk selection

    /// Downloads or Large & Old in groups by kind, the largest group first.
    public func findingGroups(for list: PersonalList) -> [FindingGroup] {
        BulkSelection.groups(findings(for: list), by: list == .downloads ? downloadsKind(of:) : largeFileKind(of:))
    }

    /// Chooses every item of a kind (`group`, or every kind when nil) not opened for `days`, or
    /// opened any time when nil, adding to what's chosen. Synced items, data apps manage and the
    /// copies of duplicates that stay are never chosen this way.
    public func selectFindings(in list: PersonalList, group: String? = nil, notOpenedForDays days: Int? = nil) {
        let listed = group.map { id in findingGroups(for: list).first { $0.id == id }?.findings ?? [] } ?? findings(for: list)
        let now = Date()
        setSelection(of: list, to: BulkSelection.adding(listed, where: { finding in
            days.map { BulkSelection.isUnused(finding, forDays: $0, now: now) } ?? true
        }, to: selection(of: list), keptCopies: keptCopyPaths))
    }

    /// Chooses or clears a whole group, leaving what can't be chosen in bulk as it is.
    public func setGroup(_ group: FindingGroup, selected: Bool, in list: PersonalList) {
        let current = selection(of: list)
        setSelection(of: list, to: selected
            ? BulkSelection.adding(group.findings, where: { _ in true }, to: current, keptCopies: keptCopyPaths)
            : BulkSelection.removing(group.findings, from: current, keptCopies: keptCopyPaths))
    }

    /// Chooses every item that isn't chosen and clears every one that is, except what can't be
    /// chosen in bulk, which keeps its state.
    public func invertSelection(in list: PersonalList) {
        setSelection(of: list, to: BulkSelection.inverting(selection(of: list), in: findings(for: list),
                                                           keptCopies: keptCopyPaths))
    }

    /// Whether a bulk choice may take the item: not synced, not data an app manages, and not the
    /// copy of a duplicate that stays.
    public func isBulkSelectable(_ finding: Finding) -> Bool {
        BulkSelection.isSelectable(finding, keptCopies: keptCopyPaths)
    }

    /// Paths of the copies that stay in the duplicate sets found. Staging one from another list
    /// would leave its set with nothing kept, so bulk choices anywhere leave them out.
    private var keptCopyPaths: Set<String> {
        Set(duplicateSets.map { keeper(of: $0).path })
    }

    private func selection(of list: PersonalList) -> Set<String> {
        list == .downloads ? downloadsSelection : largeSelection
    }

    private func setSelection(of list: PersonalList, to selection: Set<String>) {
        switch list {
        case .downloads: downloadsSelection = selection
        case .largeAndOld: largeSelection = selection
        }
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
        for id in ids {
            if let finding = downloadsFindings.first(where: { $0.id == id }), !finding.isSynced {
                downloadsSelection.insert(id)
                taken = true
            } else if let finding = largeFindings.first(where: { $0.id == id }), !finding.isSynced {
                largeSelection.insert(id)
                taken = true
            } else if let finding = cleanupReport?.findings.first(where: { $0.id == id }), !finding.isSynced {
                cleanupSelection.insert(id)
                taken = true
            }
        }
        return taken
    }

    // MARK: Duplicates

    /// Compares files in the last scan of the current scope. Reads file contents, on this Mac.
    public func findDuplicates() {
        guard let tree = report?.tree else { return }
        duplicatesTask?.cancel()
        duplicatesPhase = .scanning
        duplicateProgress = nil
        let finder = DuplicateFinder(options: .init(exclusions: userRules.exclusions, managedData: managedData), cloudFiles: cloudFiles)
        duplicatesTask = Task {
            let sets = await finder.find(in: tree) { progress in
                Task { @MainActor in self.duplicateProgress = progress }
            }
            guard !Task.isCancelled else { return }
            duplicateSets = sets
            keeperOverrides = [:]
            // Copies staged before stay staged, now naming this comparison's kept copy.
            stageDuplicates(duplicatesSelection)
            duplicatesPhase = .finished
        }
    }

    public func cancelDuplicates() {
        duplicatesTask?.cancel()
        duplicatesPhase = .idle
    }

    /// The copy that stays: a locked original if there is one, then a copy an app manages,
    /// otherwise the user's choice, otherwise the copy in the highest-ranked preferred folder,
    /// otherwise the strategy's suggestion.
    public func keeper(of set: DuplicateSet) -> DuplicateFile {
        if !set.files.contains(where: { isLocked($0.path) || $0.isProtected }),
           let path = keeperOverrides[set.id], let file = set.files.first(where: { $0.path == path }) {
            return file
        }
        return duplicateStrategy.keeper(in: set, locked: userRules.lockedOriginals,
                                        preferred: preferredFolders.map(\.path))
    }

    /// Keeps this copy instead, and makes sure it isn't selected for removal.
    public func keep(_ file: DuplicateFile, in set: DuplicateSet) {
        keeperOverrides[set.id] = file.path
        duplicatesSelection.remove(file.path)
    }

    /// Selects every copy except the one that stays in each set, and copies apps manage, which
    /// always stay.
    public func selectAllDuplicates() {
        duplicatesSelection = Set(duplicateSets.flatMap { set in
            let keeper = keeper(of: set).path
            return set.files.filter { $0.path != keeper && !$0.isProtected }.map(\.path)
        })
    }

    private func makeFinder() -> PersonalFileFinder {
        PersonalFileFinder(metadata: metadata, installedAppNames: ApplicationsFolder.installedAppNames(),
                           exclusions: userRules.exclusions, lockedOriginals: userRules.lockedOriginals,
                           managedData: managedData, cloudFiles: cloudFiles)
    }

    private func makeExecutor() -> CleanupExecutor {
        CleanupExecutor(exclusions: userRules.exclusions, lockedOriginals: userRules.lockedOriginals,
                        managedData: managedData, apps: apps, journal: journal, cloudFiles: cloudFiles)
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

    private func refreshUserRules() {
        let rules = (try? database?.userRules.all()) ?? []
        userRules = rules.filter { $0.kind != .preferFolder }
        preferredFolders = rules.filter { $0.kind == .preferFolder }.sorted { $0.createdAt < $1.createdAt }
    }

    // MARK: Preferred folders

    /// Adds a folder whose duplicates stay, ranked below the others, and moves each set's star.
    public func addPreferredFolder(_ path: String) {
        guard !preferredFolders.contains(where: { $0.path == path }) else { return }
        try? database?.userRules.add(UserRule(path: path, kind: .preferFolder))
        preferredFoldersChanged()
    }

    public func removePreferredFolder(_ rule: UserRule) {
        try? database?.userRules.remove(id: rule.id)
        preferredFoldersChanged()
    }

    /// Moves a preferred folder up (a negative offset) or down the ranking.
    public func movePreferredFolder(_ rule: UserRule, by offset: Int) {
        var ids = preferredFolders.map(\.id)
        guard let from = ids.firstIndex(of: rule.id) else { return }
        let to = min(max(from + offset, 0), ids.count - 1)
        guard to != from else { return }
        ids.insert(ids.remove(at: from), at: to)
        try? database?.userRules.rank(ids)
        preferredFoldersChanged()
    }

    /// Staged copies name their set's new kept copy, and a staged copy that's now kept leaves
    /// the Tray.
    private func preferredFoldersChanged() {
        refreshUserRules()
        stageDuplicates(duplicatesSelection)
    }

    /// The policy with the person's rules and the list of data apps manage. Lists ask it about
    /// every row they draw, so it's made again only when the rules change.
    private var userRulePolicy: SafetyPolicy {
        if let cached = userRulePolicyCache, cached.rules == userRules { return cached.policy }
        let policy = SafetyPolicy(homeDirectory: NSHomeDirectory(), exclusions: userRules.exclusions,
                                  lockedOriginals: userRules.lockedOriginals, managedData: managedData)
        userRulePolicyCache = (userRules, policy)
        return policy
    }
    @ObservationIgnored private var userRulePolicyCache: (rules: [UserRule], policy: SafetyPolicy)?

    private func isLocked(_ path: String) -> Bool {
        userRulePolicy.evaluate(path) == .denied(.lockedOriginal)
    }

    private func applyUserRules() {
        let policy = userRulePolicy
        func blocked(_ path: String) -> Bool {
            switch policy.evaluate(path) {
            case .denied(.userExcluded), .denied(.lockedOriginal): true
            default: false
            }
        }
        cleanupReport = cleanupReport?.filtered { !blocked($0.path) }
        downloadsFindings.removeAll { blocked($0.path) }
        largeFindings.removeAll { blocked($0.path) }
        // Excluded copies leave their sets; locked copies stay, as the copy that's kept.
        duplicateSets = duplicateSets.compactMap { set in
            let files = set.files.filter { policy.evaluate($0.path) != .denied(.userExcluded) }
            return files.count > 1 ? DuplicateSet(id: set.id, size: set.size, allocatedPerCopy: set.allocatedPerCopy, files: files) : nil
        }
        // Excluded and locked items leave the Tray. Other copies of a locked file now name it
        // as the copy that stays.
        updateTray { $0.unstage { blocked($0.finding.path) } }
        stageDuplicates(duplicatesSelection)
    }

    // MARK: Applications

    public enum AppSort: String, CaseIterable, Hashable {
        case size
        case name
        case lastOpened
    }

    public private(set) var appsPhase: Phase = .idle
    /// Every app Raker found, the ones that are part of macOS included.
    public private(set) var installedApps: [AppBundleInfo] = []
    /// Where the last look for apps looked, and what Spotlight added.
    public private(set) var appsReport: AppInventory.Report?
    /// Which apps the list shows: every app that can be removed, unless another filter is picked.
    public var appFilter: AppFilter = .default {
        didSet {
            if let selectedApp, !appFilter.includes(selectedApp) { selectedAppPath = nil }
        }
    }
    /// Sizes of app bundles, filled in as they're measured.
    public private(set) var appSizes: [String: UInt64] = [:]
    public private(set) var appLastOpened: [String: Date] = [:]
    public var appSort: AppSort = .size
    public var appSearch = ""
    public var selectedAppPath: String? {
        didSet {
            if selectedAppPath != oldValue { loadAppFiles() }
        }
    }
    public private(set) var appFilesPhase: Phase = .idle
    /// The selected app's bundle and files.
    public private(set) var appFiles: [AppFile] = []
    public private(set) var appFileMeasurements: [String: PathMeasurement] = [:]
    private var appFilesTask: Task<Void, Never>?

    public var selectedApp: AppBundleInfo? {
        installedApps.first { $0.path == selectedAppPath }
    }

    /// The apps the filter shows, in the chosen order, filtered by the search text.
    public var visibleApps: [AppBundleInfo] {
        let shown = installedApps.filter(appFilter.includes)
        let filtered = appSearch.isEmpty ? shown : shown.filter {
            $0.name.localizedCaseInsensitiveContains(appSearch) || $0.bundleID.localizedCaseInsensitiveContains(appSearch)
        }
        switch appSort {
        case .name: return filtered
        case .size: return filtered.sorted { (appSizes[$0.path] ?? 0) > (appSizes[$1.path] ?? 0) }
        case .lastOpened:
            return filtered.sorted { (appLastOpened[$0.path] ?? .distantPast) < (appLastOpened[$1.path] ?? .distantPast) }
        }
    }

    /// How many apps a filter shows, before any search.
    public func appCount(_ filter: AppFilter) -> Int {
        installedApps.reduce(0) { $0 + (filter.includes($1) ? 1 : 0) }
    }

    /// The list's headline: how many apps can be removed.
    public var appsHeadline: String {
        let count = appCount(.removable)
        return count == 1 ? "1 app you can remove" : "\(count.formatted()) apps you can remove"
    }

    /// Where Raker looked, and how many of the apps are outside the Applications folders or
    /// part of macOS.
    public var appsDetail: String {
        var sentences: [String] = []
        let outside = appCount(.outsideApplications)
        if outside > 0 {
            sentences.append(outside == 1 ? "1 is outside the Applications folders." : "\(outside.formatted()) are outside the Applications folders.")
        }
        let system = appCount(.partOfMacOS)
        if system > 0 {
            sentences.append(system == 1 ? "1 more is part of macOS." : "\(system.formatted()) more are part of macOS.")
        }
        let home = NSHomeDirectory()
        let folders = (appsReport?.folders ?? AppInventory.standardFolders()).map {
            $0.hasPrefix(home + "/") ? "~" + $0.dropFirst(home.count) : $0
        }
        let looked = "Raker looked in \(folders.formatted(.list(type: .and))) and the folders inside them, and at macOS's own apps"
        switch appsReport?.spotlight {
        case .noAnswer:
            sentences.append(looked + ". Spotlight didn't answer, so apps elsewhere, such as in Downloads, may be missing.")
        case .notAsked:
            sentences.append(looked + ".")
        case .answered, nil:
            sentences.append(looked + ", and asked Spotlight for apps anywhere else, such as in Downloads or on another drive.")
        }
        return sentences.joined(separator: " ")
    }

    public func isRunning(_ app: AppBundleInfo) -> Bool {
        apps.isRunning(bundleID: app.bundleID)
    }

    /// Finds the apps, then their last-opened dates, then their sizes, a few at a time so the
    /// list fills in: the ones that can be removed first.
    /// - Parameter inventory: Where to look; tests pass one that looks in their own folders.
    public func loadApps(using inventory: AppInventory = AppInventory()) {
        appsPhase = .scanning
        let metadata = metadata
        Task {
            let report = await Task.detached(priority: .userInitiated) { inventory.find() }.value
            appsReport = report
            installedApps = report.apps
            appsPhase = .finished
            let found = report.apps.filter(\.isRemovable) + report.apps.filter(\.isPartOfMacOS)
            appLastOpened = await Task.detached(priority: .utility) {
                var dates: [String: Date] = [:]
                for app in found { dates[app.path] = metadata.lastOpened(app.path) }
                return dates
            }.value
            for start in stride(from: 0, to: found.count, by: 6) {
                let bundles = found[start ..< min(start + 6, found.count)].map {
                    AppFile(path: $0.path, kind: .application, confidence: .high, isShared: false, reason: .bundle)
                }
                let measured = await Task.detached(priority: .utility) { AppFile.measure(bundles) }.value
                for (path, measurement) in measured {
                    appSizes[path] = measurement.size.allocated
                }
            }
        }
    }

    /// Finds and measures the selected app's files.
    private func loadAppFiles() {
        appFilesTask?.cancel()
        appFiles = []
        appFileMeasurements = [:]
        guard let app = selectedApp else {
            appFilesPhase = .idle
            return
        }
        appFilesPhase = .scanning
        let others = installedApps
        let rules = (try? rulePack.get().rules) ?? []
        let managed = managedData
        appFilesTask = Task {
            let files = await Task.detached(priority: .userInitiated) {
                AssociatedFileFinder(otherApps: others, rules: rules, managedData: managed).files(for: app, identity: AppIdentity.of(app))
            }.value
            guard !Task.isCancelled, selectedAppPath == app.path else { return }
            appFiles = files
            appFilesPhase = .finished
            let measured = await Task.detached(priority: .userInitiated) { AppFile.measure(files) }.value
            guard !Task.isCancelled, selectedAppPath == app.path else { return }
            appFileMeasurements = measured
        }
    }

    /// Finding IDs of the selected app's files that are staged.
    public var appsSelection: Set<String> {
        get { tray.ids(from: .apps) }
        set { stage(newValue, from: .apps, among: appFindings()) }
    }

    /// The selected app's files as findings to stage. An app that's part of macOS has none:
    /// its files are listed to look at, and nothing of it can go in the Tray from here.
    private func appFindings() -> [Finding] {
        guard let app = selectedApp, app.isRemovable else { return [] }
        return appFiles.compactMap { $0.finding(for: app, size: appFileMeasurements[$0.path]?.size) }
    }

    /// Kinds of files a reset removes: the app and its data stay.
    public static let resettableKinds: Set<AppFile.Kind> = [.preferences, .caches, .savedState, .webData, .logs, .temporary]

    /// Stages the app and every file that's certainly its own, then opens the review.
    public func stageUninstall() {
        guard selectedApp?.isRemovable == true else { return }
        appsSelection.formUnion(appFiles.filter(\.isPreselected).map { "apps:\($0.path)" })
        isReviewingTray = true
    }

    /// Stages the app's settings, caches, saved windows and logs, keeping the app and its data.
    /// Not for an app that's part of macOS.
    public func stageReset() {
        guard selectedApp?.isRemovable == true else { return }
        appsSelection.formUnion(appFiles.filter { $0.isPreselected && Self.resettableKinds.contains($0.kind) }.map { "apps:\($0.path)" })
        isReviewingTray = true
    }

    // MARK: Leftovers

    public private(set) var leftoversPhase: Phase = .idle
    /// What removed apps left behind, the largest first once measured.
    public private(set) var leftovers: [Leftovers] = []
    public private(set) var leftoverMeasurements: [String: PathMeasurement] = [:]

    /// Looks for leftovers, then measures them. Staged leftovers that are gone, or whose app
    /// is installed again, leave the Tray.
    /// - Parameter finder: Where to look; tests pass one that looks in their own home folder.
    public func loadLeftovers(using finder: LeftoverFinder? = nil) {
        leftoversPhase = .scanning
        let managed = managedData
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                if let finder { return finder.leftovers() }
                let installed = AppInventory().apps().map(AppIdentity.of)
                // A fresh directory, so an app installed since the last look counts.
                return LeftoverFinder(apps: LaunchServicesAppDirectory(), installed: installed, managedData: managed).leftovers()
            }.value
            leftovers = found
            leftoversPhase = .finished
            let files = found.flatMap(\.files)
            leftoverMeasurements = await Task.detached(priority: .userInitiated) { AppFile.measure(files) }.value
            leftovers.sort { size(of: $0) > size(of: $1) }
            restage(from: .leftovers, keepingOnly: leftoverFindings())
        }
    }

    /// A removed app's measured files, together.
    public func size(of leftovers: Leftovers) -> UInt64 {
        leftovers.files.reduce(UInt64(0)) { $0 &+ (leftoverMeasurements[$1.path]?.size.allocated ?? 0) }
    }

    /// Finding IDs of the leftovers that are staged.
    public var leftoversSelection: Set<String> {
        get { tray.ids(from: .leftovers) }
        set { stage(newValue, from: .leftovers, among: leftoverFindings()) }
    }

    private func leftoverFindings() -> [Finding] {
        leftovers.flatMap { group in
            group.files.compactMap { $0.finding(leftBy: group.bundleID, size: leftoverMeasurements[$0.path]?.size) }
        }
    }

    /// Stages the leftovers Raker is certain of, then opens the review.
    public func stageCertainLeftovers() {
        leftoversSelection.formUnion(leftovers.flatMap(\.files).filter(\.isPreselected).map { "leftovers:\($0.path)" })
        isReviewingTray = true
    }

    /// Leftovers of an app that's installed again since they were staged are its data again.
    private func unstageReinstalledLeftovers() {
        let back = LeftoverFinder.reinstalled(tray.items(from: .leftovers).map(\.finding), apps: LaunchServicesAppDirectory())
        guard !back.isEmpty else { return }
        updateTray { $0.unstage { back.contains($0.id) } }
    }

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
        switch selection ?? .overview {
        case .largest: report != nil
        case .cleanup: hasResults(cleanupPhase) && cleanupReport?.groups.isEmpty == false
        case .downloads: hasResults(downloadsPhase) && !downloadsFindings.isEmpty
        case .largeAndOld: hasResults(largePhase) && !largeFindings.isEmpty
        case .duplicates: hasResults(duplicatesPhase) && !duplicateSets.isEmpty
        case .overview, .performance, .applications, .leftovers, .growth, .history: false
        }
    }

    /// Results are on hand once a section finishes, and stay while it looks again.
    private func hasResults(_ phase: Phase) -> Bool {
        phase == .finished || phase == .scanning
    }

    /// The file or folder in focus in Largest Items: the selected row, or the folder shown.
    public var inspectedLocation: SizeTree.Index? {
        guard let tree = report?.tree else { return nil }
        return largestSelection.first ?? browsedIndex ?? tree.root
    }

    /// What Raker knows about the location in focus in Largest Items.
    public private(set) var locationExplanation: LocationExplanation?
    /// The location in focus as a finding, so it can be staged like anything else.
    private var explorerFinding: Finding?

    /// The finding in focus in the current section.
    public var inspectedFinding: Finding? {
        if selection == .largest { return explorerFinding }
        guard let section = selection, let id = inspectedIDs[section] else { return nil }
        switch section {
        case .cleanup: return cleanupReport?.findings.first { $0.id == id }
        case .downloads: return downloadsFindings.first { $0.id == id }
        case .largeAndOld: return largeFindings.first { $0.id == id }
        case .duplicates: return duplicateFinding(at: id)
        case .largest, .overview, .performance, .applications, .leftovers, .growth, .history: return nil
        }
    }

    /// Whether a duplicate is a copy of its set that stays: the kept copy, or one an app manages.
    public func isKeptCopy(_ finding: Finding) -> Bool {
        guard finding.category == "duplicates",
              let set = duplicateSets.first(where: { $0.files.contains { $0.path == finding.path } })
        else { return false }
        return keeper(of: set).path == finding.path || set.files.contains { $0.path == finding.path && $0.isProtected }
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
        switch selection ?? .overview {
        case .cleanup: cleanupSelection.formSymmetricDifference([finding.id])
        case .downloads: downloadsSelection.formSymmetricDifference([finding.id])
        case .largeAndOld: largeSelection.formSymmetricDifference([finding.id])
        case .duplicates: duplicatesSelection.formSymmetricDifference([finding.path])
        case .largest:
            if tray.contains(finding.id) {
                updateTray { $0.unstage(finding.id) }
            } else if canStageFromExplorer(finding) {
                stageAsking([TrayItem(finding: markingHeldAppData(finding, at: inspectedLocation), source: .largest)])
            }
        case .overview, .performance, .applications, .leftovers, .growth, .history: break
        }
    }

    /// Whether something found while exploring may go in the Tray: only what the safety
    /// policy lets a person choose, and never synced items.
    public func canStageFromExplorer(_ finding: Finding) -> Bool {
        !finding.isSynced && userRulePolicy.evaluate(finding.path).permitsUserSelection
    }

    /// Stages or unstages several rows of Largest Items at once. Staging app data asks first.
    public func setStaged(_ indices: Set<SizeTree.Index>, _ staged: Bool) {
        guard let tree = report?.tree else { return }
        let findings = indices.compactMap { index in
            makeExplorerFinding(tree: tree, index: index, explanation: explain(tree.path(of: index)))
                .map { markingHeldAppData($0, at: index) }
        }
        guard staged else {
            updateTray { tray in
                for finding in findings { tray.unstage(finding.id) }
            }
            return
        }
        stageAsking(findings.filter(canStageFromExplorer).map { TrayItem(finding: $0, source: .largest) })
    }

    /// The finding, marked as app data when the folder it is holds a library package an app
    /// manages, such as a Photos library moved into it. Only the scan's tree tells that.
    private func markingHeldAppData(_ finding: Finding, at index: SizeTree.Index?) -> Finding {
        guard finding.managingApp == nil, let tree = report?.tree, let index, tree.path(of: index) == finding.path,
              tree.kind(of: index) == .directory, let managed = userRulePolicy.managedLocation(of: index, in: tree)
        else { return finding }
        var marked = finding
        marked.constraints.append(managed.constraint)
        return marked
    }

    private func inspect() {
        selection == .largest ? inspectLocation() : loadThumbnail()
    }

    /// Explains the location in focus in Largest Items and prepares it for staging.
    private func inspectLocation() {
        guard selection == .largest, let tree = report?.tree, let index = inspectedLocation else {
            locationExplanation = nil
            explorerFinding = nil
            return
        }
        let path = tree.path(of: index)
        if locationExplanation?.path != path {
            locationExplanation = explain(path)
        }
        explorerFinding = makeExplorerFinding(tree: tree, index: index, explanation: locationExplanation)
        loadThumbnail()
    }

    /// The answer to "what is this?", without measuring: the tree already has the sizes.
    private func explain(_ path: String) -> LocationExplanation? {
        guard case .success(let pack) = rulePack else { return nil }
        return LocationExplainer(pack: pack, apps: apps).explain(path, measuring: false)
    }

    /// A finding for something chosen while exploring. It's the person's own choice, so it
    /// always goes to the Trash, and the executor checks the policy allows choosing it.
    private func makeExplorerFinding(tree: SizeTree, index: SizeTree.Index, explanation: LocationExplanation?) -> Finding? {
        let path = tree.path(of: index)
        guard let status = try? FileStatus.of(path), !status.isSymlink else { return nil }
        var evidence: [Evidence] = []
        if let owner = explanation?.owner {
            switch owner.status {
            case .installed: evidence.append(.owner(name: owner.name, bundleID: owner.bundleID))
            case .notInstalled: evidence.append(.ownerNotInstalled(bundleID: owner.bundleID ?? owner.name))
            case .system, .unknown: break
            }
        }
        let managed = userRulePolicy.managedLocation(of: path)
        var constraints: [Constraint] = managed.map { [$0.constraint] } ?? []
        if tree.flags(of: index).contains(.dataless) || userRulePolicy.evaluate(path) == .selectionOnly(.syncedFolder)
            || cloudFiles.mayBeSynced(path) {
            constraints.append(.synced(provider: "cloud"))
        }
        let description: String
        if let managed {
            description = managed.findingExplanation
        } else if let rule = explanation?.rule {
            description = "\(rule.title). \(rule.explanation)"
        } else if let known = explanation?.knownLocation, explanation?.knownLocationIsExact == true {
            description = "\(known.title). \(known.explanation)"
        } else {
            description = "You chose it in Largest Items."
        }
        return Finding(
            id: "largest:\(path)",
            subject: .file(FileRef(path: path, identity: status.identity)),
            category: "explore",
            safety: .review,
            size: tree.size(of: index),
            evidence: evidence,
            explanation: description,
            constraints: constraints
        )
    }

    /// A finding for one copy in a duplicate set, as staging it would create.
    private func duplicateFinding(at path: String) -> Finding? {
        guard let set = duplicateSets.first(where: { $0.files.contains { $0.path == path } }),
              let file = set.files.first(where: { $0.path == path })
        else { return nil }
        let keeper = keeper(of: set)
        if let staged = set.findings(removing: [path], keeping: keeper).first {
            return staged
        }
        if let managed = file.managedBy {
            return Finding(
                id: "duplicates:\(path)",
                subject: .file(FileRef(path: path, identity: file.identity)),
                category: "duplicates",
                safety: .review,
                size: SizeEstimate(logical: set.size, allocated: set.allocatedPerCopy, reclaimable: file.reclaimable),
                explanation: "\(managed.findingExplanation) This copy always stays.",
                constraints: [managed.constraint]
            )
        }
        return Finding(
            id: "duplicates:\(path)",
            subject: .file(FileRef(path: path, identity: file.identity)),
            category: "duplicates",
            safety: .review,
            size: SizeEstimate(logical: set.size, allocated: set.allocatedPerCopy, reclaimable: file.reclaimable),
            explanation: "The copy that stays. Its \(set.files.count - 1) other cop\(set.files.count == 2 ? "y is" : "ies are") identical."
        )
    }

    /// Asks Quick Look for a thumbnail of the inspected file. Files in the cloud are left
    /// alone, so nothing is downloaded just to draw a picture.
    private func loadThumbnail() {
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

    /// Finding IDs staged from Caches & Temporary Files. Setting it stages and unstages
    /// listed items to match.
    public var cleanupSelection: Set<String> {
        get { tray.ids(from: .cleanup) }
        set { stage(newValue, from: .cleanup, among: cleanupReport?.findings ?? []) }
    }

    public var downloadsSelection: Set<String> {
        get { tray.ids(from: .downloads) }
        set { stage(newValue, from: .downloads, among: downloadsFindings) }
    }

    public var largeSelection: Set<String> {
        get { tray.ids(from: .largeAndOld) }
        set { stage(newValue, from: .largeAndOld, among: largeFindings) }
    }

    /// Paths of copies staged for removal. A set's kept copy is never among them.
    public var duplicatesSelection: Set<String> {
        get { Set(tray.items(from: .duplicates).map(\.finding.path)) }
        set { stageDuplicates(newValue) }
    }

    /// Makes the listed items staged from `source` exactly those in `ids`. Staged items that
    /// aren't listed, such as ones a filter hides, stay.
    private func stage(_ ids: Set<String>, from source: TrayItem.Source, among listed: [Finding]) {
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

    /// Stages the items, except data an app manages: for that, it asks first.
    private func stageAsking(_ items: [TrayItem]) {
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
            for item in confirmation.items {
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

    /// Stages the chosen copies of the sets on screen, each naming its set's current kept
    /// copy, which is never staged itself. Copies staged from earlier comparisons stay.
    private func stageDuplicates(_ paths: Set<String>) {
        var onScreen = Set<String>()
        var staged: [Finding] = []
        for set in duplicateSets {
            onScreen.formUnion(set.files.map(\.path))
            staged += set.findings(removing: paths, keeping: keeper(of: set))
        }
        let stagedIDs = Set(staged.map(\.id))
        updateTray { tray in
            tray.unstage { $0.source == .duplicates && onScreen.contains($0.finding.path) && !stagedIDs.contains($0.id) }
            for finding in staged {
                tray.stage(TrayItem(finding: finding, source: .duplicates))
            }
        }
    }

    /// After a fresh scan of a section: refreshes staged items that are still there, and, when
    /// `keepingOnly` is given, unstages the ones that aren't.
    private func restage(from source: TrayItem.Source, keepingOnly present: [Finding]?, updating listed: [Finding]? = nil) {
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

    private func updateTray(_ update: (inout Tray) -> Void) {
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

    private func learnAccess(_ update: (inout AccessMap) -> Void) {
        var updated = access
        update(&updated)
        guard updated != access else { return }
        access = updated
        UserDefaults.standard.set(updated.remembered, forKey: Self.accessKey)
    }

    private func learnAccess(from error: ScanError) {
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
        }
        volume = try? VolumeInfo.space(containing: path)
        volumeName = VolumeInfo.name(containing: path) ?? "Macintosh HD"
        volumeID = VolumeInfo.identifier(containing: path)
    }

    private static func describe(_ error: ScanError) -> String {
        switch error {
        case .rootNotFound(let path): "Raker couldn't find \(path)."
        case .rootNotDirectory(let path): "\(path) isn't a folder."
        case .rootUnreadable(let path, _): "Raker doesn't have permission to read \(path)."
        }
    }
}
