import Foundation
import GRDB
import RakerModel

/// The storage monitor's readings, for the menu bar's trend: at most one per volume and hour,
/// kept for 7 days, in the `storageSample` table. Sizes are bytes and times are milliseconds
/// since 1970 in UTC, each in its own column. The monitor's settings are preferences, kept in
/// UserDefaults rather than here.
public struct StorageSampleStore: Sendable {
    let writer: any DatabaseWriter

    /// How long a sample is kept.
    public static let retention: TimeInterval = 7 * 86_400
    private static let millisecondsPerHour: Int64 = 3_600_000

    /// Keeps `sample` unless its volume already has one from the same hour, and removes the
    /// samples more than 7 days older than it, and any dated after it, which a clock that has
    /// since been set back left behind. Returns the samples of its volume, oldest first.
    @discardableResult
    public func record(_ sample: StorageSample) throws -> [StorageSample] {
        let row = try SampleRow(sample)
        let cutoff = row.observedAtMs - Int64(Self.retention * 1_000)
        return try writer.write { db in
            try db.execute(
                sql: "DELETE FROM storageSample WHERE observedAtMs < ? OR observedAtMs > ?",
                arguments: [cutoff, row.observedAtMs])
            let newest = try Int64.fetchOne(
                db, sql: "SELECT max(observedAtMs) FROM storageSample WHERE volumeId = ?", arguments: [row.volumeID])
            if newest.map({ $0 / Self.millisecondsPerHour }) != row.observedAtMs / Self.millisecondsPerHour {
                try row.insert(db)
            }
            return try Self.samples(db, volumeID: row.volumeID)
        }
    }

    /// The samples of one volume, oldest first.
    public func samples(volumeID: String) throws -> [StorageSample] {
        try writer.read { db in try Self.samples(db, volumeID: volumeID) }
    }

    private static func samples(_ db: Database, volumeID: String) throws -> [StorageSample] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT observedAtMs, totalBytes, freeBytes, availableBytes FROM storageSample
                WHERE volumeId = ? ORDER BY observedAtMs
                """,
            arguments: [volumeID]
        ).compactMap { row in
            // The table's types and CHECK constraints rule these out; asking for a
            // DatabaseValue never fails, so even a damaged row can't crash the read.
            func integer(_ column: String) -> Int64? { Int64.fromDatabaseValue(row[column] as DatabaseValue) }
            guard let milliseconds = integer("observedAtMs"), milliseconds >= 0,
                  let total = integer("totalBytes").flatMap(UInt64.init(exactly:)),
                  let free = integer("freeBytes").flatMap(UInt64.init(exactly:)),
                  let available = integer("availableBytes").flatMap(UInt64.init(exactly:))
            else { return nil }
            return StorageSample(
                volumeID: volumeID, observedAt: Date(timeIntervalSince1970: Double(milliseconds) / 1_000),
                space: VolumeSpace(total: total, free: free, availableIncludingPurgeable: available))
        }
    }
}

/// One `storageSample` row.
private struct SampleRow {
    let volumeID: String
    let observedAtMs: Int64
    let total: Int64
    let free: Int64
    let available: Int64

    /// Throws for a sample the table can't hold: a time before 1970 or a size beyond SQLite's
    /// signed 64-bit integers. The table's CHECK constraints refuse the rest.
    init(_ sample: StorageSample) throws {
        guard let milliseconds = Int64(exactly: (sample.observedAt.timeIntervalSince1970 * 1_000).rounded(.down)),
              milliseconds >= 0,
              let total = Int64(exactly: sample.space.total),
              let free = Int64(exactly: sample.space.free),
              let available = Int64(exactly: sample.space.availableIncludingPurgeable)
        else { throw StorageMonitorError.incompleteReading }
        volumeID = sample.volumeID
        observedAtMs = milliseconds
        self.total = total
        self.free = free
        self.available = available
    }

    func insert(_ db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO storageSample (volumeId, observedAtMs, totalBytes, freeBytes, availableBytes)
                VALUES (?, ?, ?, ?, ?)
                """,
            arguments: [volumeID, observedAtMs, total, free, available])
    }
}
