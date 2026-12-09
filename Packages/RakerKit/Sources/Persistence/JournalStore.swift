import Foundation
import GRDB
import RakerModel
import Synchronization

public protocol CleanupJournaling: Sendable {
    /// Saves a cleanup's intent before anything is removed. It counts as running until `finish`.
    func save(_ receipt: CleanupReceipt) throws
    /// Commits one item's result.
    func record(_ item: ExecutedItem, cleanupID: UUID, position: Int) throws
    /// Marks the cleanup finished and saves its totals. Items keep what `record` committed.
    func finish(_ receipt: CleanupReceipt) throws
}

/// What emptying a Trash needs from the journal: whether a cleanup is running, which entries
/// the emptied items take with them, and a record of the emptying itself, saved before anything
/// is deleted and finished afterwards. Tests use fakes that fail.
public protocol TrashJournaling: Sendable {
    /// Cleanups running now, in this or another Raker process.
    func runningCleanups() throws -> [UUID]
    /// Items cleanups moved to the Trash that haven't been put back or emptied since.
    func itemsInTrash() throws -> [JournaledTrashItem]
    /// Saves an emptying before anything is deleted.
    func beginTrashEmptying(_ emptying: TrashEmptying) throws
    /// Marks items as gone with the emptied Trash: their entries expire, and they can't be put
    /// back. Items put back meanwhile stay put back.
    func markEmptied(itemIDs: [UUID], by emptyingID: UUID, at date: Date) throws
    /// Saves how an emptying ended: when, the free space after, and what it removed.
    func finishTrashEmptying(_ emptying: TrashEmptying) throws
}

/// An item a cleanup moved to the Trash, as the journal recorded it.
public struct JournaledTrashItem: Sendable, Hashable {
    public var cleanupID: UUID
    public var itemID: UUID
    /// Where the move to the Trash put it.
    public var trashPath: String
    /// Its device and inode in the Trash; nil for cleanups recorded before Raker kept them.
    public var trashedIdentity: ItemIdentity?

    public init(cleanupID: UUID, itemID: UUID, trashPath: String, trashedIdentity: ItemIdentity?) {
        self.cleanupID = cleanupID
        self.itemID = itemID
        self.trashPath = trashPath
        self.trashedIdentity = trashedIdentity
    }
}

/// The history of cleanups: what was removed, where it went, and what was put back.
public struct JournalStore: CleanupJournaling, TrashJournaling {
    let writer: any DatabaseWriter

    /// The journal in Raker's database, created if needed.
    public static func open(at url: URL = AppPaths.database) throws -> JournalStore {
        try AppDatabase.open(at: url).journal
    }

    /// A journal that lives in memory, for tests and previews.
    public static func inMemory() throws -> JournalStore {
        try AppDatabase.inMemory().journal
    }

    public func save(_ receipt: CleanupReceipt) throws {
        try writer.write { db in
            try CleanupRow(receipt, runner: .current).insert(db)
            for (position, item) in receipt.items.enumerated() {
                try CleanupItemRow(item, cleanupID: receipt.id, position: position).insert(db)
            }
        }
        Self.runningHere.withLock { _ = $0.insert(receipt.id) }
    }

    /// Commits an item's result before the executor starts the next item.
    public func record(_ item: ExecutedItem, cleanupID: UUID, position: Int) throws {
        try writer.write { db in
            try CleanupItemRow(item, cleanupID: cleanupID, position: position).update(db)
        }
    }

    /// Updates only the cleanup itself: rewriting its items could undo a restore made meanwhile.
    public func finish(_ receipt: CleanupReceipt) throws {
        defer { Self.runningHere.withLock { _ = $0.remove(receipt.id) } }
        try writer.write { db in
            try CleanupRow(receipt, runner: nil).update(db)
        }
    }

    /// Cleanups this process saved and hasn't finished.
    private static let runningHere = Mutex(Set<UUID>())

    /// Recent receipts, newest first.
    public func receipts(limit: Int = 50) throws -> [CleanupReceipt] {
        try writer.read { db in
            let cleanups = try CleanupRow.order(Column("startedAt").desc).limit(limit).fetchAll(db)
            return try cleanups.map { try Self.receipt(for: $0, in: db) }
        }
    }

    public func receipt(id: UUID) throws -> CleanupReceipt? {
        try writer.read { db in
            try CleanupRow.fetchOne(db, key: id.uuidString).map { try Self.receipt(for: $0, in: db) }
        }
    }

    /// Records that an item was put back from the Trash.
    /// - Parameter path: Where it went, when that wasn't its original path.
    public func markRestored(itemID: UUID, at date: Date, to path: String? = nil) throws {
        try writer.write { db in
            try db.execute(
                sql: "UPDATE cleanupItem SET restoredAt = ? WHERE id = ?",
                arguments: [date, itemID.uuidString]
            )
            guard let path, db.changesCount > 0 else { return }
            try db.execute(
                sql: """
                    INSERT INTO restoredElsewhere (cleanupItemId, path) VALUES (?, ?)
                    ON CONFLICT (cleanupItemId) DO UPDATE SET path = excluded.path
                    """,
                arguments: [itemID.uuidString, path]
            )
        }
    }

    // MARK: Emptying the Trash

    /// Cleanups that are running now: unfinished, and their process is still working on them.
    public func runningCleanups() throws -> [UUID] {
        try writer.read { db in
            try CleanupRow.filter(Column("isFinished") == false).fetchAll(db)
                .filter { Self.state(of: $0) == .running }
                .map(\.id)
        }
    }

    public func itemsInTrash() throws -> [JournaledTrashItem] {
        try writer.read { db in
            let rows = try CleanupItemRow.fetchAll(
                db,
                sql: """
                    SELECT * FROM cleanupItem WHERE restoredAt IS NULL
                    AND NOT EXISTS (SELECT 1 FROM emptiedTrashItem WHERE emptiedTrashItem.cleanupItemId = cleanupItem.id)
                    """
            )
            return rows.compactMap { row in
                guard case .movedToTrash(let trashPath) = row.outcome else { return nil }
                return JournaledTrashItem(cleanupID: row.cleanupId, itemID: row.id, trashPath: trashPath,
                                          trashedIdentity: row.item.trashedIdentity)
            }
        }
    }

    public func beginTrashEmptying(_ emptying: TrashEmptying) throws {
        let row = try TrashEmptyingRow(emptying)
        try writer.write { db in try row.insert(db) }
    }

    public func markEmptied(itemIDs: [UUID], by emptyingID: UUID, at date: Date) throws {
        guard !itemIDs.isEmpty else { return }
        let milliseconds = try TrashEmptyingRow.milliseconds(date)
        try writer.write { db in
            for itemID in itemIDs {
                try db.execute(
                    sql: """
                        INSERT INTO emptiedTrashItem (cleanupItemId, trashEmptyingId, expiredAtMs)
                        SELECT id, ?, ? FROM cleanupItem WHERE id = ? AND restoredAt IS NULL
                        ON CONFLICT (cleanupItemId) DO NOTHING
                        """,
                    arguments: [emptyingID.uuidString, milliseconds, itemID.uuidString]
                )
            }
        }
    }

    public func finishTrashEmptying(_ emptying: TrashEmptying) throws {
        let row = try TrashEmptyingRow(emptying)
        try writer.write { db in try row.finish(db) }
    }

    /// The times Raker emptied a Trash, newest first.
    public func trashEmptyings(limit: Int = 50) throws -> [TrashEmptying] {
        try writer.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM trashEmptying ORDER BY startedAtMs DESC LIMIT ?", arguments: [limit])
                .compactMap(TrashEmptyingRow.emptying(from:))
        }
    }

    private static func receipt(for cleanup: CleanupRow, in db: Database) throws -> CleanupReceipt {
        let key = cleanup.id.uuidString
        let items = try CleanupItemRow
            .filter(Column("cleanupId") == key)
            .order(Column("position"))
            .fetchAll(db)
        // Asking for a DatabaseValue never fails, so even a damaged row can't break the read.
        var expired: [String: Date] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT x.cleanupItemId, x.expiredAtMs FROM emptiedTrashItem x
            JOIN cleanupItem i ON i.id = x.cleanupItemId WHERE i.cleanupId = ?
            """, arguments: [key]) {
            guard let id = String.fromDatabaseValue(row["cleanupItemId"] as DatabaseValue),
                  let milliseconds = Int64.fromDatabaseValue(row["expiredAtMs"] as DatabaseValue)
            else { continue }
            expired[id] = TrashEmptyingRow.date(milliseconds)
        }
        var elsewhere: [String: String] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT r.cleanupItemId, r.path FROM restoredElsewhere r
            JOIN cleanupItem i ON i.id = r.cleanupItemId WHERE i.cleanupId = ?
            """, arguments: [key]) {
            guard let id = String.fromDatabaseValue(row["cleanupItemId"] as DatabaseValue),
                  let path = String.fromDatabaseValue(row["path"] as DatabaseValue)
            else { continue }
            elsewhere[id] = path
        }
        // The second reading: the last emptying of the home folder's Trash that took any of
        // this cleanup's items. Other volumes' readings would compare different disks.
        let emptied = try Row.fetchOne(db, sql: """
            SELECT e.* FROM trashEmptying e
            WHERE e.isHomeTrash = 1 AND e.finishedAtMs IS NOT NULL AND e.freeBytesAfter IS NOT NULL
            AND EXISTS (SELECT 1 FROM emptiedTrashItem x JOIN cleanupItem i ON i.id = x.cleanupItemId
                        WHERE x.trashEmptyingId = e.id AND i.cleanupId = ?)
            ORDER BY e.finishedAtMs DESC LIMIT 1
            """, arguments: [key]).flatMap(TrashEmptyingRow.emptying(from:))
        return CleanupReceipt(
            id: cleanup.id,
            startedAt: cleanup.startedAt,
            finishedAt: cleanup.finishedAt,
            items: items.map { row in
                var item = row.item
                let id = row.id.uuidString
                item.expiredAt = expired[id]
                item.restoredPath = item.restoredAt == nil ? nil : elsewhere[id]
                return item
            },
            spaceBefore: cleanup.spaceBefore,
            spaceAfter: cleanup.spaceAfter,
            state: state(of: cleanup),
            spaceAfterEmptyingTrash: emptied?.spaceAfter,
            trashEmptiedAt: emptied?.finishedAt
        )
    }

    /// A cleanup that isn't finished is running while the process that saved it is still alive
    /// and still working on it; otherwise it was interrupted.
    private static func state(of cleanup: CleanupRow) -> CleanupReceipt.State {
        if cleanup.isFinished { return .finished }
        if runningHere.withLock({ $0.contains(cleanup.id) }) { return .running }
        guard let pid = cleanup.runnerPID, let startedAt = cleanup.runnerStartedAt else { return .interrupted }
        let runner = ProcessStamp(pid: pid, startedAt: startedAt)
        // This process would have it in `runningHere`; another one must still be the same process.
        if runner == ProcessStamp.current { return .interrupted }
        return ProcessStamp.of(pid) == runner ? .running : .interrupted
    }
}

// MARK: - Rows

/// IDs are stored as text and nested values (sizes, destinations, outcomes) as JSON, so the
/// database stays readable with any SQLite tool.
private struct CleanupRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "cleanup"
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .uppercaseString
    }

    var id: UUID
    var startedAt: Date
    var finishedAt: Date
    var spaceBefore: VolumeSpace?
    var spaceAfter: VolumeSpace?
    var isFinished: Bool
    /// The process running an unfinished cleanup, so other processes can tell it from one
    /// that was interrupted.
    var runnerPID: Int32?
    var runnerStartedAt: Int64?

    /// - Parameter runner: The process starting the cleanup, or nil when it has finished.
    init(_ receipt: CleanupReceipt, runner: ProcessStamp?) {
        id = receipt.id
        startedAt = receipt.startedAt
        finishedAt = receipt.finishedAt
        spaceBefore = receipt.spaceBefore
        spaceAfter = receipt.spaceAfter
        isFinished = runner == nil
        runnerPID = runner?.pid
        runnerStartedAt = runner?.startedAt
    }
}

private struct CleanupItemRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "cleanupItem"
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .uppercaseString
    }

    var id: UUID
    var cleanupId: UUID
    var position: Int
    var findingId: String
    var path: String
    var destination: Destination
    var size: SizeEstimate
    var outcome: ItemOutcome
    var restoredAt: Date?
    var trashDevice: Int32?
    var trashInode: Int64?

    init(_ item: ExecutedItem, cleanupID: UUID, position: Int) {
        id = item.id
        cleanupId = cleanupID
        self.position = position
        findingId = item.findingID
        path = item.path
        destination = item.destination
        size = item.size
        outcome = item.outcome
        restoredAt = item.restoredAt
        trashDevice = item.trashedIdentity?.device
        trashInode = item.trashedIdentity.map { Int64(bitPattern: $0.inode) }
    }

    var item: ExecutedItem {
        var trashed: ItemIdentity?
        if let trashDevice, let trashInode {
            trashed = ItemIdentity(device: trashDevice, inode: UInt64(bitPattern: trashInode))
        }
        return ExecutedItem(id: id, findingID: findingId, path: path, destination: destination, size: size,
                            outcome: outcome, trashedIdentity: trashed, restoredAt: restoredAt)
    }
}

/// One `trashEmptying` row: times in milliseconds since 1970, and each free-space reading in
/// three columns, whole or absent. Sizes beyond SQLite's signed 64-bit integers are clamped.
private struct TrashEmptyingRow {
    struct Space {
        var total: Int64
        var free: Int64
        var available: Int64

        /// Nil for a reading with no capacity, which can't be a real one. Free and available
        /// space are kept within the capacity, as the table requires.
        init?(_ space: VolumeSpace?) {
            guard let space, space.total > 0 else { return nil }
            total = Int64(clamping: space.total)
            free = min(Int64(clamping: space.free), total)
            available = min(max(Int64(clamping: space.availableIncludingPurgeable), free), total)
        }

        var volumeSpace: VolumeSpace {
            VolumeSpace(total: UInt64(total), free: UInt64(free), availableIncludingPurgeable: UInt64(available))
        }
    }

    private struct DateBefore1970: Error {}

    let id: String
    let trashPath: String
    let isHomeTrash: Bool
    let startedAtMs: Int64
    let finishedAtMs: Int64?
    let before: Space?
    let after: Space?
    let removedItemCount: Int64
    let removedBytes: Int64

    init(_ emptying: TrashEmptying) throws {
        id = emptying.id.uuidString
        trashPath = emptying.trashPath
        isHomeTrash = emptying.isHomeTrash
        let started = try Self.milliseconds(emptying.startedAt)
        startedAtMs = started
        // A clock set back while emptying still finishes it, at the time it started.
        finishedAtMs = try emptying.finishedAt.map { max(try Self.milliseconds($0), started) }
        before = Space(emptying.spaceBefore)
        after = Space(emptying.spaceAfter)
        removedItemCount = Int64(max(0, emptying.removedItemCount))
        removedBytes = Int64(clamping: emptying.removedBytes)
    }

    static func milliseconds(_ date: Date) throws -> Int64 {
        guard let milliseconds = Int64(exactly: (date.timeIntervalSince1970 * 1_000).rounded(.down)), milliseconds >= 0
        else { throw DateBefore1970() }
        return milliseconds
    }

    static func date(_ milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
    }

    func insert(_ db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO trashEmptying (id, trashPath, isHomeTrash, startedAtMs, finishedAtMs,
                    totalBytesBefore, freeBytesBefore, availableBytesBefore,
                    totalBytesAfter, freeBytesAfter, availableBytesAfter, removedItemCount, removedBytes)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [id, trashPath, isHomeTrash ? 1 : 0, startedAtMs, finishedAtMs,
                        before?.total, before?.free, before?.available,
                        after?.total, after?.free, after?.available, removedItemCount, removedBytes]
        )
    }

    /// Saves the end: only the columns an emptying fills in when it finishes.
    func finish(_ db: Database) throws {
        try db.execute(
            sql: """
                UPDATE trashEmptying SET finishedAtMs = ?, totalBytesAfter = ?, freeBytesAfter = ?,
                    availableBytesAfter = ?, removedItemCount = ?, removedBytes = ?
                WHERE id = ?
                """,
            arguments: [finishedAtMs, after?.total, after?.free, after?.available, removedItemCount, removedBytes, id]
        )
    }

    /// The emptying a row holds, or nil for a row the table's constraints should have refused.
    static func emptying(from row: Row) -> TrashEmptying? {
        func integer(_ column: String) -> Int64? { Int64.fromDatabaseValue(row[column] as DatabaseValue) }
        func space(_ moment: String) -> VolumeSpace? {
            guard let total = integer("totalBytes\(moment)"), let free = integer("freeBytes\(moment)"),
                  let available = integer("availableBytes\(moment)"), total > 0, free >= 0, available >= 0
            else { return nil }
            return VolumeSpace(total: UInt64(total), free: UInt64(free), availableIncludingPurgeable: UInt64(available))
        }
        guard let id = String.fromDatabaseValue(row["id"] as DatabaseValue).flatMap(UUID.init(uuidString:)),
              let trashPath = String.fromDatabaseValue(row["trashPath"] as DatabaseValue),
              let startedAt = integer("startedAtMs"),
              let count = integer("removedItemCount"), let bytes = integer("removedBytes"), count >= 0, bytes >= 0
        else { return nil }
        return TrashEmptying(
            id: id, trashPath: trashPath, isHomeTrash: integer("isHomeTrash") == 1, startedAt: date(startedAt),
            finishedAt: integer("finishedAtMs").map(date), spaceBefore: space("Before"), spaceAfter: space("After"),
            removedItemCount: Int(count), removedBytes: UInt64(bytes))
    }
}
