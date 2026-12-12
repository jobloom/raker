import FileSystemKit
import Foundation
import Persistence
import RakerModel
import ScanEngine
import SpaceIndex
import Synchronization
import SystemKit
import Testing
@testable import AppShell

/// Settings kept in memory, never in the Mac's preferences.
private final class MemoryPreferences: PreferenceStore {
    private(set) var values: [String: Any] = [:]
    func object(forKey defaultName: String) -> Any? { values[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
}

/// A clock the test moves by hand.
@MainActor
private final class TestClock {
    var date: Date
    init(_ date: Date) { self.date = date }
    func advance(days: Double) { date = date.addingTimeInterval(days * 86_400) }
}

/// What the scheduler would show, and macOS's answer when asked to let Raker notify.
private final class RecordingNotifications: ScheduleNotifying {
    struct Shown: Equatable, Sendable {
        let identifier: String
        let title: String
        let body: String
        let route: NotificationRoute
    }

    private struct State {
        var shown: [Shown] = []
        var allowed = true
        var asked = 0
    }

    private let state = Mutex(State())

    init(allowed: Bool = true) {
        state.withLock { $0.allowed = allowed }
    }

    func requestPermission() async throws -> Bool {
        state.withLock { state in
            state.asked += 1
            return state.allowed
        }
    }

    func showSchedule(identifier: String, title: String, body: String, route: NotificationRoute) async throws {
        state.withLock { $0.shown.append(Shown(identifier: identifier, title: title, body: body, route: route)) }
    }

    var shown: [Shown] { state.withLock { $0.shown } }
    var asked: Int { state.withLock { $0.asked } }
    func shown(startingWith prefix: String) -> [Shown] { shown.filter { $0.identifier.hasPrefix(prefix) } }
}

/// Low Power Mode and the thermal state, as the test sets them.
private final class TestConditions: WorkConditions {
    private let allowed = Atomic<Bool>(true)
    var allowsScheduledWork: Bool { allowed.load(ordering: .relaxed) }
    func set(_ value: Bool) { allowed.store(value, ordering: .relaxed) }
}

/// What the scheduler asked to scan, and the scheduler itself, for a scanner that acts on it.
@MainActor
private final class Calls {
    var scanned: [String] = []
    var busy = false
    weak var scheduler: Scheduler?
}

private struct Unexpected: Error {}

/// A folder to scan and a place for saved scans, in the temporary directory.
private struct Workspace {
    let folder: String
    let snapshots: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-schedule-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base.appendingPathComponent("home/Caches"), withIntermediateDirectories: true)
        folder = try FileStatus.resolvedPath(base.appendingPathComponent("home").path)
        snapshots = base.appendingPathComponent("Snapshots")
    }

    func write(_ relative: String, bytes: Int) throws {
        let url = URL(fileURLWithPath: folder + "/" + relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x3C, count: bytes).write(to: url)
    }

    func delete(_ relative: String) throws {
        try FileManager.default.removeItem(atPath: folder + "/" + relative)
    }

    func remove() { try? FileManager.default.removeItem(at: snapshots.deletingLastPathComponent()) }
}

private let utc: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}()

/// 1 December 2026, 10:00 UTC.
private let start = Date(timeIntervalSince1970: 1_796_119_200)

@Suite("Scan reminders, scheduled scans and growth alerts", .serialized)
@MainActor
struct SchedulerTests {
    private func makeScheduler(
        preferences: MemoryPreferences = MemoryPreferences(), notifications: RecordingNotifications,
        conditions: TestConditions = TestConditions(), clock: TestClock, calls: Calls = Calls(),
        savedScans: SavedScansModel? = nil
    ) -> Scheduler {
        let scheduler = Scheduler(
            preferences: preferences, notifications: notifications, conditions: conditions, now: { clock.date },
            calendar: utc, isBusy: { calls.busy },
            scanner: { path in
                calls.scanned.append(path)
                return try await ScanEngine().scan(ScanScope(path: path))
            },
            savedScans: savedScans)
        calls.scheduler = scheduler
        return scheduler
    }

    /// A finished scan of `folder`, as if it had finished at `date`.
    private func report(of folder: String, finishedAt date: Date) async throws -> ScanReport {
        let scanned = try await ScanEngine().scan(ScanScope(path: folder))
        return ScanReport(scope: scanned.scope, tree: scanned.tree, duration: scanned.duration, completed: true,
                          finishedAt: date, volumeID: scanned.volumeID)
    }

    @Test("A week or a month: the same day of the next month, or its last day")
    func frequencies() {
        let january31 = Date(timeIntervalSince1970: 1_801_389_600) // 31 January 2027, 10:00 UTC
        #expect(ScanFrequency.weekly.next(after: start, calendar: utc) == start.addingTimeInterval(7 * 86_400))
        #expect(utc.dateComponents([.month, .day], from: ScanFrequency.monthly.next(after: january31, calendar: utc))
            == DateComponents(month: 2, day: 28))
        #expect(utc.dateComponents([.month, .day], from: ScanFrequency.monthly.next(after: start, calendar: utc))
            == DateComponents(month: 1, day: 1))
    }

    @Test("A reminder comes a period after the last scan or reminder, says so once, and a scan in between moves the next one")
    func reminders() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        let clock = TestClock(start)
        let notifications = RecordingNotifications()
        let scheduler = makeScheduler(notifications: notifications, clock: clock)
        scheduler.setFolder(workspace.folder)
        await scheduler.setReminder(.weekly)
        #expect(scheduler.reminder == .weekly)
        #expect(scheduler.nextReminder == start.addingTimeInterval(7 * 86_400))

        clock.advance(days: 6.9)
        await scheduler.runDue()
        #expect(notifications.shown.isEmpty)

        clock.advance(days: 0.2)
        await scheduler.runDue()
        let reminder = try #require(notifications.shown.first)
        #expect(notifications.shown.count == 1)
        #expect(reminder.identifier == "reminder")
        #expect(reminder.route == .scan(path: workspace.folder))
        #expect(reminder.body.contains("nothing is removed"))
        #expect(scheduler.lastReminderAt == clock.date)
        await scheduler.runDue()
        #expect(notifications.shown.count == 1)

        // A scan three days later: the next reminder is a week after it, not after the reminder.
        clock.advance(days: 3)
        scheduler.noteScanFinished(try await report(of: workspace.folder, finishedAt: clock.date))
        #expect(scheduler.nextReminder == clock.date.addingTimeInterval(7 * 86_400))
        clock.advance(days: 6)
        await scheduler.runDue()
        #expect(notifications.shown.count == 1)
        clock.advance(days: 1.1)
        await scheduler.runDue()
        #expect(notifications.shown.count == 2)
        #expect(notifications.shown[1].body.contains("Raker last scanned"))

        // Turned off, nothing more comes.
        await scheduler.setReminder(nil)
        #expect(scheduler.nextReminder == nil)
        clock.advance(days: 30)
        await scheduler.runDue()
        #expect(notifications.shown.count == 2)
    }

    @Test("Nothing runs in Low Power Mode or at a serious thermal state; what's due waits and runs once the Mac may")
    func waitsForTheMac() async throws {
        let clock = TestClock(start)
        let notifications = RecordingNotifications()
        let conditions = TestConditions()
        let calls = Calls()
        let workspace = try Workspace()
        defer { workspace.remove() }
        let scheduler = makeScheduler(notifications: notifications, conditions: conditions, clock: clock, calls: calls)
        scheduler.setFolder(workspace.folder)
        await scheduler.setReminder(.weekly)
        await scheduler.setScanFrequency(.weekly)
        conditions.set(false)
        clock.advance(days: 8)
        await scheduler.runDue()
        #expect(scheduler.isWaiting)
        #expect(notifications.shown.isEmpty && calls.scanned.isEmpty)

        conditions.set(true)
        await scheduler.runDue()
        #expect(!scheduler.isWaiting)
        #expect(calls.scanned == [workspace.folder])
        // The scheduled scan counted as a scan, so no reminder came with it.
        #expect(notifications.shown(startingWith: "reminder").isEmpty)
        #expect(notifications.shown(startingWith: "scan.").count == 1)
    }

    @Test("A scheduled scan reads the folder when it's due, saves it for What Grew and says what grew; never beside the person's scan or cleanup")
    func scheduledScans() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        try workspace.write("Caches/a.bin", bytes: 2_000_000)
        try workspace.write("docs/b.bin", bytes: 1_000_000)
        let savedScans = SavedScansModel(database: try AppDatabase.inMemory(), directory: workspace.snapshots)
        savedScans.minimumBytes = 1
        let clock = TestClock(start)
        let notifications = RecordingNotifications()
        let calls = Calls()
        let scheduler = makeScheduler(notifications: notifications, clock: clock, calls: calls, savedScans: savedScans)
        scheduler.setFolder(workspace.folder)
        await scheduler.setScanFrequency(.weekly)
        #expect(scheduler.nextScan == start.addingTimeInterval(7 * 86_400))

        clock.advance(days: 6)
        await scheduler.runDue()
        #expect(calls.scanned.isEmpty)

        // Due, but the person is scanning: it waits for them.
        clock.advance(days: 1.01)
        calls.busy = true
        await scheduler.runDue()
        #expect(calls.scanned.isEmpty)
        calls.busy = false
        await scheduler.runDue()
        #expect(calls.scanned == [workspace.folder])
        #expect(scheduler.lastScheduledScanAt == clock.date)
        await savedScans.operationsFinished()
        #expect(savedScans.scans.count == 1)
        let first = try #require(notifications.shown(startingWith: "scan.").first)
        #expect(first.route == .whatGrew(folder: workspace.folder))
        #expect(first.title.contains("uses"))
        #expect(first.body.contains("Nothing was removed"))

        // A week later it grew: the scan says by how much, since the last saved scan. (Under
        // 10 MB either way counts as about the same.)
        try workspace.write("Caches/c.bin", bytes: 15_000_000)
        clock.advance(days: 7.01)
        await scheduler.runDue()
        #expect(calls.scanned.count == 2)
        await savedScans.operationsFinished()
        #expect(savedScans.scans.count == 2)
        let second = try #require(notifications.shown(startingWith: "scan.").last)
        #expect(second.title.contains("grew by"))
        // Not due again until a week after this one.
        clock.advance(days: 3)
        await scheduler.runDue()
        #expect(calls.scanned.count == 2)
    }

    @Test("A growth alert says once when its folder grows past its limit, and again only after it was back under")
    func growthAlerts() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        try workspace.write("Caches/a.bin", bytes: 2_000_000)
        let clock = TestClock(start)
        let notifications = RecordingNotifications()
        let scheduler = makeScheduler(notifications: notifications, clock: clock)
        scheduler.setFolder(workspace.folder)
        await scheduler.setScanFrequency(.weekly)
        let caches = workspace.folder + "/Caches"
        await scheduler.setLimit(folder: caches, allowance: 3_000_000, size: 2_000_000, scanFolder: workspace.folder)
        #expect(scheduler.limit(for: caches)?.limit == 5_000_000)

        func runWeek() async {
            clock.advance(days: 7.01)
            await scheduler.runDue()
        }

        // Under its limit: checked, nothing said.
        await runWeek()
        #expect(notifications.shown(startingWith: "growth.").isEmpty)
        #expect(scheduler.limit(for: caches)?.checkedAt == clock.date)
        #expect(scheduler.limit(for: caches)?.isPast == false)

        // Past it: said once, with what it uses now.
        try workspace.write("Caches/big.bin", bytes: 6_000_000)
        await runWeek()
        let alert = try #require(notifications.shown(startingWith: "growth.").first)
        #expect(alert.title.contains("grew past"))
        #expect(alert.route == .whatGrew(folder: workspace.folder))
        #expect(scheduler.limit(for: caches)?.notifiedAt == clock.date)
        await runWeek()
        #expect(notifications.shown(startingWith: "growth.").count == 1)

        // Back under, then past again: said again.
        try workspace.delete("Caches/big.bin")
        await runWeek()
        #expect(scheduler.limit(for: caches)?.notifiedAt == nil)
        try workspace.write("Caches/big.bin", bytes: 6_000_000)
        await runWeek()
        #expect(notifications.shown(startingWith: "growth.").count == 2)

        // Stopped, it's never checked or said again.
        scheduler.removeLimit(for: caches)
        try workspace.delete("Caches/big.bin")
        try workspace.write("Caches/bigger.bin", bytes: 9_000_000)
        await runWeek()
        #expect(notifications.shown(startingWith: "growth.").count == 2)
    }

    @Test("A scheduled scan stopped because the Mac went into Low Power Mode stays due, and runs once the Mac may")
    func stoppedForTheMac() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        try workspace.write("Caches/a.bin", bytes: 100_000)
        let clock = TestClock(start)
        let notifications = RecordingNotifications()
        let conditions = TestConditions()
        let calls = Calls()
        let scheduler = Scheduler(
            preferences: MemoryPreferences(), notifications: notifications, conditions: conditions, now: { clock.date },
            calendar: utc,
            scanner: { path in
                calls.scanned.append(path)
                if calls.scanned.count == 1 {
                    // Low Power Mode starts as the scan does.
                    conditions.set(false)
                    calls.scheduler?.conditionsChanged()
                }
                return try await ScanEngine().scan(ScanScope(path: path))
            },
            savedScans: nil)
        calls.scheduler = scheduler
        scheduler.setFolder(workspace.folder)
        await scheduler.setScanFrequency(.weekly)
        clock.advance(days: 7.01)
        await scheduler.runDue()
        #expect(calls.scanned.count == 1)
        #expect(scheduler.lastScheduledScanAt == nil)
        #expect(scheduler.isWaiting)
        #expect(notifications.shown.isEmpty)

        conditions.set(true)
        await scheduler.runDue()
        #expect(calls.scanned.count == 2)
        #expect(scheduler.lastScheduledScanAt == clock.date)
        #expect(notifications.shown(startingWith: "scan.").count == 1)
    }

    @Test("Turning anything on asks to notify first, once; when macOS says no, nothing is turned on")
    func permission() async throws {
        let clock = TestClock(start)
        let refused = RecordingNotifications(allowed: false)
        let scheduler = makeScheduler(notifications: refused, clock: clock)
        await scheduler.setReminder(.weekly)
        #expect(scheduler.reminder == nil)
        #expect(scheduler.problem != nil)
        await scheduler.setLimit(folder: "/Users/test/Library/Caches", allowance: 1_000_000_000, size: 1, scanFolder: "/Users/test")
        #expect(scheduler.limits.isEmpty)

        let notifications = RecordingNotifications()
        let allowed = makeScheduler(notifications: notifications, clock: clock)
        await allowed.setReminder(.monthly)
        await allowed.setScanFrequency(.weekly)
        await allowed.setLimit(folder: "/Users/test/Library/Caches", allowance: 1_000_000_000, size: 1, scanFolder: "/Users/test")
        #expect(notifications.asked == 1)
        #expect(allowed.reminder == .monthly && allowed.scanFrequency == .weekly && allowed.limits.count == 1)
    }

    @Test("Settings, when each thing last ran and the growth alerts are kept across launches")
    func keptAcrossLaunches() async throws {
        let clock = TestClock(start)
        let preferences = MemoryPreferences()
        let scheduler = makeScheduler(preferences: preferences, notifications: RecordingNotifications(), clock: clock)
        scheduler.setFolder("/Users/test")
        await scheduler.setReminder(.monthly)
        await scheduler.setScanFrequency(.weekly)
        await scheduler.setLimit(folder: "/Users/test/Library/Caches", allowance: 5_000_000_000, size: 2_000_000_000,
                                 scanFolder: "/Users/test")

        let relaunched = makeScheduler(preferences: preferences, notifications: RecordingNotifications(), clock: clock)
        #expect(relaunched.folder == "/Users/test")
        #expect(relaunched.reminder == .monthly && relaunched.scanFrequency == .weekly)
        #expect(relaunched.nextScan == scheduler.nextScan && relaunched.nextReminder == scheduler.nextReminder)
        #expect(relaunched.limits == scheduler.limits)
        #expect(relaunched.limit(for: "/Users/test/Library/Caches")?.limit == 7_000_000_000)
    }

    @Test("A scheduled scan reads the schedule's folder, and each folder an alert was set from that it doesn't hold")
    func targets() async throws {
        let clock = TestClock(start)
        let scheduler = makeScheduler(notifications: RecordingNotifications(), clock: clock)
        scheduler.setFolder("/A")
        await scheduler.setLimit(folder: "/A/x", allowance: 1, size: 9, scanFolder: "/A")
        await scheduler.setLimit(folder: "/B/y", allowance: 1, size: 8, scanFolder: "/B")
        await scheduler.setLimit(folder: "/B/z/w", allowance: 1, size: 7, scanFolder: "/B/z")
        await scheduler.setLimit(folder: "/D/e/f", allowance: 1, size: 6, scanFolder: "/D/e")
        await scheduler.setLimit(folder: "/D/g", allowance: 1, size: 5, scanFolder: "/D")
        await scheduler.setLimit(folder: "/E/h", allowance: 1, size: 4, scanFolder: "/elsewhere")
        #expect(scheduler.scanTargets == ["/A", "/B", "/D", "/E/h"])
        // The schedule's own folder stays, even inside another target.
        scheduler.setFolder("/D/e")
        #expect(scheduler.scanTargets.contains("/D/e") && scheduler.scanTargets.contains("/D"))
    }

    @Test("A reminder's click scans its folder from the Overview; an alert's opens What Grew")
    func routes() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        let app = AppModel(database: try AppDatabase.inMemory(), preferences: MemoryPreferences())
        app.selection = .history
        app.open(.scan(path: workspace.folder))
        #expect(app.selection == .overview)
        #expect(app.scope == .folder(URL(fileURLWithPath: workspace.folder, isDirectory: true)))
        let deadline = ContinuousClock.now + .seconds(30)
        while app.phase != .finished, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(app.report?.tree.rootPath == workspace.folder)

        app.open(.whatGrew(folder: workspace.folder))
        #expect(app.selection == .growth)
        #expect(ScanScopeChoice.scanning(NSHomeDirectory(), startupDisk: nil) == .home)
        #expect(ScanScopeChoice.scanning("/", startupDisk: StartupDisk(root: "/", dataVolume: "/System/Volumes/Data")) == .startupDisk)
    }
}
