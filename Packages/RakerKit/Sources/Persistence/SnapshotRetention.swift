import Foundation
import GRDB
import RakerModel

/// Which saved scans stay as they age (architecture §6.4): every scan from the last day, then
/// the newest scan of each day for 30 days, then the newest of each week for 6 months. The
/// newest scan of each folder always stays, however old, so a new scan has something to be
/// compared with. Scans are thinned per folder, disk and setting, the way they're compared:
/// many scans of one folder never push out the scans of another. Ages go by when a scan
/// finished, not by when it was saved. What Grew can change the periods; the database keeps them.
public struct SnapshotRetention: Sendable, Hashable {
    /// How many days every saved scan stays.
    public var everyScanDays: Int
    /// How many days the newest scan of each day stays.
    public var dailyDays: Int
    /// How many months the newest scan of each week stays.
    public var weeklyMonths: Int

    public init(everyScanDays: Int = 1, dailyDays: Int = 30, weeklyMonths: Int = 6) {
        self.everyScanDays = everyScanDays
        self.dailyDays = dailyDays
        self.weeklyMonths = weeklyMonths
    }

    public static let standard = SnapshotRetention()

    /// The periods the database accepts: up to 10 years of days, and of months.
    public static let days = 0...3_650
    public static let months = 0...120

    /// Whether every period is one the database accepts.
    public var isValid: Bool {
        Self.days.contains(everyScanDays) && Self.days.contains(dailyDays) && Self.months.contains(weeklyMonths)
    }

    /// The periods in words, as What Grew and the command line say them.
    public var summary: String {
        func count(_ value: Int, _ unit: String) -> String { value == 1 ? "1 \(unit)" : "\(value) \(unit)s" }
        var tiers: [String] = []
        if everyScanDays > 0 {
            tiers.append("every saved scan from the last " + (everyScanDays == 1 ? "day" : count(everyScanDays, "day")))
        }
        if dailyDays > 0 { tiers.append("the newest of each day for \(count(dailyDays, "day"))") }
        if weeklyMonths > 0 { tiers.append("the newest of each week for \(count(weeklyMonths, "month"))") }
        guard !tiers.isEmpty else { return "Raker keeps only the newest saved scan of each folder." }
        return "Raker keeps \(tiers.joined(separator: ", then ")), and always the newest scan of each folder."
    }

    /// The saved scans this policy no longer keeps at `now`, with days and weeks as `calendar`
    /// counts them.
    public func expired(_ scans: [ScanSnapshotSummary], now: Date, calendar: Calendar = .current) -> Set<UUID> {
        guard let everyScan = calendar.date(byAdding: .day, value: -everyScanDays, to: now),
            let daily = calendar.date(byAdding: .day, value: -dailyDays, to: now),
            let weekly = calendar.date(byAdding: .month, value: -weeklyMonths, to: now)
        else { return [] }
        var expired = Set<UUID>()
        for series in Dictionary(grouping: scans, by: Series.init).values {
            let newestFirst = series.sorted {
                $0.capturedAt != $1.capturedAt ? $0.capturedAt > $1.capturedAt : $0.id.uuidString > $1.id.uuidString
            }
            // The newest scan claims its day and week; older scans of the same day or week go.
            var days = Set<Date>()
            var weeks = Set<Date>()
            for (position, scan) in newestFirst.enumerated() {
                let time = scan.capturedAt
                let day = calendar.startOfDay(for: time)
                let week = calendar.dateInterval(of: .weekOfYear, for: time)?.start ?? day
                let keep: Bool
                if position == 0 || time >= everyScan {
                    keep = true
                } else if time >= daily {
                    keep = !days.contains(day)
                } else if time >= weekly {
                    keep = !weeks.contains(week)
                } else {
                    keep = false
                }
                if keep {
                    days.insert(day)
                    weeks.insert(week)
                } else {
                    expired.insert(scan.id)
                }
            }
        }
        return expired
    }

    /// Scans that can be compared with each other: the same folder, disk and setting.
    private struct Series: Hashable {
        let rootPath: String
        let volumeID: String?
        let crossesMountPoints: Bool

        init(_ scan: ScanSnapshotSummary) {
            rootPath = scan.rootPath
            volumeID = scan.volumeID
            crossesMountPoints = scan.crossesMountPoints
        }
    }
}

extension SnapshotStore {
    /// The periods saved scans are kept for: the ones set in What Grew, or the standard ones.
    public func retention() throws -> SnapshotRetention {
        try writer.read(Self.storedRetention)
    }

    /// Keeps saved scans for `retention`'s periods from now on, in the app and on the command
    /// line alike. It removes nothing itself: `removeExpired` does.
    public func setRetention(_ retention: SnapshotRetention) throws {
        try writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO savedScanRetention (id, everyScanDays, dailyDays, weeklyMonths) VALUES (1, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET everyScanDays = excluded.everyScanDays,
                        dailyDays = excluded.dailyDays, weeklyMonths = excluded.weeklyMonths
                    """,
                arguments: [retention.everyScanDays, retention.dailyDays, retention.weeklyMonths])
        }
    }

    /// The stored periods; the standard ones when none are stored or a value can't be read.
    static func storedRetention(_ db: Database) throws -> SnapshotRetention {
        guard
            let row = try Row.fetchOne(
                db, sql: "SELECT everyScanDays, dailyDays, weeklyMonths FROM savedScanRetention WHERE id = 1")
        else { return .standard }
        let values = (0..<3).map { Int.fromDatabaseValue(row[$0] as DatabaseValue) }
        guard let every = values[0], let daily = values[1], let weekly = values[2] else { return .standard }
        let retention = SnapshotRetention(everyScanDays: every, dailyDays: daily, weeklyMonths: weekly)
        return retention.isValid ? retention : .standard
    }

    /// Removes the saved scans that `retention` no longer keeps, except those in `keeping`:
    /// their rows in one transaction, then their files. Without `retention`, the stored periods
    /// apply. A row this version can't read stays until it's removed by hand. Returns how many
    /// saved scans were removed.
    @discardableResult
    public func removeExpired(
        by retention: SnapshotRetention? = nil, now: Date = Date(), calendar: Calendar = .current,
        keeping: Set<UUID> = []
    ) throws -> Int {
        let removed: [String] = try writer.write { db in
            let retention = try retention ?? Self.storedRetention(db)
            let scans = try Row.fetchAll(db, sql: "SELECT * FROM savedScan").compactMap(SavedScanRow.summary(from:))
            let ids = retention.expired(scans, now: now, calendar: calendar).subtracting(keeping).map(\.uuidString)
            for id in ids {
                try db.execute(sql: "DELETE FROM savedScan WHERE id = ?", arguments: [id])
            }
            return ids
        }
        // A file that can't be removed now is a leftover the next opening of the store removes.
        for id in removed { removeFile(of: id) }
        return removed.count
    }
}
