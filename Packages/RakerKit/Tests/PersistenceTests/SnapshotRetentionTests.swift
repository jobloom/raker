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
