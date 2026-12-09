import Foundation
import GRDB
import RakerModel
import Testing

@testable import Persistence

@Suite("Keeping saved scans")
struct SnapshotRetentionTests {
    /// Weeks start on Monday, in UTC, so days and weeks don't depend on the test machine.
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.firstWeekday = 2
        return calendar
    }()

    /// Sunday 6 December 2026, noon.
    static let now = date("2026-12-06T12:00:00Z")

    static func date(_ text: String) -> Date {
        try! Date(text, strategy: .iso8601)
    }

    static let volume = "6A3E2D10-0B4C-4F7E-9D1A-2B3C4D5E6F70"

    static func scan(_ time: String, root: String = "/Users/example/Downloads", volume: String? = volume)
        -> ScanSnapshotSummary
    {
        ScanSnapshotSummary(
            rootPath: root, capturedAt: date(time), volumeID: volume, minimumBytes: 10_000_000, scannedItemCount: 1,
            retainedItemCount: 1, rootSize: SizeEstimate(logical: 0, allocated: 0, reclaimable: nil))
    }

    @Test("Keeps every scan for a day, the newest of each day for 30 days and of each week for 6 months")
    func policy() {
        let kept = [
            Self.scan("2026-12-06T11:00:00Z"),  // the newest
            Self.scan("2026-12-06T07:00:00Z"),  // from the last day
            Self.scan("2026-12-05T10:00:00Z"),  // the newest of 5 December
            Self.scan("2026-11-26T18:00:00Z"),  // the newest of 26 November
            Self.scan("2026-10-27T12:00:00Z"),  // the newest of the week of 26 October
            Self.scan("2026-10-20T12:00:00Z"),  // the newest of the week before
        ]
        let expired = [
            Self.scan("2026-12-05T06:00:00Z"),  // 5 December has a newer scan
            Self.scan("2026-11-26T08:00:00Z"),  // so has 26 November
            Self.scan("2026-10-26T09:00:00Z"),  // and the week of 26 October
            Self.scan("2026-05-01T12:00:00Z"),  // older than 6 months
        ]
        let result = SnapshotRetention.standard.expired(kept + expired, now: Self.now, calendar: Self.calendar)
        #expect(result == Set(expired.map(\.id)))
    }

    @Test("Each folder and disk keeps its own scans, and its newest one however old")
    func series() {
        let onlyScan = Self.scan("2025-01-01T12:00:00Z", root: "/Users/example/Movies")
        let downloads = Self.scan("2026-11-26T18:00:00Z")
        // The same folder on another disk is thinned on its own, not against `downloads`.
        let otherDisk = [
            Self.scan("2026-11-26T20:00:00Z", volume: "11111111-2222-4333-8444-555555555555"),
            Self.scan("2026-11-26T09:00:00Z", volume: "11111111-2222-4333-8444-555555555555"),
        ]
        let unknownDisk = [
            Self.scan("2026-05-01T12:00:00Z", volume: nil), Self.scan("2026-04-01T12:00:00Z", volume: nil),
        ]
        let result = SnapshotRetention.standard.expired(
            [onlyScan, downloads] + otherDisk + unknownDisk, now: Self.now, calendar: Self.calendar)
        #expect(result == [otherDisk[1].id, unknownDisk[1].id])
    }

    @Test("The periods can be changed")
    func configurable() {
        let scans = [
            Self.scan("2026-12-06T11:00:00Z"), Self.scan("2026-12-06T10:00:00Z"), Self.scan("2026-12-01T10:00:00Z"),
        ]
        let keepNothingOld = SnapshotRetention(everyScanDays: 0, dailyDays: 0, weeklyMonths: 0)
        #expect(keepNothingOld.expired(scans, now: Self.now, calendar: Self.calendar) == [scans[1].id, scans[2].id])
        let keepAWeekOfEverything = SnapshotRetention(everyScanDays: 7)
        #expect(keepAWeekOfEverything.expired(scans, now: Self.now, calendar: Self.calendar).isEmpty)
    }

    @Test("The periods are kept in the database, checked there, and used when none are given")
    func stored() throws {
        let workspace = try SnapshotStoreTests.Workspace()
        defer { workspace.remove() }
        let store = workspace.store
        #expect(try store.retention() == .standard)
        let longer = SnapshotRetention(everyScanDays: 2, dailyDays: 90, weeklyMonths: 24)
        try store.setRetention(longer)
        #expect(try store.retention() == longer)
        // Out of range: the database refuses it and keeps what it had.
        #expect(throws: DatabaseError.self) { try store.setRetention(SnapshotRetention(everyScanDays: -1)) }
        #expect(try store.retention() == longer)

        let newestOfDay = SnapshotStoreTests.snapshot(items: 3, capturedAt: Self.date("2026-11-26T18:00:00Z"))
        let sameDay = SnapshotStoreTests.snapshot(items: 4, capturedAt: Self.date("2026-11-26T08:00:00Z"))
        for scan in [newestOfDay, sameDay] { try store.save(scan) }
        try store.setRetention(SnapshotRetention(everyScanDays: 14))
        #expect(try store.removeExpired(now: Self.now, calendar: Self.calendar) == 0)
        try store.setRetention(.standard)
        #expect(try store.removeExpired(now: Self.now, calendar: Self.calendar) == 1)
        #expect(try store.list().compactMap(\.summary) == [newestOfDay.summary])
    }

    @Test("Upgrading a v7 database on disk only adds the periods' table, and keeps the standard periods")
    func upgradesFromV7() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("raker-retention-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("raker.sqlite")
        let files = folder.appendingPathComponent("Snapshots")

        // A database as v7 left it, in WAL mode as the app keeps it, with a row in every table
        // the earlier versions made, a saved scan among them.
        let old = try DatabasePool(path: url.path)
        try AppDatabase.migrator.migrate(old, upTo: "v7: storage monitor")
        let scan = SnapshotStoreTests.snapshot(items: 3, capturedAt: Self.date("2026-01-10T09:00:00Z"))
        try SnapshotStore(writer: old, directory: files).save(scan)
        try old.write { db in
            try db.execute(
                sql: "INSERT INTO userRule VALUES (?, ?, ?, ?)",
                arguments: [UUID().uuidString, "/Users/example/Keep", "exclude", Date()])
            try db.execute(
                sql: "INSERT INTO cleanup (id, startedAt, finishedAt) VALUES (?, ?, ?)",
                arguments: [UUID().uuidString, Date(), Date()])
            try db.execute(
                sql: """
                    INSERT INTO trayItem (findingId, position, source, finding, stagedAt)
                    VALUES ('downloads:/Users/example/a.dmg', 1, 'downloads', '{}', '2026-01-01 00:00:00.000')
                    """)
            try db.execute(
                sql: """
                    INSERT INTO storageSample (volumeId, observedAtMs, totalBytes, freeBytes, availableBytes)
                    VALUES (?, 1767225600000, 1000, 100, 200)
                    """, arguments: [Self.volume])
        }
        func schema(_ db: Database) throws -> [Row] {
            try Row.fetchAll(db, sql: "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY name")
        }
        func counts(_ db: Database) throws -> [Int] {
            try ["savedScan", "userRule", "cleanup", "cleanupItem", "trayItem", "storageSample"].map { table in
                try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)") ?? -1
            }
        }
        let (schemaBefore, countsBefore) = try old.read { db in (try schema(db), try counts(db)) }
        #expect(countsBefore == [1, 1, 1, 0, 1, 1])
        try old.close()

        // Opened the way the app and the command line open it.
        let upgraded = try AppDatabase.open(at: url)
        try upgraded.writer.read { db in
            let applied = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
            // v8 ran after v7, and so did every later migration.
            #expect(applied == AppDatabase.migrator.migrations)
            #expect(applied.firstIndex(of: "v8: saved-scan retention") == applied.firstIndex(of: "v7: storage monitor").map { $0 + 1 })
            // Every table and index from before is exactly as it was, with its rows; the periods'
            // table is new, and empty. Later migrations' own tables are checked in their tests.
            let after = try schema(db)
            #expect(schemaBefore.allSatisfy(after.contains))
            #expect(after.contains { $0["name"] as String? == "savedScanRetention" })
            #expect(try counts(db) == countsBefore)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM savedScanRetention") == 0)
            #expect(try String.fetchOne(db, sql: "PRAGMA journal_mode") == "wal")
        }
        let store = upgraded.snapshots(directory: files)
        #expect(try store.list() == [.readable(scan.summary)])
        #expect(try store.load(scan.summary.id) == scan)
        // Nothing is stored yet, so the periods are the standard ones, as before the upgrade.
        #expect(try store.retention() == .standard)

        // Periods set now are there for the next process, which migrates nothing again.
        let week = SnapshotRetention(everyScanDays: 7)
        try store.setRetention(week)
        let reopened = try AppDatabase.open(at: url)
        #expect(try reopened.snapshots(directory: files).retention() == week)
        let migrations = try reopened.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM grdb_migrations")
        }
        #expect(migrations == AppDatabase.migrator.migrations.count)
    }

    @Test("Says the periods in words")
    func summary() {
        #expect(
            SnapshotRetention.standard.summary
                == "Raker keeps every saved scan from the last day, then the newest of each day for 30 days, then the "
                + "newest of each week for 6 months, and always the newest scan of each folder.")
        #expect(
            SnapshotRetention(everyScanDays: 3, dailyDays: 0, weeklyMonths: 1).summary
                == "Raker keeps every saved scan from the last 3 days, then the newest of each week for 1 month, and "
                + "always the newest scan of each folder.")
        #expect(
            SnapshotRetention(everyScanDays: 0, dailyDays: 0, weeklyMonths: 0).summary
                == "Raker keeps only the newest saved scan of each folder.")
    }

    @Test("The store removes expired scans and their files, and leaves unreadable records and protected scans alone")
    func store() throws {
        let workspace = try SnapshotStoreTests.Workspace()
        defer { workspace.remove() }
        let store = workspace.store
        let recent = SnapshotStoreTests.snapshot(capturedAt: Self.date("2026-12-06T11:00:00Z"))
        let newestOfDay = SnapshotStoreTests.snapshot(items: 3, capturedAt: Self.date("2026-11-26T18:00:00Z"))
        let sameDay = SnapshotStoreTests.snapshot(items: 4, capturedAt: Self.date("2026-11-26T08:00:00Z"))
        let old = SnapshotStoreTests.snapshot(items: 5, capturedAt: Self.date("2026-05-01T12:00:00Z"))
        for scan in [recent, newestOfDay, sameDay, old] { try store.save(scan) }
        let unreadable = UUID().uuidString
        try workspace.database.writer.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA ignore_check_constraints = ON")
            try db.execute(
                sql: """
                    INSERT INTO savedScan (id, rootPath, capturedAtMs, volumeId, requestedMinimumBytes, minimumBytes,
                        scannedItemCount, retainedItemCount, rootLogicalBytes, rootAllocatedBytes, rootReclaimableBytes,
                        crossesMountPoints, gapCount, unmeasuredCount)
                    VALUES (?, '/Users/example/Downloads', 0, NULL, 1, 1, -3, 1, 0, 0, NULL, 0, 0, 0)
                    """, arguments: [unreadable])
            try db.execute(sql: "PRAGMA ignore_check_constraints = OFF")
        }

        #expect(try store.removeExpired(now: Self.now, calendar: Self.calendar, keeping: [old.summary.id]) == 1)
        #expect(!FileManager.default.fileExists(atPath: store.fileURL(for: sameDay.summary).path))
        #expect(throws: SnapshotError.unknownID) { try store.load(sameDay.summary.id) }
        #expect(try store.load(old.summary.id) == old)

        #expect(try store.removeExpired(now: Self.now, calendar: Self.calendar) == 1)
        #expect(!FileManager.default.fileExists(atPath: store.fileURL(for: old.summary).path))
        let listed = try store.list()
        #expect(listed.compactMap(\.summary) == [recent.summary, newestOfDay.summary])
        #expect(listed.contains { $0.id == unreadable && $0.summary == nil })
        #expect(try store.removeExpired(now: Self.now, calendar: Self.calendar) == 0)
    }
}
