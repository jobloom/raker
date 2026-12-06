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

/// The history of cleanups: what was removed, where it went, and what was put back.
public struct JournalStore: CleanupJournaling {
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
    public func markRestored(itemID: UUID, at date: Date) throws {
        try writer.write { db in
            try db.execute(
                sql: "UPDATE cleanupItem SET restoredAt = ? WHERE id = ?",
                arguments: [date, itemID.uuidString]
            )
        }
    }

    private static func receipt(for cleanup: CleanupRow, in db: Database) throws -> CleanupReceipt {
        let items = try CleanupItemRow
            .filter(Column("cleanupId") == cleanup.id.uuidString)
            .order(Column("position"))
            .fetchAll(db)
        return CleanupReceipt(
            id: cleanup.id,
            startedAt: cleanup.startedAt,
            finishedAt: cleanup.finishedAt,
            items: items.map(\.item),
            spaceBefore: cleanup.spaceBefore,
            spaceAfter: cleanup.spaceAfter,
            state: state(of: cleanup)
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
