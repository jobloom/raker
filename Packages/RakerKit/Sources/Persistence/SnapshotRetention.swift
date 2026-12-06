import Foundation
import GRDB
import RakerModel

/// Which saved scans stay as they age (architecture §6.4): every scan from the last day, then
/// the newest scan of each day for 30 days, then the newest of each week for 6 months. The
/// newest scan of each folder always stays, however old, so a new scan has something to be
/// compared with. Scans are thinned per folder, disk and setting, the way they're compared:
/// many scans of one folder never push out the scans of another. Ages go by when a scan
/// finished, not by when it was saved.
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
    /// Removes the saved scans that `retention` no longer keeps, except those in `keeping`:
    /// their rows in one transaction, then their files. A row this version can't read stays
    /// until it's removed by hand. Returns how many saved scans were removed.
    @discardableResult
    public func removeExpired(
        by retention: SnapshotRetention = .standard, now: Date = Date(), calendar: Calendar = .current,
        keeping: Set<UUID> = []
    ) throws -> Int {
        let removed: [String] = try writer.write { db in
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
