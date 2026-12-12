import Foundation
import GRDB

/// Raker's database: cleanup history (with each time Raker emptied a Trash, and what root
/// operations did), the user's rules, the Tray, the index of saved scans and the storage monitor's
/// readings, in one SQLite file.
public final class AppDatabase: Sendable {
    let writer: any DatabaseWriter

    /// Opens a database on any GRDB writer and brings its schema up to date.
    public init(writer: any DatabaseWriter) throws {
        self.writer = writer
        try Self.migrator.migrate(writer)
    }

    /// The database in Raker's Application Support folder, created if needed.
    public static func open(at url: URL = AppPaths.database) throws -> AppDatabase {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.label = "Raker"
        // The app and the raker CLI can write at the same moment. A cleanup commits every item,
        // so wait for the other writer instead of stopping the cleanup with a busy error.
        configuration.busyMode = .timeout(5)
        return try AppDatabase(writer: DatabasePool(path: url.path, configuration: configuration))
    }

    /// A database that lives in memory, for tests and previews.
    public static func inMemory() throws -> AppDatabase {
        try AppDatabase(writer: DatabaseQueue())
    }

    /// The database at `url` as it is: read-only, and without bringing its schema up to date, for
    /// commands that change nothing, such as a dry run. What a newer schema adds may be missing.
    public static func openReadOnly(at url: URL) throws -> AppDatabase {
        var configuration = Configuration()
        configuration.label = "Raker (read-only)"
        configuration.readonly = true
        configuration.busyMode = .timeout(5)
        return AppDatabase(unmigrated: try DatabaseQueue(path: url.path, configuration: configuration))
    }

    private init(unmigrated writer: any DatabaseWriter) {
        self.writer = writer
    }

    public var journal: JournalStore { JournalStore(writer: writer) }
    public var userRules: UserRuleStore { UserRuleStore(writer: writer) }
    public var tray: TrayStore { TrayStore(writer: writer) }
    public var storageSamples: StorageSampleStore { StorageSampleStore(writer: writer) }

    /// Opens the saved-scan store whose files live in `directory`: `AppPaths.snapshots` for the
    /// database at `AppPaths.database`, and a folder of their own for any other database.
    /// Opening removes leftover files that this database's index doesn't list, so call it off
    /// the main thread.
    public func snapshots(directory: URL) -> SnapshotStore {
        let store = SnapshotStore(writer: writer, directory: directory)
        store.removeLeftovers()
        return store
    }

    /// Schema changes, in order. Never edit a registered migration; add a new one.
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1: cleanup history") { db in
            try db.create(table: "cleanup") { table in
                table.primaryKey("id", .text)
                table.column("startedAt", .datetime).notNull()
                table.column("finishedAt", .datetime).notNull()
                table.column("spaceBefore", .jsonText)
                table.column("spaceAfter", .jsonText)
            }
            try db.create(table: "cleanupItem") { table in
                table.primaryKey("id", .text)
                table.belongsTo("cleanup", onDelete: .cascade).notNull()
                table.column("position", .integer).notNull()
                table.column("findingId", .text).notNull()
                table.column("path", .text).notNull()
                table.column("destination", .jsonText).notNull()
                table.column("size", .jsonText).notNull()
                table.column("outcome", .jsonText).notNull()
                table.column("restoredAt", .datetime)
            }
        }
        migrator.registerMigration("v2: user rules") { db in
            try db.create(table: "userRule") { table in
                table.primaryKey("id", .text)
                table.column("path", .text).notNull()
                table.column("kind", .text).notNull()
                table.column("createdAt", .datetime).notNull()
                table.uniqueKey(["path", "kind"])
            }
        }
        migrator.registerMigration("v3: tray") { db in
            try db.create(table: "trayItem") { table in
                table.primaryKey("findingId", .text)
                table.column("position", .integer).notNull()
                table.column("source", .text).notNull()
                table.column("finding", .jsonText).notNull()
                table.column("stagedAt", .datetime).notNull()
            }
        }
        migrator.registerMigration("v4: identity of items in the Trash") { db in
            try db.alter(table: "cleanupItem") { table in
                table.add(column: "trashDevice", .integer)
                // The inode's bit pattern: SQLite integers are signed.
                table.add(column: "trashInode", .integer)
            }
        }
        migrator.registerMigration("v5: running cleanups") { db in
            try db.alter(table: "cleanup") { table in
                // Cleanups recorded before this column existed had finished.
                table.add(column: "isFinished", .boolean).notNull().defaults(to: true)
                table.add(column: "runnerPID", .integer)
                table.add(column: "runnerStartedAt", .integer)
            }
        }
        migrator.registerMigration("v6: saved scans") { db in
            // One row per saved scan, scalars only; the scan's items live in its file
            // (SnapshotStore). Sizes are bytes, times are milliseconds since 1970 in UTC.
            try db.create(table: "savedScan", options: [.strict]) { table in
                table.primaryKey("id", .text).check(sql: "length(id) = 36 AND id = upper(id)")
                table.column("rootPath", .text).notNull().check(sql: "substr(rootPath, 1, 1) = '/'")
                table.column("capturedAtMs", .integer).notNull().check(sql: "capturedAtMs >= 0")
                table.column("volumeId", .text)
                    .check(sql: "volumeId IS NULL OR (length(volumeId) = 36 AND volumeId = upper(volumeId))")
                table.column("requestedMinimumBytes", .integer).notNull().check(sql: "requestedMinimumBytes >= 0")
                table.column("minimumBytes", .integer).notNull().check(sql: "minimumBytes >= requestedMinimumBytes")
                table.column("scannedItemCount", .integer).notNull().check(sql: "scannedItemCount >= 1")
                table.column("retainedItemCount", .integer).notNull()
                    .check(sql: "retainedItemCount BETWEEN 1 AND scannedItemCount")
                table.column("rootLogicalBytes", .integer).notNull().check(sql: "rootLogicalBytes >= 0")
                table.column("rootAllocatedBytes", .integer).notNull().check(sql: "rootAllocatedBytes >= 0")
                table.column("rootReclaimableBytes", .integer)
                    .check(sql: "rootReclaimableBytes IS NULL OR rootReclaimableBytes >= 0")
                table.column("crossesMountPoints", .integer).notNull().check(sql: "crossesMountPoints IN (0, 1)")
                table.column("gapCount", .integer).notNull().check(sql: "gapCount >= 0")
                table.column("unmeasuredCount", .integer).notNull().check(sql: "unmeasuredCount >= 0")
            }
            try db.create(index: "savedScanByRoot", on: "savedScan", columns: ["rootPath", "capturedAtMs"])
        }
        migrator.registerMigration("v7: storage monitor") { db in
            // The storage monitor's readings of the home folder's volume, at most one per volume
            // and hour, kept for 7 days (StorageSampleStore). Sizes are bytes, times are
            // milliseconds since 1970 in UTC. The monitor's settings live in UserDefaults.
            try db.create(table: "storageSample", options: [.strict, .withoutRowID]) { table in
                table.column("volumeId", .text).notNull()
                    .check(sql: "length(volumeId) = 36 AND volumeId = upper(volumeId)")
                table.column("observedAtMs", .integer).notNull().check(sql: "observedAtMs >= 0")
                table.column("totalBytes", .integer).notNull().check(sql: "totalBytes > 0")
                table.column("freeBytes", .integer).notNull().check(sql: "freeBytes BETWEEN 0 AND totalBytes")
                table.column("availableBytes", .integer).notNull()
                    .check(sql: "availableBytes BETWEEN freeBytes AND totalBytes")
                table.primaryKey(["volumeId", "observedAtMs"])
            }
        }
        migrator.registerMigration("v8: saved-scan retention") { db in
            // How long saved scans are kept, as set in What Grew (SnapshotRetention): one row, or
            // none for the standard periods. The app and `raker snapshots capture` both apply it.
            try db.create(table: "savedScanRetention", options: [.strict]) { table in
                table.primaryKey("id", .integer).check(sql: "id = 1")
                table.column("everyScanDays", .integer).notNull().check(sql: "everyScanDays BETWEEN 0 AND 3650")
                table.column("dailyDays", .integer).notNull().check(sql: "dailyDays BETWEEN 0 AND 3650")
                table.column("weeklyMonths", .integer).notNull().check(sql: "weeklyMonths BETWEEN 0 AND 120")
            }
        }
        migrator.registerMigration("v9: emptied Trash and restores elsewhere") { db in
            // Each time Raker empties a Trash (TrashEmptier): saved before anything is deleted,
            // finished afterwards. Free space is observed on the Trash's volume before and after,
            // each reading whole or absent. Sizes are bytes, times are milliseconds since 1970 in UTC.
            try db.create(table: "trashEmptying", options: [.strict]) { table in
                table.primaryKey("id", .text).check(sql: "length(id) = 36 AND id = upper(id)")
                table.column("trashPath", .text).notNull().check(sql: "substr(trashPath, 1, 1) = '/'")
                table.column("isHomeTrash", .integer).notNull().check(sql: "isHomeTrash IN (0, 1)")
                table.column("startedAtMs", .integer).notNull().check(sql: "startedAtMs >= 0")
                table.column("finishedAtMs", .integer)
                    .check(sql: "finishedAtMs IS NULL OR finishedAtMs >= startedAtMs")
                for moment in ["Before", "After"] {
                    table.column("totalBytes\(moment)", .integer).check(sql: "totalBytes\(moment) > 0")
                    table.column("freeBytes\(moment)", .integer)
                        .check(sql: "freeBytes\(moment) BETWEEN 0 AND totalBytes\(moment)")
                    table.column("availableBytes\(moment)", .integer)
                        .check(sql: "availableBytes\(moment) BETWEEN freeBytes\(moment) AND totalBytes\(moment)")
                    table.check(sql: """
                        (totalBytes\(moment) IS NULL) = (freeBytes\(moment) IS NULL)
                        AND (freeBytes\(moment) IS NULL) = (availableBytes\(moment) IS NULL)
                        """)
                }
                table.column("removedItemCount", .integer).notNull().check(sql: "removedItemCount >= 0")
                table.column("removedBytes", .integer).notNull().check(sql: "removedBytes >= 0")
            }
            // A cleanup's item that went when Raker emptied the Trash holding it: its journal
            // entry has expired, and it can't be put back.
            try db.create(table: "emptiedTrashItem", options: [.strict]) { table in
                table.primaryKey("cleanupItemId", .text).references("cleanupItem", onDelete: .cascade)
                table.column("trashEmptyingId", .text).notNull().indexed().references("trashEmptying", onDelete: .cascade)
                table.column("expiredAtMs", .integer).notNull().check(sql: "expiredAtMs >= 0")
            }
            // Where an item was put back when that wasn't its original path: under another name,
            // or in a folder the person chose. `cleanupItem.restoredAt` says when.
            try db.create(table: "restoredElsewhere", options: [.strict]) { table in
                table.primaryKey("cleanupItemId", .text).references("cleanupItem", onDelete: .cascade)
                table.column("path", .text).notNull().check(sql: "substr(path, 1, 1) = '/'")
            }
        }
        migrator.registerMigration("v10: root actions") { db in
            // Root operations that remove nothing a cleanup lists (`sudo raker root …`): forgetting
            // a package receipt, booting out a launch daemon, flushing the DNS cache, reindexing
            // Spotlight. Each is saved before it runs, as interrupted, and finished afterwards.
            // Items root operations move to the Trash are a cleanup's items, as always. Times are
            // milliseconds since 1970 in UTC.
            try db.create(table: "rootAction", options: [.strict]) { table in
                table.primaryKey("id", .text).check(sql: "length(id) = 36 AND id = upper(id)")
                table.column("cleanupId", .text).indexed().references("cleanup", onDelete: .setNull)
                    .check(sql: "cleanupId IS NULL OR (length(cleanupId) = 36 AND cleanupId = upper(cleanupId))")
                table.column("operation", .text).notNull()
                    .check(sql: "operation IN ('forgetReceipt', 'bootoutDaemon', 'flushDNS', 'reindexSpotlight')")
                table.column("target", .text).check(sql: "target IS NULL OR length(target) BETWEEN 1 AND 1024")
                table.column("startedAtMs", .integer).notNull().indexed().check(sql: "startedAtMs >= 0")
                table.column("finishedAtMs", .integer).check(sql: "finishedAtMs IS NULL OR finishedAtMs >= startedAtMs")
                table.column("outcome", .text).notNull()
                    .check(sql: "outcome IN ('interrupted', 'done', 'skipped', 'failed')")
                table.column("detail", .text)
                // Only an action that never finished has no end.
                table.check(sql: "(outcome = 'interrupted') = (finishedAtMs IS NULL)")
            }
        }
        return migrator
    }
}
