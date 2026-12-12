import Foundation
import GRDB
import RakerModel
import Testing
@testable import Persistence

/// What root operations record that isn't a cleanup's item (migration v10's `rootAction` table), a
/// running cleanup's items read back as another process committed them, and the read-only open
/// that dry runs use.
@Suite("Root actions in the journal")
struct RootActionJournalTests {
    @Test("An action is saved as interrupted before it runs, finished afterwards, and listed newest first")
    func beginAndFinish() throws {
        let journal = try JournalStore.inMemory()
        let cleanup = CleanupReceipt(id: UUID(), startedAt: .now, finishedAt: .now, items: [], spaceBefore: nil, spaceAfter: nil)
        try journal.save(cleanup)
        var forget = RootActionRecord(operation: .forgetReceipt, target: "com.example.app.pkg",
                                      startedAt: Date(timeIntervalSince1970: 1_800_000_000), detail: "the receipt of version 2",
                                      cleanupID: cleanup.id)
        try journal.beginRootAction(forget)
        let flush = RootActionRecord(operation: .flushDNS, target: nil, startedAt: Date(timeIntervalSince1970: 1_800_000_100))
        try journal.beginRootAction(flush)

        var listed = try journal.rootActions()
        #expect(listed.map(\.id) == [flush.id, forget.id])
        #expect(listed.allSatisfy { $0.outcome == .interrupted && $0.finishedAt == nil })
        #expect(listed[1].cleanupID == cleanup.id)
        #expect(listed[0].target == nil)

        forget.outcome = .done
        forget.finishedAt = Date(timeIntervalSince1970: 1_800_000_010)
        forget.detail = "the receipt of version 2, installed in /Applications"
        try journal.finishRootAction(forget)
        listed = try journal.rootActions()
        #expect(listed[1].outcome == .done)
        #expect(listed[1].finishedAt == Date(timeIntervalSince1970: 1_800_000_010))
        #expect(listed[1].detail == "the receipt of version 2, installed in /Applications")
        #expect(try journal.rootActions(limit: 1).map(\.id) == [flush.id])
    }

    @Test("A clock set back still finishes the action, at the time it started")
    func clockSetBack() throws {
        let journal = try JournalStore.inMemory()
        var action = RootActionRecord(operation: .bootoutDaemon, target: "com.example.helper",
                                      startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try journal.beginRootAction(action)
        action.outcome = .failed
        action.finishedAt = Date(timeIntervalSince1970: 1_700_000_000)
        try journal.finishRootAction(action)
        #expect(try journal.rootActions().first?.finishedAt == Date(timeIntervalSince1970: 1_800_000_000))
    }

    @Test("The table refuses rows that couldn't be true", arguments: [
        "INSERT INTO rootAction (id, operation, startedAtMs, outcome) VALUES ('\(UUID().uuidString)', 'deleteEverything', 0, 'interrupted')",
        "INSERT INTO rootAction (id, operation, startedAtMs, outcome) VALUES ('\(UUID().uuidString.lowercased())', 'flushDNS', 0, 'interrupted')",
        "INSERT INTO rootAction (id, operation, startedAtMs, outcome) VALUES ('\(UUID().uuidString)', 'flushDNS', 0, 'done')",
        "INSERT INTO rootAction (id, operation, startedAtMs, finishedAtMs, outcome) VALUES ('\(UUID().uuidString)', 'flushDNS', 10, 5, 'done')",
        "INSERT INTO rootAction (id, operation, startedAtMs, finishedAtMs, outcome) VALUES ('\(UUID().uuidString)', 'flushDNS', 10, 20, 'interrupted')",
        "INSERT INTO rootAction (id, operation, startedAtMs, outcome) VALUES ('\(UUID().uuidString)', 'flushDNS', -1, 'interrupted')",
        "INSERT INTO rootAction (id, operation, target, startedAtMs, outcome) VALUES ('\(UUID().uuidString)', 'flushDNS', '', 0, 'interrupted')",
        "INSERT INTO rootAction (id, operation, startedAtMs, outcome) VALUES ('\(UUID().uuidString)', 'flushDNS', '0', 'maybe')",
        "INSERT INTO rootAction (id, cleanupId, operation, startedAtMs, outcome) VALUES ('\(UUID().uuidString)', 'abc', 'flushDNS', 0, 'interrupted')",
    ])
    func constraints(sql: String) throws {
        let database = try AppDatabase.inMemory()
        #expect(throws: DatabaseError.self) {
            try database.writer.write { db in try db.execute(sql: sql) }
        }
    }

    @Test("A running cleanup's items read back with what another process committed for them")
    func savedItems() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("raker-root-journal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("raker.sqlite")
        let app = try AppDatabase.open(at: url).journal
        let size = SizeEstimate(logical: 1, allocated: 4_096, reclaimable: 4_096)
        var waiting = ExecutedItem(findingID: "b", path: "/Library/Caches/com.example", destination: .trash, size: size, outcome: .interrupted)
        let cleanup = CleanupReceipt(id: UUID(), startedAt: .now, finishedAt: .now, items: [
            ExecutedItem(findingID: "a", path: "/Users/alex/Library/Caches/a", destination: .trash, size: size, outcome: .interrupted),
            waiting,
        ], spaceBefore: nil, spaceAfter: nil)
        try app.save(cleanup)

        // Another connection, as `raker root` would have, commits the second item's result.
        let root = try AppDatabase.open(at: url).journal
        waiting.outcome = .movedToTrash(trashPath: "/Users/alex/.Trash/com.example")
        waiting.trashedIdentity = ItemIdentity(device: 1, inode: 99)
        try root.record(waiting, cleanupID: cleanup.id, position: 1)

        let items = try #require(try app.savedItems(of: cleanup.id))
        #expect(items.map(\.id) == cleanup.items.map(\.id))
        #expect(items[0].outcome == .interrupted)
        #expect(items[1].outcome == .movedToTrash(trashPath: "/Users/alex/.Trash/com.example"))
        #expect(items[1].trashedIdentity == ItemIdentity(device: 1, inode: 99))
        #expect(try app.savedItems(of: UUID()) == nil)
    }

    @Test("Upgrading a v9 database keeps everything as it was and adds the root actions' table, empty")
    func upgradesFromV9() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("raker-root-v9-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("raker.sqlite")
        let old = try DatabasePool(path: url.path)
        try AppDatabase.migrator.migrate(old, upTo: "v9: emptied Trash and restores elsewhere")
        let cleanup = CleanupReceipt(id: UUID(), startedAt: Date(timeIntervalSince1970: 1_800_000_000),
                                     finishedAt: Date(timeIntervalSince1970: 1_800_000_002), items: [], spaceBefore: nil, spaceAfter: nil)
        try JournalStore(writer: old).save(cleanup)
        try JournalStore(writer: old).finish(cleanup)
        try old.close()

        let upgraded = try AppDatabase.open(at: url)
        try upgraded.writer.read { db in
            let applied = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
            #expect(applied == AppDatabase.migrator.migrations)
            #expect(applied.last == "v10: root actions")
            #expect(try db.tableExists("rootAction"))
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM rootAction") == 0)
        }
        #expect(try upgraded.journal.receipt(id: cleanup.id)?.state == .finished)
    }

    @Test("A read-only open neither migrates nor writes, and still reads what's there")
    func readOnly() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("raker-readonly-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("raker.sqlite")
        let old = try DatabasePool(path: url.path)
        try AppDatabase.migrator.migrate(old, upTo: "v9: emptied Trash and restores elsewhere")
        try UserRuleStore(writer: old).add(UserRule(path: "/Library/Caches/com.example.keep", kind: .exclude))
        try old.close()
        let before = try Data(contentsOf: url)

        let database = try AppDatabase.openReadOnly(at: url)
        #expect(try database.userRules.all().map(\.path) == ["/Library/Caches/com.example.keep"])
        #expect(throws: (any Error).self) {
            try database.journal.beginRootAction(RootActionRecord(operation: .flushDNS, target: nil, startedAt: .now))
        }
        let (hasRootActions, migrations) = try database.writer.read { db in
            (try db.tableExists("rootAction"), try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations").count)
        }
        #expect(!hasRootActions)
        #expect(migrations == 9)
        #expect(try Data(contentsOf: url) == before)
    }
}
