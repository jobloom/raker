import Foundation
import GRDB
import RakerModel
import Testing
@testable import Persistence

private func sampleReceipt(startedAt: Date, trashPath: String = "/Users/alex/.Trash/cache") -> CleanupReceipt {
    let size = SizeEstimate(logical: 1_000, allocated: 4_096, reclaimable: 4_096)
    return CleanupReceipt(
        id: UUID(),
        startedAt: startedAt,
        finishedAt: startedAt.addingTimeInterval(2),
        items: [
            ExecutedItem(findingID: "a", path: "/Users/alex/Library/Caches/a", destination: .delete, size: size, outcome: .deleted),
            ExecutedItem(findingID: "b", path: "/Users/alex/Library/Caches/b", destination: .trash, size: size,
                         outcome: .movedToTrash(trashPath: trashPath)),
            ExecutedItem(findingID: "c", path: "/Users/alex/Library/Caches/c", destination: .delete, size: size,
                         outcome: .skipped(.appRunning(bundleID: "com.example.App"))),
        ],
        spaceBefore: VolumeSpace(total: 1_000_000, free: 500_000, availableIncludingPurgeable: 600_000),
        spaceAfter: VolumeSpace(total: 1_000_000, free: 504_096, availableIncludingPurgeable: 604_096)
    )
}

@Suite("JournalStore")
struct JournalStoreTests {
    @Test("An interrupted cleanup retains committed results and unprocessed intents after reopening")
    func interruptedProgress() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("raker-progress-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("raker.sqlite")
        var receipt = sampleReceipt(startedAt: Date())
        for index in receipt.items.indices { receipt.items[index].outcome = .interrupted }
        let store = try JournalStore.open(at: url)
        try store.save(receipt)
        var first = receipt.items[0]
        first.outcome = .movedToTrash(trashPath: "/Users/alex/.Trash/first")
        try store.record(first, cleanupID: receipt.id, position: 0)
        let reopened = try JournalStore.open(at: url)
        let saved = try #require(try reopened.receipt(id: receipt.id))
        #expect(saved.items[0] == first)
        #expect(saved.interrupted.count == 2)
        #expect(saved.items[0].isRestorable)
        #expect(!saved.items[1].isRestorable)

        // This process saved it and hasn't finished it.
        #expect(saved.state == .running)

        receipt.items = saved.items
        receipt.items[1].outcome = .skipped(.missing)
        receipt.items[2].outcome = .deleted
        try reopened.record(receipt.items[1], cleanupID: receipt.id, position: 1)
        try reopened.record(receipt.items[2], cleanupID: receipt.id, position: 2)
        try reopened.finish(receipt)
        let finished = try #require(try reopened.receipt(id: receipt.id))
        #expect(finished.interrupted.count == 0)
        #expect(finished.state == .finished)
    }

    @Test("Finishing a cleanup keeps a restore recorded meanwhile")
    func finishKeepsRestore() throws {
        let store = try JournalStore.inMemory()
        let receipt = sampleReceipt(startedAt: Date())
        var intent = receipt
        for index in intent.items.indices { intent.items[index].outcome = .interrupted }
        try store.save(intent)
        for (position, item) in receipt.items.enumerated() {
            try store.record(item, cleanupID: receipt.id, position: position)
        }
        let trashed = try #require(receipt.items.first { $0.isRestorable })
        // Another process puts the item back before this one finishes.
        try store.markRestored(itemID: trashed.id, at: Date())
        try store.finish(receipt)

        let loaded = try #require(try store.receipt(id: receipt.id))
        #expect(loaded.items.first { $0.id == trashed.id }?.restoredAt != nil)
        #expect(loaded.items.filter(\.isRestorable).isEmpty)
    }

    @Test("An unfinished cleanup is running only while the process that started it still is")
    func runningOrInterrupted() throws {
        let store = try JournalStore.inMemory()
        let launchd = try #require(ProcessStamp.of(1))
        let current = try #require(ProcessStamp.current)
        let cases: [(pid: Int32, startedAt: Int64, state: CleanupReceipt.State)] = [
            (launchd.pid, launchd.startedAt, .running),
            (launchd.pid, launchd.startedAt + 1, .interrupted),  // the ID was reused
            (current.pid, current.startedAt, .interrupted),  // this process isn't running it
            (99_999, 1, .interrupted),
        ]
        for entry in cases {
            let id = UUID()
            try store.writer.write { db in
                try db.execute(
                    sql: """
                    INSERT INTO cleanup (id, startedAt, finishedAt, isFinished, runnerPID, runnerStartedAt)
                    VALUES (?, ?, ?, 0, ?, ?)
                    """,
                    arguments: [id.uuidString, Date(), Date(), entry.pid, entry.startedAt]
                )
            }
            #expect(try store.receipt(id: id)?.state == entry.state, "pid \(entry.pid)")
        }
    }

    @Test("Keeps the identity of each item moved to the Trash")
    func trashedIdentity() throws {
        let store = try JournalStore.inMemory()
        var receipt = sampleReceipt(startedAt: Date())
        receipt.items[1].trashedIdentity = ItemIdentity(device: 16_777_232, inode: UInt64.max - 7)
        try store.save(receipt)
        let saved = try #require(try store.receipt(id: receipt.id))
        #expect(saved.items[1].trashedIdentity == ItemIdentity(device: 16_777_232, inode: UInt64.max - 7))
        #expect(saved.items[0].trashedIdentity == nil)
    }

    @Test("Saves and reads back a receipt with every outcome")
    func roundTrip() throws {
        let store = try JournalStore.inMemory()
        let receipt = sampleReceipt(startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try store.save(receipt)

        let loaded = try #require(try store.receipt(id: receipt.id))
        #expect(loaded.items == receipt.items)
        #expect(loaded.spaceBefore == receipt.spaceBefore)
        #expect(loaded.observedChange == 4_096)
        #expect(loaded.deletedPermanently.count == 1)
        #expect(loaded.movedToTrash.count == 1)
        #expect(loaded.skipped.count == 1)
    }

    @Test("Lists receipts newest first")
    func ordering() throws {
        let store = try JournalStore.inMemory()
        let older = sampleReceipt(startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        let newer = sampleReceipt(startedAt: Date(timeIntervalSince1970: 1_800_100_000))
        try store.save(older)
        try store.save(newer)

        #expect(try store.receipts().map(\.id) == [newer.id, older.id])
        #expect(try store.receipts(limit: 1).map(\.id) == [newer.id])
    }

    @Test("Records restored items")
    func markRestored() throws {
        let store = try JournalStore.inMemory()
        let receipt = sampleReceipt(startedAt: Date())
        try store.save(receipt)
        let trashed = try #require(receipt.items.first { $0.isRestorable })

        try store.markRestored(itemID: trashed.id, at: Date())

        let loaded = try #require(try store.receipt(id: receipt.id))
        #expect(loaded.items.first { $0.id == trashed.id }?.restoredAt != nil)
        #expect(loaded.items.filter(\.isRestorable).isEmpty)
    }

    @Test("Persists to a file and survives reopening")
    func fileBacked() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("raker-journal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("raker.sqlite")
        let receipt = sampleReceipt(startedAt: Date())

        try JournalStore.open(at: url).save(receipt)
        let reopened = try JournalStore.open(at: url)

        #expect(try reopened.receipt(id: receipt.id)?.items.count == 3)
    }

    // MARK: Emptying the Trash and restoring elsewhere

    /// A finished cleanup with two items in the Trash, one deleted and one skipped.
    private func trashedReceipt(in store: JournalStore, startedAt: Date = Date()) throws -> CleanupReceipt {
        var receipt = sampleReceipt(startedAt: startedAt)
        var second = receipt.items[1]
        second.id = UUID()
        second.findingID = "d"
        second.path = "/Users/alex/Library/Caches/d"
        second.outcome = .movedToTrash(trashPath: "/Users/alex/.Trash/d")
        second.trashedIdentity = ItemIdentity(device: 1, inode: 44)
        receipt.items[1].trashedIdentity = ItemIdentity(device: 1, inode: 43)
        receipt.items.append(second)
        try store.save(receipt)
        try store.finish(receipt)
        return receipt
    }

    private static let space = VolumeSpace(total: 1_000_000, free: 600_000, availableIncludingPurgeable: 650_000)

    @Test("Items that went with an emptied Trash expire, while an item put back meanwhile stays put back")
    func emptiedItemsExpire() throws {
        let store = try JournalStore.inMemory()
        let receipt = try trashedReceipt(in: store)
        let (expiring, restored) = (receipt.items[1], receipt.items[3])
        #expect(Set(try store.itemsInTrash().map(\.itemID)) == [expiring.id, restored.id])
        #expect(try store.itemsInTrash().first { $0.itemID == expiring.id }?.trashedIdentity == ItemIdentity(device: 1, inode: 43))

        try store.markRestored(itemID: restored.id, at: Date())
        let emptying = TrashEmptying(trashPath: "/Users/alex/.Trash", isHomeTrash: true, startedAt: Date(),
                                     spaceBefore: receipt.spaceAfter)
        try store.beginTrashEmptying(emptying)
        let emptiedAt = Date()
        try store.markEmptied(itemIDs: [expiring.id, restored.id], by: emptying.id, at: emptiedAt)
        // Marking again changes nothing.
        try store.markEmptied(itemIDs: [expiring.id], by: emptying.id, at: emptiedAt.addingTimeInterval(60))
        var finished = emptying
        finished.finishedAt = Date()
        finished.spaceAfter = Self.space
        finished.removedItemCount = 1
        finished.removedBytes = 4_096
        try store.finishTrashEmptying(finished)

        let loaded = try #require(try store.receipt(id: receipt.id))
        let expired = try #require(loaded.items.first { $0.id == expiring.id })
        #expect(try #require(expired.expiredAt).timeIntervalSince(emptiedAt).magnitude < 0.01)
        #expect(!expired.isRestorable && expired.wasEmptiedFromTrash)
        #expect(expired.outcomeDescription == CleanupReceipt.emptiedFromTrashTitle)
        let putBack = try #require(loaded.items.first { $0.id == restored.id })
        #expect(putBack.expiredAt == nil && putBack.restoredAt != nil && !putBack.wasEmptiedFromTrash)
        #expect(loaded.emptiedFromTrash.count == 1)
        #expect(loaded.movedToTrash.count == 2)
        #expect(try store.itemsInTrash().isEmpty)

        // The second reading, on the receipt of the cleanup whose item went.
        #expect(loaded.spaceAfterEmptyingTrash == Self.space)
        #expect(loaded.observedChangeAfterEmptyingTrash == 100_000)
        #expect(try #require(loaded.trashEmptiedAt).timeIntervalSince(try #require(finished.finishedAt)).magnitude < 0.01)
        let saved = try #require(try store.trashEmptyings().first)
        #expect(saved.id == emptying.id && saved.trashPath == "/Users/alex/.Trash" && saved.isHomeTrash)
        #expect(saved.spaceBefore == receipt.spaceAfter && saved.spaceAfter == Self.space)
        #expect(saved.removedItemCount == 1 && saved.removedBytes == 4_096)
        #expect(saved.observedChange == 95_904)
    }

    @Test("The second reading is the last finished emptying of the home folder's Trash that took the cleanup's items")
    func secondReading() throws {
        let store = try JournalStore.inMemory()
        let receipt = try trashedReceipt(in: store)
        let other = try trashedReceipt(in: store)
        let start = Date()
        func empty(_ items: [ExecutedItem], home: Bool, free: UInt64, finish: Bool = true, at offset: TimeInterval) throws {
            let emptying = TrashEmptying(trashPath: home ? "/Users/alex/.Trash" : "/Volumes/Backup/.Trashes/501",
                                         isHomeTrash: home, startedAt: start.addingTimeInterval(offset))
            try store.beginTrashEmptying(emptying)
            try store.markEmptied(itemIDs: items.map(\.id), by: emptying.id, at: start.addingTimeInterval(offset))
            guard finish else { return }
            var finished = emptying
            finished.finishedAt = start.addingTimeInterval(offset + 1)
            finished.spaceAfter = VolumeSpace(total: 1_000_000, free: free, availableIncludingPurgeable: free)
            try store.finishTrashEmptying(finished)
        }
        try empty([receipt.items[1]], home: true, free: 510_000, at: 0)
        // Another disk's Trash, a later emptying that never finished, and another cleanup's items don't count.
        try empty([receipt.items[3]], home: false, free: 900_000, at: 10)
        try empty([], home: true, free: 950_000, finish: false, at: 20)
        try empty([other.items[1]], home: true, free: 990_000, at: 30)

        let loaded = try #require(try store.receipt(id: receipt.id))
        #expect(loaded.spaceAfterEmptyingTrash?.free == 510_000)
        #expect(loaded.observedChangeAfterEmptyingTrash == 10_000)
        #expect(loaded.emptiedFromTrash.count == 2)
        #expect(try store.receipt(id: other.id)?.spaceAfterEmptyingTrash?.free == 990_000)
        #expect(try store.trashEmptyings().map(\.finishedAt).filter { $0 == nil }.count == 1)
        // A cleanup nothing was emptied from has no second reading.
        let untouched = try trashedReceipt(in: store)
        #expect(try store.receipt(id: untouched.id)?.spaceAfterEmptyingTrash == nil)
    }

    @Test("Records where an item was put back when that wasn't its original path")
    func restoredElsewhere() throws {
        let store = try JournalStore.inMemory()
        let receipt = try trashedReceipt(in: store)
        try store.markRestored(itemID: receipt.items[1].id, at: Date(), to: "/Users/alex/Desktop/b")
        try store.markRestored(itemID: receipt.items[3].id, at: Date(), to: "/Users/alex/Library/Caches/d 2")
        // Unknown items are left alone, as before.
        try store.markRestored(itemID: UUID(), at: Date(), to: "/Users/alex/Desktop/x")

        let loaded = try #require(try store.receipt(id: receipt.id))
        #expect(loaded.items[1].restoredPath == "/Users/alex/Desktop/b")
        #expect(loaded.items[1].outcomeDescription == "Put back from the Trash in another folder")
        #expect(loaded.items[3].restoredPath == "/Users/alex/Library/Caches/d 2")
        #expect(loaded.items[3].outcomeDescription == "Put back from the Trash under another name")
        #expect(loaded.items.filter(\.isRestorable).isEmpty)

        let plain = try trashedReceipt(in: store)
        try store.markRestored(itemID: plain.items[1].id, at: Date())
        let original = try #require(try store.receipt(id: plain.id)?.items[1])
        #expect(original.restoredPath == nil && original.outcomeDescription == "Put back from the Trash")
    }

    @Test("Lists the cleanups running now: this process's unfinished ones, and another live process's")
    func runningCleanups() throws {
        let store = try JournalStore.inMemory()
        var receipt = sampleReceipt(startedAt: Date())
        for index in receipt.items.indices { receipt.items[index].outcome = .interrupted }
        try store.save(receipt)
        #expect(try store.runningCleanups() == [receipt.id])
        try store.finish(receipt)
        #expect(try store.runningCleanups().isEmpty)

        let launchd = try #require(ProcessStamp.of(1))
        for (pid, startedAt, running) in [(launchd.pid, launchd.startedAt, true), (99_999, Int64(1), false)] {
            let id = UUID()
            try store.writer.write { db in
                try db.execute(
                    sql: """
                    INSERT INTO cleanup (id, startedAt, finishedAt, isFinished, runnerPID, runnerStartedAt)
                    VALUES (?, ?, ?, 0, ?, ?)
                    """,
                    arguments: [id.uuidString, Date(), Date(), pid, startedAt]
                )
            }
            #expect(try store.runningCleanups().contains(id) == running, "pid \(pid)")
        }
    }

    @Test("Refuses a record of emptying the table can't hold, and readings that can't be real")
    func emptyingConstraints() throws {
        let store = try JournalStore.inMemory()
        let before1970 = TrashEmptying(trashPath: "/Users/alex/.Trash", isHomeTrash: true,
                                       startedAt: Date(timeIntervalSince1970: -1))
        #expect(throws: (any Error).self) { try store.beginTrashEmptying(before1970) }
        let relative = TrashEmptying(trashPath: "Trash", isHomeTrash: true, startedAt: Date())
        #expect(throws: DatabaseError.self) { try store.beginTrashEmptying(relative) }

        // A reading with no capacity is left out; free space beyond the capacity is kept within it.
        let emptying = TrashEmptying(
            trashPath: "/Users/alex/.Trash", isHomeTrash: true, startedAt: Date(),
            spaceBefore: VolumeSpace(total: 0, free: 10, availableIncludingPurgeable: 10))
        try store.beginTrashEmptying(emptying)
        var finished = emptying
        finished.finishedAt = Date()
        finished.spaceAfter = VolumeSpace(total: 100, free: 150, availableIncludingPurgeable: 90)
        try store.finishTrashEmptying(finished)
        let saved = try #require(try store.trashEmptyings().first)
        #expect(saved.spaceBefore == nil)
        #expect(saved.spaceAfter == VolumeSpace(total: 100, free: 100, availableIncludingPurgeable: 100))

        // The table itself refuses a reading that's only partly there.
        #expect(throws: DatabaseError.self) {
            try store.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO trashEmptying (id, trashPath, isHomeTrash, startedAtMs, totalBytesBefore,
                        removedItemCount, removedBytes)
                    VALUES (?, '/Users/alex/.Trash', 1, 0, 100, 0, 0)
                    """, arguments: [UUID().uuidString])
            }
        }
    }

    @Test("Upgrading a v8 database on disk keeps every cleanup as it was and adds the Trash tables, empty")
    func upgradesFromV8() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("raker-journal-v8-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("raker.sqlite")

        // A database as v8 left it, in WAL mode as the app keeps it, with a finished cleanup.
        let old = try DatabasePool(path: url.path)
        try AppDatabase.migrator.migrate(old, upTo: "v8: saved-scan retention")
        let receipt = sampleReceipt(startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try JournalStore(writer: old).save(receipt)
        try JournalStore(writer: old).finish(receipt)
        try JournalStore(writer: old).markRestored(itemID: receipt.items[1].id, at: Date(timeIntervalSince1970: 1_800_000_100))
        func schema(_ db: Database) throws -> [Row] {
            try Row.fetchAll(db, sql: "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY name")
        }
        let schemaBefore = try old.read(schema)
        try old.close()

        let upgraded = try AppDatabase.open(at: url)
        try upgraded.writer.read { db in
            let applied = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
            #expect(applied == AppDatabase.migrator.migrations)
            let after = try schema(db)
            #expect(schemaBefore.allSatisfy(after.contains))
            for table in ["trashEmptying", "emptiedTrashItem", "restoredElsewhere"] {
                #expect(try db.tableExists(table))
                #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)") == 0)
            }
            #expect(try String.fetchOne(db, sql: "PRAGMA journal_mode") == "wal")
        }
        let loaded = try #require(try upgraded.journal.receipt(id: receipt.id))
        #expect(loaded.items.map(\.id) == receipt.items.map(\.id))
        #expect(loaded.items.allSatisfy { $0.expiredAt == nil && $0.restoredPath == nil })
        #expect(loaded.items[1].restoredAt != nil && loaded.items[1].outcomeDescription == "Put back from the Trash")
        #expect(loaded.spaceAfterEmptyingTrash == nil && loaded.trashEmptiedAt == nil)
    }
}
