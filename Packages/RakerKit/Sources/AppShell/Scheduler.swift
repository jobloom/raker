import AppKit
import FileSystemKit
import Foundation
import Observation
import RakerFoundation
import RakerModel
import ScanEngine
import SpaceIndex
import SystemKit

/// How often a reminder or a scheduled scan comes.
public enum ScanFrequency: String, CaseIterable, Sendable, Hashable {
    case weekly
    case monthly

    /// When the next one is due: seven days after `date`, or the same day of the next month (its
    /// last day, when the next month is shorter).
    public func next(after date: Date, calendar: Calendar = .current) -> Date {
        switch self {
        case .weekly: calendar.date(byAdding: .day, value: 7, to: date) ?? date.addingTimeInterval(7 * 86_400)
        case .monthly: calendar.date(byAdding: .month, value: 1, to: date) ?? date.addingTimeInterval(30 * 86_400)
        }
    }

    public var title: String {
        switch self {
        case .weekly: "Every week"
        case .monthly: "Every month"
        }
    }
}

/// A folder the person asked to hear about if it grows again, from What Grew.
public struct GrowthLimit: Sendable, Hashable, Identifiable {
    /// The folder's absolute path.
    public var folder: String
    /// A scheduled scan that finds it larger than this, in bytes, says so.
    public var limit: UInt64
    /// Its size in the saved scan the person was looking at when they asked.
    public var sizeWhenSet: UInt64
    public var setAt: Date
    /// The saved scans' folder it was set from, which a scheduled scan reads to check it.
    public var scanFolder: String
    /// Its size the last time a scheduled scan checked it, and when.
    public var lastSize: UInt64?
    public var checkedAt: Date?
    /// When a scheduled scan found it past its limit and said so: nil until then, and again once
    /// a scan finds it back under, so each time it grows past its limit it's said once.
    public var notifiedAt: Date?

    public var id: String { folder }

    /// Whether the last check found it past its limit.
    public var isPast: Bool { (lastSize ?? 0) > limit }

    public init(folder: String, limit: UInt64, sizeWhenSet: UInt64, setAt: Date, scanFolder: String,
                lastSize: UInt64? = nil, checkedAt: Date? = nil, notifiedAt: Date? = nil) {
        self.folder = folder
        self.limit = limit
        self.sizeWhenSet = sizeWhenSet
        self.setAt = setAt
        self.scanFolder = scanFolder
        self.lastSize = lastSize
        self.checkedAt = checkedAt
        self.notifiedAt = notifiedAt
    }
}

/// Whether the Mac is in a state for work nobody asked for just now.
public protocol WorkConditions: Sendable {
    /// False in Low Power Mode and at a serious or critical thermal state.
    var allowsScheduledWork: Bool { get }
}

/// The Mac's own power and thermal state.
public struct SystemWorkConditions: WorkConditions {
    public init() {}

    public var allowsScheduledWork: Bool {
        let info = ProcessInfo.processInfo
        return !info.isLowPowerModeEnabled && info.thermalState != .serious && info.thermalState != .critical
    }
}

/// Scan reminders and scheduled scans, and the growth alerts scheduled scans check. They only
/// ever notify: a scheduled scan reads sizes, saves the scan for What Grew and says what grew,
/// and nothing here stages or removes anything.
///
/// - **Reminders** come a week or a month after the last scan, of any folder, or after the last
///   reminder; clicking one scans the schedule's folder.
/// - **Scheduled scans** read the schedule's folder a week or a month after its last scan, and
///   each folder a growth alert was set from that it doesn't hold. They run at utility priority,
///   never beside a scan or cleanup the person started, and wait while the Mac is in Low Power
///   Mode or at a serious thermal state; one under way stops when that starts and runs again
///   later.
/// - **Growth alerts** ("Tell me if this grows again") notify once when a scheduled scan finds
///   their folder past its limit, and again only after a scan has found it back under.
///
/// Settings, and when each last ran, are preferences. Raker runs them while it's open, in its
/// window or the menu bar; one due while Raker was closed runs once, when it opens.
@MainActor
@Observable
public final class Scheduler {
    /// How often to remind the person to scan; nil for never.
    public private(set) var reminder: ScanFrequency?
    /// How often to scan on its own; nil for never.
    public private(set) var scanFrequency: ScanFrequency?
    /// What scheduled scans read and reminders offer to scan: a folder, or the whole startup
    /// disk at "/".
    public private(set) var folder: String
    /// The growth alerts, largest folder first.
    public private(set) var limits: [GrowthLimit]
    public private(set) var lastReminderAt: Date?
    public private(set) var lastScheduledScanAt: Date?
    /// A scheduled scan is under way.
    public private(set) var isScanning = false
    /// Something is due, but the Mac is in Low Power Mode or too warm, so it waits.
    public private(set) var isWaiting = false
    /// Why the last reminder, scan or alert couldn't be done, in plain words.
    public private(set) var problem: String?
    public private(set) var isRequestingPermission = false

    /// The growth limits What Grew offers: how much more than its size now a folder may grow.
    public static let allowances: [UInt64] = [1_000_000_000, 5_000_000_000, 10_000_000_000, 50_000_000_000]
    /// How long the scheduler waits between looks at what's due, at most.
    static let longestWait: Duration = .seconds(3_600)
    /// How soon it looks again at something due that had to wait: for a scan or cleanup the
    /// person started to finish, or for the Mac to cool down or leave Low Power Mode.
    static let retryWait: Duration = .seconds(300)

    private let preferences: SchedulePreferences
    private let notifications: any ScheduleNotifying
    private let conditions: any WorkConditions
    private let now: @MainActor () -> Date
    private let calendar: Calendar
    private let isBusy: @MainActor () -> Bool
    private let scanner: @MainActor (String) async throws -> ScanReport
    private let savedScans: SavedScansModel?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    /// - Parameters:
    ///   - preferences: Where the settings are kept: the app's UserDefaults. Tests keep them in memory.
    ///   - conditions: Whether the Mac may do scheduled work now. Tests pass their own.
    ///   - now: The clock reminders and scans go by. Tests pass a clock they move.
    ///   - isBusy: Whether the person is scanning or cleaning: a scheduled scan waits for them.
    ///   - scanner: Scans a folder, or the whole disk at "/", at utility priority.
    ///   - savedScans: Where scheduled scans are saved for What Grew; nil saves none.
    init(
        preferences: any PreferenceStore, notifications: any ScheduleNotifying, conditions: any WorkConditions,
        now: @escaping @MainActor () -> Date = { Date() }, calendar: Calendar = .current,
        isBusy: @escaping @MainActor () -> Bool = { false },
        scanner: @escaping @MainActor (String) async throws -> ScanReport,
        savedScans: SavedScansModel?
    ) {
        self.preferences = SchedulePreferences(defaults: preferences)
        self.notifications = notifications
        self.conditions = conditions
        self.now = now
        self.calendar = calendar
        self.isBusy = isBusy
        self.scanner = scanner
        self.savedScans = savedScans
        reminder = self.preferences.reminder
        scanFrequency = self.preferences.scanFrequency
        folder = self.preferences.folder ?? NSHomeDirectory()
        limits = self.preferences.limits
        lastReminderAt = self.preferences.lastReminder
        lastScheduledScanAt = self.preferences.lastScheduledScan
    }

    deinit {
        loop?.cancel()
        running?.cancel()
    }

    // MARK: When

    /// When the next reminder comes: a period after the last scan or reminder, or after
    /// reminders were turned on. Nil while they're off.
    public var nextReminder: Date? {
        guard let reminder else { return nil }
        let since = [preferences.reminderSince, preferences.lastScan, lastReminderAt].compactMap { $0 }.max()
        return since.map { reminder.next(after: $0, calendar: calendar) }
    }

    /// When the next scheduled scan runs: a period after the last scan of the folder, or after
    /// scheduled scans were turned on. Nil while they're off.
    public var nextScan: Date? {
        guard let scanFrequency else { return nil }
        let since = [preferences.scanSince, preferences.lastFolderScan, lastScheduledScanAt].compactMap { $0 }.max()
        return since.map { scanFrequency.next(after: $0, calendar: calendar) }
    }

    /// The folders a scheduled scan reads: the schedule's folder, then each folder a growth
    /// alert was set from that it doesn't hold, each once.
    public var scanTargets: [String] {
        var targets: [String] = [folder]
        for limit in limits where !targets.contains(where: { Self.isSameOrInside(limit.folder, $0) }) {
            let target = Self.isSameOrInside(limit.folder, limit.scanFolder) ? limit.scanFolder : limit.folder
            // A wider folder makes a narrower one's scan unneeded, except the schedule's own.
            targets.removeAll { $0 != folder && Self.isSameOrInside($0, target) }
            targets.append(target)
        }
        return targets
    }

    /// The growth alert for this folder, if the person set one.
    public func limit(for folder: String) -> GrowthLimit? {
        limits.first { $0.folder == folder }
    }

    // MARK: Settings

    /// Reminds the person to scan, or stops. Turning reminders on asks macOS to let Raker
    /// notify, which shows its prompt only the first time; the first reminder comes a period
    /// after the last scan.
    public func setReminder(_ frequency: ScanFrequency?) async {
        guard frequency != reminder else { return }
        if frequency != nil, reminder == nil, scanFrequency == nil, limits.isEmpty {
            guard await mayNotify() else { return }
        }
        reminder = frequency
        preferences.reminder = frequency
        preferences.reminderSince = frequency == nil ? nil : now()
        problem = nil
        wake()
    }

    /// Scans on a schedule, or stops. Turning it on asks macOS to let Raker notify first, as
    /// reminders do; the first scheduled scan comes a period after the folder's last scan.
    public func setScanFrequency(_ frequency: ScanFrequency?) async {
        guard frequency != scanFrequency else { return }
        if frequency != nil, reminder == nil, scanFrequency == nil, limits.isEmpty {
            guard await mayNotify() else { return }
        }
        scanFrequency = frequency
        preferences.scanFrequency = frequency
        preferences.scanSince = frequency == nil ? nil : now()
        if frequency == nil { running?.cancel() }
        problem = nil
        wake()
    }

    /// What scheduled scans read, and reminders offer to scan.
    public func setFolder(_ path: String) {
        guard path != folder else { return }
        folder = path
        preferences.folder = path
        // A new folder's own scans count from now, not the last folder's.
        preferences.lastFolderScan = nil
        preferences.scanSince = scanFrequency == nil ? nil : now()
        wake()
    }

    /// Tells the person once when `folder` grows past `allowance` bytes more than `size`, its
    /// size in the saved scan of `scanFolder` they're looking at. A new limit replaces the
    /// folder's last one. The first alert asks macOS to let Raker notify.
    public func setLimit(folder: String, allowance: UInt64, size: UInt64, scanFolder: String) async {
        if reminder == nil, scanFrequency == nil, limits.isEmpty {
            guard await mayNotify() else { return }
        }
        let limit = GrowthLimit(folder: folder, limit: size &+ allowance, sizeWhenSet: size, setAt: now(),
                                scanFolder: scanFolder)
        limits.removeAll { $0.folder == folder }
        limits.append(limit)
        limits.sort { $0.sizeWhenSet > $1.sizeWhenSet }
        preferences.limits = limits
        problem = nil
    }

    public func removeLimit(for folder: String) {
        limits.removeAll { $0.folder == folder }
        preferences.limits = limits
    }

    /// A full scan finished, from the Overview or on the schedule: it counts as the last scan
    /// for reminders, and as the folder's last scan when it read the schedule's folder.
    public func noteScanFinished(_ report: ScanReport) {
        guard report.completed else { return }
        noteScan(of: report.tree.rootPath, at: report.finishedAt)
    }

    private func noteScan(of path: String, at date: Date) {
        preferences.lastScan = max(preferences.lastScan ?? .distantPast, date)
        if path == folder {
            preferences.lastFolderScan = max(preferences.lastFolderScan ?? .distantPast, date)
        }
    }

    // MARK: Running

    /// Looks at what's due from now on, and again whenever it may have changed: when the
    /// Mac leaves Low Power Mode or cools down, wakes, or a setting changes. The app calls it
    /// once, at launch.
    public func start() {
        guard loop == nil else { return }
        let center = NotificationCenter.default
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.conditionsChanged() }
            })
        }
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.wake() }
        })
        wake()
    }

    /// The Mac's power or thermal state changed: a scheduled scan under way stops when it may no
    /// longer run, and what waited for it runs when it may.
    func conditionsChanged() {
        if !conditions.allowsScheduledWork {
            running?.cancel()
            if nextReminder.map({ $0 <= now() }) == true || nextScan.map({ $0 <= now() }) == true { isWaiting = true }
        } else {
            wake()
        }
    }

    /// Looks at what's due now, then waits until the next thing is due, at most an hour.
    private func wake() {
        guard loop != nil || !observers.isEmpty else { return }
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.runDue()
                let wait = self.timeUntilNextDue()
                do { try await Task.sleep(for: wait, tolerance: .seconds(60)) } catch { return }
            }
        }
    }

    private func timeUntilNextDue() -> Duration {
        let next = [nextReminder, nextScan].compactMap { $0 }.min()
        guard let next else { return Self.longestWait }
        let seconds = next.timeIntervalSince(now())
        return seconds <= 0 ? Self.retryWait : min(.seconds(seconds), Self.longestWait)
    }

    /// Does what's due now: a scheduled scan, then a reminder, unless a scheduled scan just
    /// counted as a scan. Waits instead while the Mac is in Low Power Mode or too warm, and a
    /// scheduled scan waits while the person is scanning or cleaning.
    public func runDue() async {
        if let running {
            await running.value
            return
        }
        let task = Task { await self.performDue() }
        running = task
        await task.value
        running = nil
    }

    private func performDue() async {
        let date = now()
        let scanDue = nextScan.map { $0 <= date } ?? false
        let reminderDue = nextReminder.map { $0 <= date } ?? false
        guard scanDue || reminderDue else {
            isWaiting = false
            return
        }
        guard conditions.allowsScheduledWork else {
            isWaiting = true
            return
        }
        isWaiting = false
        if scanDue, !isBusy() {
            await scanOnSchedule(at: date)
        }
        if nextReminder.map({ $0 <= date }) == true, !Task.isCancelled {
            await remind(at: date)
        }
    }

    private func remind(at date: Date) async {
        let name = Self.name(of: folder)
        let body = (preferences.lastScan.map { "Raker last scanned \(Self.relative($0, to: date))." }
            ?? "Raker hasn't scanned since you asked for reminders.")
            + " Click to scan \(name); a scan only reads, and nothing is removed."
        do {
            try await notifications.showSchedule(identifier: "reminder", title: "Time for a scan",
                                                 body: body, route: .scan(path: folder))
            problem = nil
        } catch {
            problem = Self.describe(error)
        }
        // Said, or not allowed: either way, the next one waits a period.
        lastReminderAt = date
        preferences.lastReminder = date
    }

    /// Scans each target at utility priority, checks the growth alerts, saves each scan for What
    /// Grew and says what the schedule's folder did. A scan stopped by Low Power Mode or the
    /// thermal state leaves the run due, to try again; one that fails counts as run.
    private func scanOnSchedule(at date: Date) async {
        isScanning = true
        defer { isScanning = false }
        var failure: String?
        for target in scanTargets {
            guard !Task.isCancelled else { return }
            guard conditions.allowsScheduledWork else {
                isWaiting = true
                return
            }
            let report: ScanReport
            do {
                report = try await scanner(target)
            } catch {
                failure = "Raker couldn't scan \(Self.name(of: target)) on its schedule: \(Self.describe(error))"
                continue
            }
            guard report.completed else {
                // Stopped for the Mac's sake: it runs again once it may.
                isWaiting = !conditions.allowsScheduledWork
                return
            }
            // It counts as a scan when the scheduler's clock says it finished.
            noteScan(of: report.tree.rootPath, at: now())
            await checkLimits(in: report, at: date)
            let previous = await savedScans?.newestComparableScan(to: report)
            await savedScans?.saveScheduled(report)
            if target == folder {
                await announce(report, since: previous)
            }
        }
        lastScheduledScanAt = date
        preferences.lastScheduledScan = date
        if let failure { problem = failure }
    }

    /// Says what the schedule's folder did since its last saved scan.
    private func announce(_ report: ScanReport, since previous: ScanSnapshotSummary?) async {
        let name = Self.name(of: report.tree.rootPath, rootName: report.tree.rootName)
        let size = report.tree.allocatedSize(of: report.tree.root)
        let title: String
        if let previous {
            let before = previous.rootSize.allocated
            let when = Self.day(previous.capturedAt)
            let change = Int64(clamping: size) - Int64(clamping: before)
            title = change.magnitude < 10_000_000 ? "\(name) is about the same as on \(when)"
                : change > 0 ? "\(name) grew by \(ByteCount(change.magnitude).formatted) since \(when)"
                : "\(name) is \(ByteCount(change.magnitude).formatted) smaller than on \(when)"
        } else {
            title = "\(name) uses \(ByteCount(size).formatted)"
        }
        let body = "\(ByteCount(size).formatted) now. Raker scanned it on its schedule; What Grew shows what changed. Nothing was removed."
        do {
            try await notifications.showSchedule(identifier: "scan." + report.tree.rootPath, title: title, body: body,
                                                 route: .whatGrew(folder: report.tree.rootPath))
        } catch {
            problem = Self.describe(error)
        }
    }

    /// Checks each growth alert the scan holds, and says once when one's folder is past its limit.
    private func checkLimits(in report: ScanReport, at date: Date) async {
        let tree = report.tree
        var crossed: [GrowthLimit] = []
        for position in limits.indices where Self.isSameOrInside(limits[position].folder, tree.rootPath) {
            // A folder that's gone is under any limit.
            let size = tree.index(ofPath: limits[position].folder).map { tree.allocatedSize(of: $0) } ?? 0
            limits[position].lastSize = size
            limits[position].checkedAt = date
            if size <= limits[position].limit {
                limits[position].notifiedAt = nil
            } else if limits[position].notifiedAt == nil {
                crossed.append(limits[position])
            }
        }
        preferences.limits = limits
        for limit in crossed {
            let size = limit.lastSize ?? 0
            let title = "\(Self.name(of: limit.folder)) grew past \(ByteCount(limit.limit).formatted)"
            let body = "It uses \(ByteCount(size).formatted) now, up from \(ByteCount(limit.sizeWhenSet).formatted) when you "
                + "asked to hear about it, on \(Self.day(limit.setAt)). What Grew shows what's in it. Nothing was removed."
            do {
                try await notifications.showSchedule(identifier: "growth." + limit.folder, title: title, body: body,
                                                     route: .whatGrew(folder: limit.scanFolder))
            } catch {
                problem = Self.describe(error)
                continue
            }
            // Looked up again: the person may have removed or changed the alert meanwhile.
            if let position = limits.firstIndex(where: { $0.folder == limit.folder && $0.setAt == limit.setAt }) {
                limits[position].notifiedAt = date
                preferences.limits = limits
            }
        }
    }

    /// Asks macOS to let Raker notify, the first time anything here is turned on.
    private func mayNotify() async -> Bool {
        guard !isRequestingPermission else { return false }
        isRequestingPermission = true
        defer { isRequestingPermission = false }
        do {
            guard try await notifications.requestPermission() else {
                problem = Self.describe(StorageMonitorError.notificationsDenied)
                return false
            }
            return true
        } catch {
            problem = Self.describe(error)
            return false
        }
    }

    // MARK: Words

    /// A folder as people know it: Home, the disk's name for the whole disk, or its own name.
    static func name(of path: String, rootName: String? = nil) -> String {
        if path == "/" { return rootName ?? ScanScopeChoice.startupDiskName }
        if path == NSHomeDirectory() { return "Home" }
        return rootName ?? Paths.lastComponent(path)
    }

    /// A day, as "Dec 5".
    static func day(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day())
    }

    /// How long ago, in words: "today", "yesterday", "8 days ago".
    static func relative(_ date: Date, to now: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.dateTimeStyle = .named
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: now)
    }

    static func isSameOrInside(_ path: String, _ folder: String) -> Bool {
        path == folder || path.hasPrefix(folder == "/" ? "/" : folder + "/")
    }

    static func describe(_ error: any Error) -> String {
        if let error = error as? ScanError { return AppModel.describe(error) }
        return (error as? any LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

extension ScanScopeChoice {
    /// The choice that scans `path`: Downloads and Home by name, the whole startup disk at "/"
    /// when there's one to scan whole, and any other folder as itself.
    static func scanning(_ path: String, startupDisk: StartupDisk?) -> ScanScopeChoice {
        if path == "/", startupDisk != nil { return .startupDisk }
        if path == NSHomeDirectory() { return .home }
        if path == ScanScopeChoice.downloads.path { return .downloads }
        return .folder(URL(fileURLWithPath: path, isDirectory: true))
    }
}

/// The scheduler's settings, when each thing last ran, and the growth alerts. A value this
/// version doesn't know reads as off.
struct SchedulePreferences {
    let defaults: any PreferenceStore

    private enum Key {
        static let reminder = "schedule.reminder"
        static let reminderSince = "schedule.reminderSince"
        static let lastReminder = "schedule.lastReminder"
        static let lastScan = "schedule.lastScan"
        static let scanFrequency = "schedule.scan"
        static let scanSince = "schedule.scanSince"
        static let lastScheduledScan = "schedule.lastScheduledScan"
        static let lastFolderScan = "schedule.lastFolderScan"
        static let folder = "schedule.folder"
        static let limits = "schedule.growthLimits"
    }

    var reminder: ScanFrequency? {
        get { (defaults.object(forKey: Key.reminder) as? String).flatMap(ScanFrequency.init(rawValue:)) }
        nonmutating set { defaults.set(newValue?.rawValue, forKey: Key.reminder) }
    }

    var scanFrequency: ScanFrequency? {
        get { (defaults.object(forKey: Key.scanFrequency) as? String).flatMap(ScanFrequency.init(rawValue:)) }
        nonmutating set { defaults.set(newValue?.rawValue, forKey: Key.scanFrequency) }
    }

    var folder: String? {
        get { (defaults.object(forKey: Key.folder) as? String).flatMap { $0.hasPrefix("/") ? $0 : nil } }
        nonmutating set { defaults.set(newValue, forKey: Key.folder) }
    }

    var reminderSince: Date? { get { date(Key.reminderSince) } nonmutating set { defaults.set(newValue, forKey: Key.reminderSince) } }
    var lastReminder: Date? { get { date(Key.lastReminder) } nonmutating set { defaults.set(newValue, forKey: Key.lastReminder) } }
    var lastScan: Date? { get { date(Key.lastScan) } nonmutating set { defaults.set(newValue, forKey: Key.lastScan) } }
    var scanSince: Date? { get { date(Key.scanSince) } nonmutating set { defaults.set(newValue, forKey: Key.scanSince) } }
    var lastScheduledScan: Date? {
        get { date(Key.lastScheduledScan) }
        nonmutating set { defaults.set(newValue, forKey: Key.lastScheduledScan) }
    }
    var lastFolderScan: Date? {
        get { date(Key.lastFolderScan) }
        nonmutating set { defaults.set(newValue, forKey: Key.lastFolderScan) }
    }

    /// Each alert as a dictionary of plain values; one that doesn't read is left out.
    var limits: [GrowthLimit] {
        get {
            let stored = defaults.object(forKey: Key.limits) as? [[String: Any]] ?? []
            return stored.compactMap { record in
                guard let folder = record["folder"] as? String, folder.hasPrefix("/"),
                      let scanFolder = record["scanFolder"] as? String, scanFolder.hasPrefix("/"),
                      let limit = (record["limit"] as? NSNumber)?.uint64Value,
                      let size = (record["sizeWhenSet"] as? NSNumber)?.uint64Value,
                      let setAt = record["setAt"] as? Date
                else { return nil }
                return GrowthLimit(folder: folder, limit: limit, sizeWhenSet: size, setAt: setAt, scanFolder: scanFolder,
                                   lastSize: (record["lastSize"] as? NSNumber)?.uint64Value,
                                   checkedAt: record["checkedAt"] as? Date, notifiedAt: record["notifiedAt"] as? Date)
            }
        }
        nonmutating set {
            let records: [[String: Any]] = newValue.map { limit in
                var record: [String: Any] = [
                    "folder": limit.folder, "scanFolder": limit.scanFolder, "limit": NSNumber(value: limit.limit),
                    "sizeWhenSet": NSNumber(value: limit.sizeWhenSet), "setAt": limit.setAt,
                ]
                if let lastSize = limit.lastSize { record["lastSize"] = NSNumber(value: lastSize) }
                if let checkedAt = limit.checkedAt { record["checkedAt"] = checkedAt }
                if let notifiedAt = limit.notifiedAt { record["notifiedAt"] = notifiedAt }
                return record
            }
            defaults.set(records, forKey: Key.limits)
        }
    }

    private func date(_ key: String) -> Date? {
        defaults.object(forKey: key) as? Date
    }
}
