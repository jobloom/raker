import Foundation
import Observation
import Persistence
import RakerFoundation
import RakerModel
import ScanEngine
import SpaceIndex

/// Saved scans for What grew: saving the last scan, listing and removing saved scans, and
/// comparing two of them. History only: nothing here becomes a cleanup selection, and the
/// scanned files are never opened or changed. Every read and write of the store runs off the
/// main thread, one at a time; a comparison runs beside them and a new choice cancels it.
@MainActor
@Observable
public final class SavedScansModel {
    /// A saved scan whose index record this version of Raker can't read. It can still be removed.
    public struct UnreadableScan: Hashable, Identifiable, Sendable {
        public let id: String
        public let rootPath: String?
        public let capturedAt: Date?
    }

    /// What the person asked to remove, waiting for them to confirm.
    public enum Removal: Hashable, Identifiable, Sendable {
        case scan(ScanSnapshotSummary)
        case unreadable(UnreadableScan)
        case all(count: Int)
        /// New retention periods that would remove this many saved scans.
        case expired(SnapshotRetention, count: Int)

        public var id: String {
            switch self {
            case .scan(let scan): scan.id.uuidString
            case .unreadable(let scan): "unreadable:" + scan.id
            case .all: "all"
            case .expired: "expired"
            }
        }
    }

    /// Something the timeline marks: a cleanup that removed items from the folder, or growth
    /// that came suddenly.
    public struct TimelineMark: Hashable, Identifiable, Sendable {
        public enum Kind: Hashable, Sendable {
            /// A cleanup removed this many bytes in this many items from the folder, to the
            /// Trash or deleted, and none of them has been put back.
            case cleanup(bytes: UInt64, items: Int)
            /// The folder grew by `bytes`, to `size`, since the saved scan before, which finished
            /// at `since`: at least `suddenGrowthPerDay` for each day in between. `isExact` is
            /// false when either scan couldn't read some locations, so that's growth as measured.
            case suddenGrowth(bytes: UInt64, size: UInt64, since: Date, isExact: Bool)
        }

        public let id: String
        public let date: Date
        public let kind: Kind
    }

    /// A cleanup as the timeline needs it: when it finished, and each item it removed for good,
    /// with its path's bytes and its size.
    struct Cleanup: Sendable {
        let id: UUID
        let date: Date
        let removed: [(path: [UInt8], bytes: UInt64)]
    }

    /// The listed folders' sizes at the timeline's saved scans, for their sparklines.
    public struct FolderHistory: Sendable {
        /// When each saved scan read finished, oldest first.
        public let dates: [Date]
        /// By the item's id in the comparison: its size at each of `dates`, or nil where that
        /// saved scan didn't record it or couldn't be read.
        public let sizes: [Int: [UInt64?]]
    }

    /// The most items each list of changes shows, so the most folders with a sparkline.
    public nonisolated static let listedItems = 100
    /// The most saved scans read for the sparklines, spread over the timeline: more points
    /// than this don't show in a line that small, and each one means reading a whole scan.
    nonisolated static let sparklineScans = 40

    /// Growth of at least this much a day between two saved scans in a row, counting at least
    /// one day, is marked as sudden: 1 GB.
    public nonisolated static let suddenGrowthPerDay: UInt64 = 1_000_000_000
    /// How many of the newest cleanups the timeline looks at.
    nonisolated static let cleanupLimit = 500

    /// Readable saved scans, newest first.
    public private(set) var scans: [ScanSnapshotSummary] = []
    public private(set) var unreadable: [UnreadableScan] = []
    /// False until the first list arrives.
    public private(set) var hasLoaded = false
    /// A save, a removal or a listing is under way.
    public private(set) var isWorking = false
    public private(set) var isComparing = false
    public private(set) var comparison: SnapshotComparison?
    /// The comparison's change per kind, every kind in order, counting only the items whose
    /// change is exactly known. Empty while there's no comparison.
    public private(set) var kindChanges: [StorageKindChange] = []
    /// Sizes for the sparklines of the folders the lists show; nil until they're read.
    public private(set) var history: FolderHistory?
    /// Why the last save, removal or listing failed, in plain words.
    public private(set) var problem: String?
    /// Why the chosen pair couldn't be compared.
    public private(set) var comparisonProblem: String?
    /// Something worth knowing about the last save, such as a raised threshold.
    public private(set) var notice: String?
    /// The folder whose saved scans are shown.
    public private(set) var folder: String?
    public private(set) var earlierID: UUID?
    public private(set) var laterID: UUID?
    /// Cleanups from the journal that removed something for good, newest first.
    private(set) var cleanups: [Cleanup] = []
    /// Files and folders under this size are left out of the next saved scan.
    public var minimumBytes = SnapshotCapture.defaultMinimumBytes
    /// A removal waiting for the person to confirm it.
    public var pendingRemoval: Removal?
    /// How long saved scans are kept: the periods stored with them, read on each refresh.
    public private(set) var retention = SnapshotRetention.standard

    private let database: AppDatabase?
    private let directory: URL?
    private let now: @Sendable () -> Date
    @ObservationIgnored private var opening: Task<SnapshotStore, Never>?
    @ObservationIgnored private var queue: Task<Void, Never>?
    @ObservationIgnored private var queued = 0
    @ObservationIgnored private var comparing: Task<Void, Never>?
    @ObservationIgnored private var historyTask: Task<Void, Never>?
    /// The saved scans the sparklines were last asked for, so a refresh that changes nothing
    /// doesn't read them again.
    @ObservationIgnored private var historyScanIDs: [UUID]?

    /// - Parameters:
    ///   - database: Where the index of saved scans is kept.
    ///   - directory: The folder for `database`'s saved-scan files: `AppPaths.snapshots` for
    ///     the database at `AppPaths.database`, and a folder of its own for any other. Opening
    ///     the store removes files its index doesn't list, so never pair a folder with another
    ///     database. Nil turns saved scans off.
    ///   - now: The clock retention goes by.
    public init(database: AppDatabase?, directory: URL?, now: @escaping @Sendable () -> Date = { Date() }) {
        self.database = database
        self.directory = directory
        self.now = now
    }

    public var isAvailable: Bool { database != nil && directory != nil }

    /// Folders with readable saved scans, by path.
    public var folders: [String] {
        Set(scans.map(\.rootPath)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The chosen folder's saved scans, newest first.
    public var folderScans: [ScanSnapshotSummary] {
        scans.filter { $0.rootPath == folder }
    }

    /// Scans that can be the later one of a pair: those that know which disk they were on.
    public var laterChoices: [ScanSnapshotSummary] {
        folderScans.filter { $0.volumeID != nil }
    }

    /// Scans that can be compared with the later one: the same disk and setting, and earlier.
    public var earlierChoices: [ScanSnapshotSummary] {
        guard let later = folderScans.first(where: { $0.id == laterID }) else { return [] }
        return folderScans.filter {
            $0.id != later.id && Self.comparable($0, later) && $0.capturedAt <= later.capturedAt
        }
    }

    /// Every saved scan the later one can be compared with, itself included, oldest first.
    public var timeline: [ScanSnapshotSummary] {
        guard let later = folderScans.first(where: { $0.id == laterID }) else { return [] }
        return folderScans.filter { Self.comparable($0, later) }.reversed()
    }

    /// The timeline's marks, oldest first: cleanups that removed something from the folder
    /// between its first and last saved scan, and sudden growth between two saved scans in a row.
    public var marks: [TimelineMark] {
        let scans = timeline
        guard let folder, let first = scans.first, let last = scans.last, scans.count >= 2 else { return [] }
        let cleanups = Self.cleanupMarks(cleanups, in: folder, from: first.capturedAt, through: last.capturedAt)
        return (cleanups + Self.suddenGrowth(in: scans)).sorted { $0.date < $1.date }
    }

    /// Whether this scan is saved already: the same folder and disk, finished at the same
    /// millisecond. Saving it again would only add a copy.
    public func isSaved(_ report: ScanReport) -> Bool {
        let finished = Int64((report.finishedAt.timeIntervalSince1970 * 1_000).rounded(.down))
        return scans.contains { scan in
            scan.rootPath == report.tree.rootPath && scan.volumeID == report.volumeID
                && Int64((scan.capturedAt.timeIntervalSince1970 * 1_000).rounded()) == finished
        }
    }

    // MARK: Choosing

    public func selectFolder(_ path: String?) {
        guard path != folder else { return }
        folder = path
        chooseNewestPair()
        scheduleComparison()
    }

    public func selectLater(_ id: UUID?) {
        guard id != laterID else { return }
        laterID = id
        if !earlierChoices.contains(where: { $0.id == earlierID }) { earlierID = earlierChoices.first?.id }
        scheduleComparison()
    }

    public func selectEarlier(_ id: UUID?) {
        guard id != earlierID else { return }
        earlierID = id
        scheduleComparison()
    }

    // MARK: Store

    /// Lists the saved scans again, and reads the cleanups the timeline marks.
    public func refresh() async {
        let journal = database?.journal
        await perform { store in
            let (listed, retention, cleanups) = try await Task.detached(priority: .userInitiated) {
                (try store.list(), try store.retention(), Self.cleanups(in: journal))
            }.value
            self.cleanups = cleanups
            self.retention = retention
            self.apply(listed)
        }
    }

    /// Saves a finished scan, unless it's saved already, then removes the older saved scans
    /// that retention no longer keeps.
    public func save(_ report: ScanReport) async {
        await queueSave(report, comparing: true).value
    }

    /// Queues a save of a finished scan, as `save` does, and returns at once: anything asked of
    /// the store afterwards waits for it. The saved scan becomes What Grew's choice, unless
    /// `focusing` is false. Without `comparing`, as for a scan saved automatically while What
    /// Grew isn't shown, the pair isn't compared now; What Grew compares it when it next appears.
    @discardableResult
    func queueSave(_ report: ScanReport, comparing: Bool, focusing: Bool = true) -> Task<Void, Never> {
        let minimum = minimumBytes
        let now = now
        notice = nil
        return enqueue { store in
            // Checked once the operations before it are done, so a second click can't save a copy.
            guard !self.isSaved(report) else { return }
            let (saved, removed, listed) = try await Task.detached(priority: .userInitiated) {
                let saved = try store.save(SnapshotCapture.make(report, minimumBytes: minimum))
                // The scan just saved stays even if it finished on a day that already has a newer one.
                let removed = (try? store.removeExpired(now: now(), keeping: [saved.id])) ?? 0
                return (saved, removed, try store.list())
            }.value
            self.apply(listed, focusingOn: focusing ? saved : nil, comparing: comparing)
            self.notice = Self.notice(saved: saved, removed: removed)
        }
    }

    /// Saves a scan Raker made on its schedule, behind the operations queued before it. What
    /// Grew keeps the folder and pair it shows, unless it shows none yet.
    func saveScheduled(_ report: ScanReport) async {
        await queueSave(report, comparing: false, focusing: folder == nil).value
    }

    /// The newest saved scan a scan like `report` would be compared with: the same folder, disk
    /// and setting. Lists the saved scans first if they haven't been yet.
    func newestComparableScan(to report: ScanReport) async -> ScanSnapshotSummary? {
        if !hasLoaded { await refresh() }
        return scans.filter { scan in
            scan.rootPath == report.tree.rootPath && scan.volumeID != nil && scan.volumeID == report.volumeID
                && scan.crossesMountPoints == report.scope.crossesMountPoints
        }.max { $0.capturedAt < $1.capturedAt }
    }

    /// Removes saved scans: Raker's records only, never the scanned files. New retention
    /// periods are kept first, then the saved scans they no longer keep go.
    public func remove(_ removal: Removal) async {
        pendingRemoval = nil
        notice = nil
        let now = now
        await perform { store in
            let (listed, removed) = try await Task.detached(priority: .userInitiated) {
                () throws -> ([SavedScan], Int) in
                var removed = 0
                switch removal {
                case .scan(let scan): try store.remove(scan.id)
                case .unreadable(let scan): try store.remove(id: scan.id)
                case .all: try store.removeAll()
                case .expired(let retention, _):
                    try store.setRetention(retention)
                    removed = try store.removeExpired(by: retention, now: now())
                }
                return (try store.list(), removed)
            }.value
            if case .expired(let retention, _) = removal {
                self.retention = retention
                self.notice = Self.removedNotice(removed)
            }
            self.apply(listed)
        }
    }

    /// Keeps saved scans for new periods. Periods that would remove saved scans now ask first,
    /// through `pendingRemoval`, and change nothing until the person agrees; others apply at
    /// once. The saved scans are counted from a fresh list, after the operations before it, so
    /// the question names what would really go.
    public func changeRetention(_ new: SnapshotRetention) async {
        guard new != retention, new.isValid else { return }
        notice = nil
        let now = now
        await perform { store in
            let (listed, count) = try await Task.detached(priority: .userInitiated) {
                () throws -> ([SavedScan], Int) in
                let listed = try store.list()
                let count = new.expired(listed.compactMap(\.summary), now: now()).count
                if count == 0 { try store.setRetention(new) }
                return (listed, count)
            }.value
            if count > 0 {
                self.pendingRemoval = .expired(new, count: count)
            } else {
                self.retention = new
            }
            self.apply(listed)
        }
    }

    /// Lets go of the comparison shown, stopping one under way, while no window shows it. The
    /// chosen folder and pair stay, and so does the store, which is never opened twice: the
    /// next refresh compares the pair again.
    public func releaseComparison() {
        comparing?.cancel()
        comparing = nil
        comparison = nil
        kindChanges = []
        stopHistory()
        comparisonProblem = nil
        isComparing = false
    }

    /// Waits for the comparison under way, for tests.
    func comparisonFinished() async {
        await comparing?.value
    }

    /// Waits for the sparklines' sizes being read, for tests.
    func historyLoaded() async {
        await historyTask?.value
    }

    /// Waits for the saves, removals and listings queued so far, for tests.
    func operationsFinished() async {
        await queue?.value
    }

    /// Runs `work` after the operations before it, with the store opened off the main thread.
    private func perform(_ work: @escaping @MainActor (SnapshotStore) async throws -> Void) async {
        await enqueue(work).value
    }

    /// Queues `work` behind the operations before it, at once, and returns its task.
    private func enqueue(_ work: @escaping @MainActor (SnapshotStore) async throws -> Void) -> Task<Void, Never> {
        guard isAvailable else {
            problem = "Raker couldn't open its database, so it can't save or compare scans."
            return Task {}
        }
        let previous = queue
        queued += 1
        isWorking = true
        let task = Task { @MainActor in
            await previous?.value
            defer {
                queued -= 1
                isWorking = queued > 0
            }
            guard let store = await store() else { return }
            do {
                try await work(store)
                problem = nil
            } catch {
                problem = Self.describe(error)
            }
        }
        queue = task
        return task
    }

    /// The store, opened once and off the main thread: opening it removes leftover files, and
    /// older saved scans age out then too.
    private func store() async -> SnapshotStore? {
        guard let database, let directory else { return nil }
        if let opening { return await opening.value }
        let now = now
        let task = Task.detached(priority: .userInitiated) {
            let store = database.snapshots(directory: directory)
            // Best effort, with the stored periods: a failure here leaves them for the next save.
            _ = try? store.removeExpired(now: now())
            return store
        }
        opening = task
        return await task.value
    }

    /// Shows a new list, keeping the chosen folder and pair while they still exist.
    /// - Parameter comparing: Compare a newly chosen pair now. Otherwise the comparison shown
    ///   goes, and the next refresh, as What Grew appears, compares the pair chosen then.
    private func apply(_ listed: [SavedScan], focusingOn saved: ScanSnapshotSummary? = nil, comparing: Bool = true) {
        hasLoaded = true
        scans = listed.compactMap(\.summary)
        unreadable = listed.compactMap { scan in
            guard case .unreadable(let id, let rootPath, let capturedAt) = scan else { return nil }
            return UnreadableScan(id: id, rootPath: rootPath, capturedAt: capturedAt)
        }
        let previous = (folder, earlierID, laterID)
        if let saved {
            folder = saved.rootPath
            chooseNewestPair()
        } else if folder == nil || !scans.contains(where: { $0.rootPath == folder }) {
            folder = scans.first?.rootPath
            chooseNewestPair()
        } else if !laterChoices.contains(where: { $0.id == laterID }) {
            chooseNewestPair()
        } else if !earlierChoices.contains(where: { $0.id == earlierID }) {
            earlierID = earlierChoices.first?.id
        }
        if previous != (folder, earlierID, laterID) || (comparison == nil && comparisonProblem == nil) {
            if comparing {
                scheduleComparison()
            } else {
                releaseComparison()
            }
        } else if comparing, let comparison, historyScanIDs != Self.spread(timeline, count: Self.sparklineScans).map(\.id) {
            loadHistory(for: comparison)
        }
    }

    /// The folder's newest scan and the one before it on the same disk.
    private func chooseNewestPair() {
        laterID = laterChoices.first?.id
        earlierID = earlierChoices.first?.id
    }

    /// Compares the chosen pair off the main thread, cancelling the comparison before it.
    private func scheduleComparison() {
        comparing?.cancel()
        comparison = nil
        kindChanges = []
        stopHistory()
        comparisonProblem = nil
        guard let earlierID, let laterID else {
            isComparing = false
            comparing = nil
            return
        }
        isComparing = true
        comparing = Task { await compare(earlierID, laterID) }
    }

    private func compare(_ earlierID: UUID, _ laterID: UUID) async {
        guard let store = await store() else {
            isComparing = false
            return
        }
        let work = Task.detached(priority: .userInitiated) {
            let comparison = try SnapshotComparison.compare(store.load(earlierID), store.load(laterID))
            return (comparison, StorageKindClassifier.changes(in: comparison))
        }
        let result = await withTaskCancellationHandler {
            await work.result
        } onCancel: {
            work.cancel()
        }
        guard !Task.isCancelled, self.earlierID == earlierID, self.laterID == laterID else { return }
        isComparing = false
        switch result {
        case .success(let (value, kinds)):
            comparison = value
            kindChanges = kinds
            loadHistory(for: value)
        case .failure(let error): comparisonProblem = Self.describe(error)
        }
    }

    // MARK: Sparklines

    /// Reads the timeline's saved scans one at a time, off the main thread, for the sizes of the
    /// folders the lists show: all of them, or `sparklineScans` spread over a longer timeline.
    /// A saved scan that can't be read leaves a gap.
    private func loadHistory(for comparison: SnapshotComparison) {
        stopHistory()
        let scans = Self.spread(timeline, count: Self.sparklineScans)
        let scanIDs = scans.map(\.id)
        historyScanIDs = scanIDs
        let folders = [comparison.grew, comparison.shrank, comparison.uncertain]
            .flatMap { $0.prefix(Self.listedItems) }
            .filter { $0.kind == .folder }
        guard scans.count >= 2, !folders.isEmpty else { return }
        let paths = folders.map(\.relativePath)
        historyTask = Task {
            guard let store = await store() else { return }
            let work = Task.detached(priority: .utility) { () -> [[UInt64?]]? in
                var columns: [[UInt64?]] = []
                for id in scanIDs {
                    guard !Task.isCancelled else { return nil }
                    let scan = try? store.load(id)
                    columns.append(scan?.recordedSizes(of: paths) ?? Array(repeating: nil, count: paths.count))
                }
                return columns
            }
            let columns = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
            guard !Task.isCancelled, let columns, self.comparison?.earlier.id == comparison.earlier.id,
                self.comparison?.later.id == comparison.later.id
            else { return }
            var sizes: [Int: [UInt64?]] = [:]
            for (row, folder) in folders.enumerated() {
                sizes[folder.id] = columns.map { $0[row] }
            }
            history = FolderHistory(dates: scans.map(\.capturedAt), sizes: sizes)
        }
    }

    private func stopHistory() {
        historyTask?.cancel()
        historyTask = nil
        historyScanIDs = nil
        history = nil
    }

    /// At most `count` of `items`, spread evenly by position, keeping the first and the last.
    nonisolated static func spread<Item>(_ items: [Item], count: Int) -> [Item] {
        guard items.count > count, count >= 2 else { return items }
        let last = items.count - 1
        return (0..<count).map { index in items[(index * last + (count - 1) / 2) / (count - 1)] }
    }

    // MARK: Grow-back

    /// How much of what a cleanup removed has come back, as saved scans made after it recorded it.
    public struct GrowBack: Sendable, Hashable {
        /// What the cleanup removed for good: items moved to the Trash or deleted, and not put back.
        public let removedBytes: UInt64
        public let removedItems: Int
        /// What the newest saved scans since the cleanup recorded where those items were.
        public let cameBack: UInt64
        /// Removed items a later saved scan covers: it read a folder holding where they were.
        public let coveredItems: Int
        /// Covered items it recorded nothing for there: gone, or under its threshold.
        public let notRecorded: Int
        /// The smallest item those saved scans kept; smaller ones aren't recorded.
        public let threshold: UInt64
        /// When the newest saved scan read finished, and its folder when every item's scan was
        /// of the same one.
        public let asOf: Date?
        public let folder: String?
    }

    /// How much of what each cleanup removed has come back, by the cleanup's ID; empty until
    /// `refreshGrowBack(for:)` has read the saved scans.
    public private(set) var growBack: [UUID: GrowBack] = [:]

    /// Works out each finished cleanup's grow-back from the saved scans made after it, off the
    /// main thread and behind the operations queued before it, reading each saved scan once.
    public func refreshGrowBack(for receipts: [CleanupReceipt]) async {
        let finished = receipts.filter { $0.state != .running }
        await perform { store in
            if !self.hasLoaded { self.apply(try await Task.detached(priority: .utility) { try store.list() }.value) }
            let scans = self.scans
            self.growBack = await Task.detached(priority: .utility) {
                Self.growBack(of: finished, scans: scans) { try? store.load($0) }
            }.value
        }
    }

    /// The items with nothing else of the list around them: when two rules removed a folder and
    /// something inside it, the folder counts once, with what was in it.
    nonisolated static func outermost(_ items: [ExecutedItem]) -> [ExecutedItem] {
        var kept: [(path: [UInt8], item: ExecutedItem)] = []
        for item in items.sorted(by: { $0.path.utf8.count < $1.path.utf8.count }) {
            let path = Array(item.path.utf8)
            if !kept.contains(where: { isInside(path, $0.path) }) { kept.append((path, item)) }
        }
        return kept.map(\.item)
    }

    /// Each cleanup's grow-back: for each item it removed for good, the size the newest saved scan
    /// after it, of a folder holding the item, recorded at the item's path. Saved scans only
    /// record items of their threshold and up, so an item under it counts as not recorded. A
    /// cache that has filled up again can hold more than was removed from it.
    nonisolated static func growBack(
        of receipts: [CleanupReceipt], scans: [ScanSnapshotSummary], load: (UUID) -> ScanSnapshot?
    ) -> [UUID: GrowBack] {
        let newestFirst = scans.sorted { $0.capturedAt > $1.capturedAt }
        var cache: [UUID: ScanSnapshot?] = [:]
        func snapshot(_ id: UUID) -> ScanSnapshot? {
            if let cached = cache[id] { return cached }
            let loaded = load(id)
            cache[id] = loaded
            return loaded
        }
        var result: [UUID: GrowBack] = [:]
        for receipt in receipts {
            let removed = outermost(receipt.items.filter { item in
                guard item.restoredAt == nil else { return false }
                switch item.outcome {
                case .movedToTrash, .deleted: return true
                case .skipped, .failed, .interrupted: return false
                }
            })
            guard !removed.isEmpty else { continue }
            // Each removed item, below the newest saved scan since the cleanup that holds it.
            var below: [UUID: [(relative: String, size: UInt64)]] = [:]
            for item in removed {
                let path = Array(item.path.utf8)
                guard let scan = newestFirst.first(where: {
                    $0.capturedAt > receipt.finishedAt && isInside(path, Array($0.rootPath.utf8))
                }) else { continue }
                let root = Array(scan.rootPath.utf8)
                let relative = path.count == root.count ? [] : Array(path.dropFirst(root == [UInt8(ascii: "/")] ? 1 : root.count + 1))
                below[scan.id, default: []].append((String(decoding: relative, as: UTF8.self), item.size.allocated))
            }
            var cameBack: UInt64 = 0
            var covered = 0
            var notRecorded = 0
            var used: [ScanSnapshotSummary] = []
            for (id, items) in below {
                guard let saved = snapshot(id), let summary = newestFirst.first(where: { $0.id == id }) else { continue }
                used.append(summary)
                let sizes = saved.recordedSizes(of: items.map(\.relative))
                for (item, size) in zip(items, sizes) {
                    covered += 1
                    // The scanned folder itself is always recorded, as the first entry.
                    let recorded = item.relative.isEmpty ? summary.rootSize.allocated : size
                    if let recorded { cameBack &+= recorded } else { notRecorded += 1 }
                }
            }
            let folders = Set(used.map(\.rootPath))
            result[receipt.id] = GrowBack(
                removedBytes: removed.reduce(0) { $0 &+ $1.size.allocated }, removedItems: removed.count,
                cameBack: cameBack, coveredItems: covered, notRecorded: notRecorded,
                threshold: used.map(\.minimumBytes).max() ?? 0, asOf: used.map(\.capturedAt).max(),
                folder: folders.count == 1 ? folders.first : nil)
        }
        return result
    }

    // MARK: Marks

    /// The cleanups that removed something for good: items moved to the Trash or deleted and
    /// not put back. None while a cleanup is still running, or when the journal can't be read.
    nonisolated static func cleanups(in journal: JournalStore?) -> [Cleanup] {
        guard let receipts = try? journal?.receipts(limit: cleanupLimit) else { return [] }
        return receipts.compactMap { receipt in
            guard receipt.state != .running else { return nil }
            let removed = receipt.items.compactMap { item -> (path: [UInt8], bytes: UInt64)? in
                guard item.restoredAt == nil else { return nil }
                switch item.outcome {
                case .movedToTrash, .deleted: return (Array(item.path.utf8), item.size.allocated)
                case .skipped, .failed, .interrupted: return nil
                }
            }
            return removed.isEmpty ? nil : Cleanup(id: receipt.id, date: receipt.finishedAt, removed: removed)
        }
    }

    /// A mark for each cleanup between `start` and `end` that removed something from `folder`.
    nonisolated static func cleanupMarks(
        _ cleanups: [Cleanup], in folder: String, from start: Date, through end: Date
    ) -> [TimelineMark] {
        let root = Array(folder.utf8)
        return cleanups.compactMap { cleanup in
            guard cleanup.date >= start, cleanup.date <= end else { return nil }
            var bytes: UInt64 = 0
            var items = 0
            for item in cleanup.removed where isInside(item.path, root) {
                bytes &+= item.bytes
                items += 1
            }
            guard items > 0 else { return nil }
            return TimelineMark(
                id: "cleanup:" + cleanup.id.uuidString, date: cleanup.date, kind: .cleanup(bytes: bytes, items: items))
        }
    }

    /// Whether `path` is `folder` or inside it, comparing bytes, as saved scans compare paths.
    nonisolated static func isInside(_ path: [UInt8], _ folder: [UInt8]) -> Bool {
        let slash = UInt8(ascii: "/")
        if folder == [slash] { return path.first == slash }
        return path.starts(with: folder) && (path.count == folder.count || path[folder.count] == slash)
    }

    /// A mark for each saved scan the folder grew to by at least `suddenGrowthPerDay` a day
    /// since the one before, counting at least one day. `scans` are oldest first. Scans that
    /// couldn't read some locations still count, as measured, and their mark says so.
    nonisolated static func suddenGrowth(in scans: [ScanSnapshotSummary]) -> [TimelineMark] {
        zip(scans, scans.dropFirst()).compactMap { earlier, later in
            let before = earlier.rootSize.allocated
            let after = later.rootSize.allocated
            guard after > before else { return nil }
            let days = max(1, later.capturedAt.timeIntervalSince(earlier.capturedAt) / 86_400)
            guard Double(after - before) >= Double(suddenGrowthPerDay) * days else { return nil }
            let isExact = [earlier, later].allSatisfy { $0.gapCount + $0.unmeasuredCount == 0 }
            return TimelineMark(
                id: "growth:" + later.id.uuidString, date: later.capturedAt,
                kind: .suddenGrowth(bytes: after - before, size: after, since: earlier.capturedAt, isExact: isExact))
        }
    }

    private static func comparable(_ a: ScanSnapshotSummary, _ b: ScanSnapshotSummary) -> Bool {
        a.volumeID != nil && a.volumeID == b.volumeID && a.crossesMountPoints == b.crossesMountPoints
    }

    static func describe(_ error: any Error) -> String {
        if error is SnapshotError || error is ComparisonError { return error.localizedDescription }
        return "Raker couldn't read or write its saved scans: \(error.localizedDescription)"
    }

    static func notice(saved: ScanSnapshotSummary, removed: Int) -> String? {
        var lines: [String] = []
        if saved.minimumBytes > saved.requestedMinimumBytes {
            lines.append(
                "This scan had more items than one saved scan can hold, so Raker kept only those of "
                    + "\(ByteCount(saved.minimumBytes).formatted) and up.")
        }
        if let removed = removedNotice(removed) { lines.append(removed) }
        return lines.isEmpty ? nil : lines.joined(separator: " ")
    }

    static func removedNotice(_ removed: Int) -> String? {
        guard removed > 0 else { return nil }
        return "Removed \(removed == 1 ? "1 older saved scan" : "\(removed.formatted()) older saved scans") "
            + "that Raker no longer keeps."
    }
}
