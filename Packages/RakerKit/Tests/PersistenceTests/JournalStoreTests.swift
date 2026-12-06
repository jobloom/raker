import Foundation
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
}
