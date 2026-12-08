import FileSystemKit
import Foundation
import GRDB
import RakerFoundation
import RakerModel
import SystemKit
import Testing

@testable import AppShell
@testable import Persistence

private struct TimedOut: Error {}

@MainActor
private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw TimedOut() }
        try await Task.sleep(for: .milliseconds(20))
    }
}

/// Settings kept in memory, never in the Mac's preferences.
private final class MemoryPreferences: PreferenceStore {
    private(set) var values: [String: Any] = [:]

    func object(forKey defaultName: String) -> Any? { values[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
}

/// Stands in for macOS's notification center.
private actor FakeNotifications: StorageNotifying {
    var allows = true
    var fails = false
    private(set) var requests = 0
    private(set) var shown: [String] = []

    func deny() { allows = false }
    func setFailing(_ value: Bool) { fails = value }

    func requestPermission() async throws -> Bool {
        requests += 1
        return allows
    }

    func showLowSpace(title: String, body: String) async throws {
        if fails { throw StorageMonitorError.notificationsDenied }
        shown.append(title + "\n" + body)
    }
}

/// Stands in for macOS's login items.
@MainActor
private final class FakeLoginItem: LoginItemControlling {
    var state: LoginItemState = .off
    var failure: (any Error)?
    private(set) var changes: [Bool] = []
    var approvalNeeded = false

    func setEnabled(_ enabled: Bool) throws {
        if let failure { throw failure }
        changes.append(enabled)
        state = enabled ? (approvalNeeded ? .needsApproval : .on) : .off
    }

    func openSystemSettings() {}
}

/// Hands out the queued readings one at a time, then the last one again, or an error.
private actor Readings {
    private var queued: [VolumeReading]
    private var last: VolumeReading?
    private var fails = false
    private(set) var count = 0

    init(_ readings: [VolumeReading]) { queued = readings }

    func setFailing(_ value: Bool) { fails = value }
    func append(_ reading: VolumeReading) { queued.append(reading) }

    func read() throws -> VolumeReading {
        count += 1
        if fails { throw StorageMonitorError.incompleteReading }
        if !queued.isEmpty { last = queued.removeFirst() }
        guard let last else { throw StorageMonitorError.incompleteReading }
        return last
    }
}

/// A reading that waits until the test lets it finish.
private actor SuspendedReader {
    private var started = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var response: CheckedContinuation<VolumeReading, any Error>?

    func read() async throws -> VolumeReading {
        started = true
        for continuation in waiting { continuation.resume() }
        waiting = []
        return try await withCheckedThrowingContinuation { response = $0 }
    }

    func waitUntilReading() async {
        if started { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func complete(_ reading: VolumeReading) {
        response?.resume(returning: reading)
        response = nil
    }
}

@Suite("Storage monitor in the app", .serialized)
@MainActor
struct StorageMonitorModelTests {
    private static let disk = "F2CE1DC1-307C-41A8-9B73-31444C2E4326"
    /// 2026-12-06 10:00:00 UTC.
    private static let start = Date(timeIntervalSince1970: 1_796_551_200)

    private static func reading(
        _ availableGB: Double, minutes: Double = 0, name: String = "Macintosh HD", volume: String = disk
    ) -> VolumeReading {
        VolumeReading(
            volumeName: name,
            sample: StorageSample(
                volumeID: volume, observedAt: start.addingTimeInterval(minutes * 60),
                space: VolumeSpace(
                    total: 500_000_000_000, free: 1_000_000_000,
                    availableIncludingPurgeable: UInt64(availableGB * 1_000_000_000))))
    }

    /// Sizes as the app shows them, in this Mac's language.
    private static func gb(_ value: Double) -> String { ByteCount(UInt64(value * 1_000_000_000)).formatted }

    private static func monitor(
        _ defaults: MemoryPreferences, database: AppDatabase?, notifications: FakeNotifications, readings: Readings,
        others: [VolumeReading] = [], loginItem: FakeLoginItem = FakeLoginItem()
    ) -> StorageMonitorModel {
        StorageMonitorModel(
            store: database?.storageSamples, defaults: defaults, notifications: notifications,
            interval: nil, reader: { try await readings.read() }, otherVolumes: { others }, loginItem: loginItem)
    }

    @Test("Opens at login only with the monitor on, and turning the monitor off stops it")
    func launchAtLogin() async throws {
        let loginItem = FakeLoginItem()
        let model = Self.monitor(
            MemoryPreferences(), database: nil, notifications: FakeNotifications(), readings: Readings([Self.reading(40)]),
            loginItem: loginItem)
        #expect(model.launchAtLogin == .off)
        // Without the monitor, Raker opened at login would show nothing.
        model.setLaunchAtLogin(true)
        #expect(model.launchAtLogin == .off && loginItem.changes.isEmpty)

        model.setEnabled(true)
        model.setLaunchAtLogin(true)
        #expect(model.launchAtLogin == .on && loginItem.changes == [true])
        model.setEnabled(false)
        #expect(model.launchAtLogin == .off && loginItem.changes == [true, false])

        // macOS can ask for approval, refuse, or be changed in System Settings meanwhile.
        model.setEnabled(true)
        loginItem.approvalNeeded = true
        model.setLaunchAtLogin(true)
        #expect(model.launchAtLogin == .needsApproval && model.loginItemProblem == nil)
        loginItem.failure = LoginItemError.needsApp
        model.setLaunchAtLogin(false)
        #expect(model.launchAtLogin == .needsApproval && model.loginItemProblem == LoginItemError.needsApp.errorDescription)
        loginItem.state = .off
        model.refreshLoginItem()
        #expect(model.launchAtLogin == .off)
    }

    @Test("Turning the monitor off asks macOS first, and opening at login can always be turned off")
    func loginItemChangedElsewhere() async throws {
        let loginItem = FakeLoginItem()
        let model = Self.monitor(
            MemoryPreferences(), database: nil, notifications: FakeNotifications(), readings: Readings([Self.reading(40)]),
            loginItem: loginItem)
        model.setEnabled(true)
        // Turned on in System Settings after Raker last asked: turning the monitor off still stops it.
        loginItem.state = .on
        #expect(model.launchAtLogin == .off)
        model.setEnabled(false)
        #expect(loginItem.changes == [false] && model.launchAtLogin == .off)

        // Left on without the monitor, as when stopping it failed: it can be turned off, never on.
        loginItem.state = .on
        model.refreshLoginItem()
        model.setLaunchAtLogin(false)
        #expect(loginItem.changes == [false, false] && model.launchAtLogin == .off)
        model.setLaunchAtLogin(true)
        #expect(loginItem.changes == [false, false] && model.launchAtLogin == .off)
    }

    @Test("Lists disks that are local, shown in Finder, not the Mac's own and writable")
    func whichDisksAreListed() {
        #expect(StorageMonitorModel.listsAsOtherDisk(isLocal: true, isBrowsable: true, isInternal: false, isReadOnly: false))
        // A disk image doesn't say whether it's internal.
        #expect(StorageMonitorModel.listsAsOtherDisk(isLocal: true, isBrowsable: true, isInternal: nil, isReadOnly: false))
        // The Mac's own volumes, network volumes, hidden ones and read-only disks, which report free
        // space nothing can be written to, aren't listed.
        #expect(!StorageMonitorModel.listsAsOtherDisk(isLocal: true, isBrowsable: true, isInternal: true, isReadOnly: false))
        #expect(!StorageMonitorModel.listsAsOtherDisk(isLocal: false, isBrowsable: true, isInternal: nil, isReadOnly: false))
        #expect(!StorageMonitorModel.listsAsOtherDisk(isLocal: nil, isBrowsable: true, isInternal: false, isReadOnly: false))
        #expect(!StorageMonitorModel.listsAsOtherDisk(isLocal: true, isBrowsable: false, isInternal: false, isReadOnly: false))
        #expect(!StorageMonitorModel.listsAsOtherDisk(isLocal: true, isBrowsable: true, isInternal: false, isReadOnly: true))
    }

    @Test("This Mac's own disk is never among the other disks")
    func ownDiskNotListed() async throws {
        let home = try #require(VolumeInfo.identifier(containing: NSHomeDirectory()))
        let others = await Task.detached { StorageMonitorModel.readOtherVolumes() }.value
        #expect(!others.contains { $0.volumeID == home })
        #expect(others.allSatisfy { $0.space.total > 0 && $0.space.availableIncludingPurgeable <= $0.space.total })
    }

    @Test("Lists the other disks by name, never the home folder's twice, and forgets them when off")
    func otherDisks() async throws {
        let others = [
            Self.reading(300, name: "Photos", volume: "11111111-1111-1111-1111-111111111111"),
            Self.reading(40, name: "Macintosh HD"),
            Self.reading(900, name: "Backup", volume: "22222222-2222-2222-2222-222222222222"),
            Self.reading(900, name: "Backup", volume: "22222222-2222-2222-2222-222222222222"),
        ]
        let model = Self.monitor(
            MemoryPreferences(), database: nil, notifications: FakeNotifications(), readings: Readings([Self.reading(40)]),
            others: others)
        await model.refreshOtherVolumes()
        #expect(model.otherVolumes.isEmpty)
        model.setEnabled(true)
        await model.refresh()
        await model.refreshOtherVolumes()
        #expect(model.otherVolumes.map(\.volumeName) == ["Backup", "Photos"])
        model.setEnabled(false)
        #expect(model.otherVolumes.isEmpty)
    }

    @Test("The chart draws the kept readings and the latest one, once there are two")
    func chartPoints() async throws {
        let database = try AppDatabase.inMemory()
        let readings = Readings([Self.reading(40)])
        let model = Self.monitor(MemoryPreferences(), database: database, notifications: FakeNotifications(), readings: readings)
        model.setEnabled(true)
        await model.refresh()
        #expect(model.history.isEmpty)
        await readings.append(Self.reading(38, minutes: 30))
        await model.refresh()
        #expect(model.history.map(\.space.availableIncludingPurgeable) == [40_000_000_000, 38_000_000_000])
        await readings.append(Self.reading(37, minutes: 70))
        await model.refresh()
        #expect(model.history.map(\.space.availableIncludingPurgeable) == [40_000_000_000, 37_000_000_000])
    }

    @Test("Off by default: reads nothing, asks nothing and keeps nothing")
    func offByDefault() async throws {
        let defaults = MemoryPreferences()
        let database = try AppDatabase.inMemory()
        let notifications = FakeNotifications()
        let readings = Readings([Self.reading(1)])
        let model = Self.monitor(defaults, database: database, notifications: notifications, readings: readings)
        #expect(!model.isEnabled && !model.alertsEnabled && model.threshold == 10_000_000_000)
        model.start()
        await model.refresh()
        await model.setAlertsEnabled(true)
        #expect(model.latest == nil && model.menuBarTitle == "—")
        let read = await readings.count
        let asked = await notifications.requests
        #expect(read == 0 && asked == 0)
        #expect(try database.storageSamples.samples(volumeID: Self.disk).isEmpty)
        #expect(defaults.values.isEmpty)
    }

    @Test("Turning the monitor off discards a reading under way and notifies nothing")
    func offDuringReading() async throws {
        let defaults = MemoryPreferences()
        let database = try AppDatabase.inMemory()
        let notifications = FakeNotifications()
        let reader = SuspendedReader()
        // On, with notifications on: the reading below would notify if it counted.
        defaults.set(true, forKey: "storageMonitor.enabled")
        defaults.set(true, forKey: "storageMonitor.alertsEnabled")
        let model = StorageMonitorModel(
            store: database.storageSamples, defaults: defaults, notifications: notifications, interval: nil,
            reader: { try await reader.read() })
        #expect(model.isEnabled && model.alertsEnabled)
        let reading = Task { await model.refresh() }
        await reader.waitUntilReading()
        model.setEnabled(false)
        await reader.complete(Self.reading(1))
        await reading.value
        #expect(!model.isEnabled && model.latest == nil)
        #expect(await notifications.shown.isEmpty)
        #expect(try database.storageSamples.samples(volumeID: Self.disk).isEmpty)
        #expect(defaults.object(forKey: "storageMonitor.enabled") as? Bool == false)
    }

    @Test("Asks for permission only when notifications are turned on, then notifies once per spell, across relaunches")
    func notifiesOnce() async throws {
        let defaults = MemoryPreferences()
        let database = try AppDatabase.inMemory()
        let notifications = FakeNotifications()
        let readings = Readings([Self.reading(4.2)])
        let model = Self.monitor(defaults, database: database, notifications: notifications, readings: readings)
        model.setEnabled(true)
        await model.refresh()
        #expect(model.latest == Self.reading(4.2) && model.menuBarTitle == Self.gb(4.2))
        #expect(await notifications.requests == 0)
        #expect(await notifications.shown.isEmpty)

        // Turning them on asks once and checks right away: 4.2 GB is under the 10 GB default.
        await model.setAlertsEnabled(true)
        #expect(model.alertsEnabled && model.alertProblem == nil)
        #expect(await notifications.requests == 1)
        #expect(
            await notifications.shown == [
                "Less than \(Self.gb(10)) available\nMacintosh HD has \(Self.gb(4.2)) available, counting space macOS "
                    + "can free up. Open Raker to see what uses the space."
            ])
        await model.refresh()
        #expect(await notifications.shown.count == 1)

        // Relaunched: the settings and the spell are remembered.
        let reopened = Self.monitor(defaults, database: database, notifications: notifications, readings: readings)
        #expect(reopened.isEnabled && reopened.alertsEnabled)
        await reopened.refresh()
        #expect(await notifications.shown.count == 1)
        #expect(await notifications.requests == 1)
    }

    @Test("Denied permission leaves notifications off, and reading never asks again")
    func denied() async throws {
        let defaults = MemoryPreferences()
        let notifications = FakeNotifications()
        await notifications.deny()
        let model = Self.monitor(
            defaults, database: try AppDatabase.inMemory(), notifications: notifications, readings: Readings([Self.reading(1)]))
        model.setEnabled(true)
        await model.setAlertsEnabled(true)
        #expect(!model.alertsEnabled && model.alertProblem == StorageMonitorError.notificationsDenied.errorDescription)
        await model.refresh()
        await model.refresh()
        #expect(await notifications.requests == 1)
        #expect(await notifications.shown.isEmpty)
        // A problem with notifications isn't a problem with the reading.
        #expect(model.readingProblem == nil && model.menuBarTitle == Self.gb(1))
    }

    @Test("A failed reading keeps the last one, says why, and shows a dash in the menu bar")
    func failedReading() async throws {
        let defaults = MemoryPreferences()
        let readings = Readings([Self.reading(40)])
        let model = Self.monitor(
            defaults, database: try AppDatabase.inMemory(), notifications: FakeNotifications(), readings: readings)
        model.setEnabled(true)
        await model.refresh()
        await readings.setFailing(true)
        await model.refresh()
        #expect(model.latest == Self.reading(40))
        #expect(model.readingProblem == StorageMonitorError.incompleteReading.errorDescription)
        #expect(model.menuBarTitle == "—")
        await readings.setFailing(false)
        await model.refresh()
        #expect(model.readingProblem == nil && model.menuBarTitle == Self.gb(40))
    }

    @Test("A notification that couldn't be shown doesn't count, and is tried again")
    func failedNotification() async throws {
        let defaults = MemoryPreferences()
        let notifications = FakeNotifications()
        let model = Self.monitor(
            defaults, database: try AppDatabase.inMemory(), notifications: notifications, readings: Readings([Self.reading(3)]))
        model.setEnabled(true)
        await notifications.setFailing(true)
        await model.setAlertsEnabled(true)
        #expect(model.alertsEnabled && model.alertProblem != nil)
        #expect(model.readingProblem == nil && model.menuBarTitle == Self.gb(3))
        await notifications.setFailing(false)
        await model.refresh()
        #expect(model.alertProblem == nil)
        #expect(await notifications.shown.count == 1)
    }

    @Test("Notifies even when the reading can't be kept, and keeps reading")
    func notifiesWithoutDatabase() async throws {
        let defaults = MemoryPreferences()
        let database = try AppDatabase.inMemory()
        try await database.writer.write { db in
            try db.execute(
                sql: "CREATE TRIGGER refuseSample BEFORE INSERT ON storageSample BEGIN SELECT RAISE(ABORT, 'full'); END")
        }
        let notifications = FakeNotifications()
        let readings = Readings([Self.reading(2), Self.reading(1.5, minutes: 5)])
        let model = Self.monitor(defaults, database: database, notifications: notifications, readings: readings)
        model.setEnabled(true)
        await model.setAlertsEnabled(true)
        #expect(await notifications.shown.count == 1)
        #expect(model.historyProblem != nil && model.isEnabled)
        await model.refresh()
        #expect(model.latest == Self.reading(1.5, minutes: 5) && model.readingProblem == nil)

        // Without a database at all, the monitor works and only the trend is missing.
        let defaultsWithout = MemoryPreferences()
        let without = Self.monitor(
            defaultsWithout, database: nil, notifications: notifications, readings: Readings([Self.reading(30)]))
        without.setEnabled(true)
        await without.refresh()
        #expect(without.latest == Self.reading(30) && without.historyProblem != nil && without.trend == nil)
    }

    @Test("Writes the database at most once an hour, and shows the change since the oldest reading")
    func hourlyAndTrend() async throws {
        let defaults = MemoryPreferences()
        let database = try AppDatabase.inMemory()
        let readings = Readings([Self.reading(40, minutes: 0)])
        let model = Self.monitor(defaults, database: database, notifications: FakeNotifications(), readings: readings)
        model.setEnabled(true)
        await model.refresh()
        #expect(model.samples.count == 1 && model.trend == nil)

        // From now on the database refuses writes: readings within the hour don't try.
        try await database.writer.write { db in
            try db.execute(
                sql: "CREATE TRIGGER refuseSample BEFORE INSERT ON storageSample BEGIN SELECT RAISE(ABORT, 'test'); END")
        }
        await readings.append(Self.reading(39, minutes: 5))
        await readings.append(Self.reading(38, minutes: 59))
        await model.refresh()
        await model.refresh()
        #expect(model.historyProblem == nil && model.samples.count == 1)

        // The next hour does, and says it couldn't.
        await readings.append(Self.reading(37, minutes: 61))
        await model.refresh()
        #expect(model.historyProblem != nil && model.samples.count == 1)
        #expect(model.trend == StorageTrend(since: Self.start, earlier: 40_000_000_000, now: 37_000_000_000))
        try await database.writer.write { db in try db.execute(sql: "DROP TRIGGER refuseSample") }
        await readings.append(Self.reading(42, minutes: 125))
        await model.refresh()
        #expect(model.historyProblem == nil && model.samples.count == 2)
        let trend = try #require(model.trend)
        #expect(StorageMenuView.describe(trend).hasPrefix("Up \(Self.gb(2)) since "))
        #expect(
            StorageMenuView.describe(StorageTrend(since: Self.start, earlier: 5, now: 5)).hasPrefix("No change since "))
    }

    @Test("Offers thresholds in decimal GB, and reads one it doesn't offer as the default")
    func thresholds() async throws {
        let defaults = MemoryPreferences()
        defaults.set(Int64(7 * 1_073_741_824), forKey: "storageMonitor.alertThresholdBytes")
        let make = {
            Self.monitor(
                defaults, database: nil, notifications: FakeNotifications(), readings: Readings([Self.reading(9)]))
        }
        let model = make()
        #expect(model.threshold == 10_000_000_000)
        model.setThreshold(5 * 1_073_741_824)
        #expect(model.threshold == 10_000_000_000)
        model.setThreshold(5_000_000_000)
        #expect(make().threshold == 5_000_000_000)
    }

    @Test("Closing the last window keeps Raker running only with the monitor on, and lets go of the scan")
    func lastWindowClosed() async throws {
        let defaults = MemoryPreferences()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("raker-menu-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("fixture.bin")
        let bytes = Data(repeating: 1, count: 20_000)
        try bytes.write(to: file)
        let database = try AppDatabase.inMemory()
        let monitor = Self.monitor(
            defaults, database: database, notifications: FakeNotifications(), readings: Readings([Self.reading(40)]))
        let app = AppModel(database: database, storageMonitor: monitor)
        app.scope = .folder(directory)
        app.startScan()
        try await waitUntil { app.phase == .finished && app.largePhase != .scanning }
        app.selection = .largest
        let report = try #require(app.report)
        app.largestSelection = [try #require(report.tree.children(of: report.tree.root).first)]
        app.toggleStaged(try #require(app.inspectedFinding))
        let staged = app.tray.items.map(\.id)
        #expect(staged.count == 1)

        #expect(!app.keepRunningInMenuBar())
        #expect(app.report != nil)
        monitor.setEnabled(true)
        #expect(app.keepRunningInMenuBar())
        #expect(app.report == nil && app.phase == .idle && app.largestSelection.isEmpty && app.inspectedFinding == nil)
        #expect(app.tray.items.map(\.id) == staged)
        #expect(try database.tray.all().map(\.id) == staged)
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test("A scan under way keeps its tree when the window closes")
    func scanUnderWay() async throws {
        let app = AppModel(database: try AppDatabase.inMemory())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("raker-menu-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(repeating: 2, count: 1_000).write(to: directory.appendingPathComponent("a.bin"))
        app.scope = .folder(directory)
        app.startScan()
        app.releaseIdleScanDetails()
        #expect(app.phase == .scanning)
        try await waitUntil { app.phase == .finished }
        #expect(app.report != nil)
    }
}
