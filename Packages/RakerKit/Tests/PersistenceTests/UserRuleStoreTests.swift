import Foundation
import GRDB
import RakerModel
import Testing
@testable import Persistence

@Suite("UserRuleStore")
struct UserRuleStoreTests {
    @Test("Adds, lists and removes rules; the same rule isn't added twice")
    func addListRemove() throws {
        let store = try AppDatabase.inMemory().userRules
        let exclude = UserRule(path: "/Users/alex/Projects", kind: .exclude, createdAt: Date(timeIntervalSince1970: 1))
        let lock = UserRule(path: "/Users/alex/Pictures/Originals", kind: .lockOriginal, createdAt: Date(timeIntervalSince1970: 2))
        try store.add(exclude)
        try store.add(lock)
        try store.add(UserRule(path: "/Users/alex/Projects", kind: .exclude))

        let rules = try store.all()
        #expect(rules.map(\.id) == [exclude.id, lock.id])
        #expect(rules.exclusions == ["/Users/alex/Projects"])
        #expect(rules.lockedOriginals == ["/Users/alex/Pictures/Originals"])

        try store.remove(id: exclude.id)
        #expect(try store.all().map(\.id) == [lock.id])
    }

    @Test("Preferred folders keep the ranking they're given")
    func preferredFolders() throws {
        let store = try AppDatabase.inMemory().userRules
        let same = Date(timeIntervalSince1970: 10)
        let first = UserRule(path: "/Users/alex/Archive", kind: .preferFolder, createdAt: same)
        let second = UserRule(path: "/Users/alex/Desktop", kind: .preferFolder, createdAt: same.addingTimeInterval(5))
        let third = UserRule(path: "/Users/alex/Inbox", kind: .preferFolder, createdAt: same.addingTimeInterval(5))
        let lock = UserRule(path: "/Users/alex/Originals", kind: .lockOriginal, createdAt: same.addingTimeInterval(1))
        for rule in [first, second, third, lock] { try store.add(rule) }

        try store.rank([third.id, first.id, second.id])
        let rules = try store.all()
        #expect(rules.preferredFolders == ["/Users/alex/Inbox", "/Users/alex/Archive", "/Users/alex/Desktop"])
        #expect(rules.lockedOriginals == ["/Users/alex/Originals"])
        #expect(rules.exclusions.isEmpty)
        #expect(rules.first { $0.id == lock.id }?.createdAt == lock.createdAt)

        try store.rank([second.id, third.id, first.id])
        #expect(try store.all().preferredFolders == ["/Users/alex/Desktop", "/Users/alex/Inbox", "/Users/alex/Archive"])
    }

    @Test("Upgrades a database created before rules existed, keeping its history")
    func upgradesExistingDatabase() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("raker-upgrade-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("raker.sqlite")

        // A database as the first version left it, with a cleanup written the way it wrote them.
        let old = try DatabaseQueue(path: url.path)
        try AppDatabase.migrator.migrate(old, upTo: "v1: cleanup history")
        let id = UUID()
        try old.write { db in
            try db.execute(sql: "INSERT INTO cleanup (id, startedAt, finishedAt) VALUES (?, ?, ?)",
                           arguments: [id.uuidString, Date(), Date()])
        }
        try old.close()

        let upgraded = try AppDatabase.open(at: url)

        // Cleanups from before Raker tracked running ones had finished.
        #expect(try upgraded.journal.receipt(id: id)?.state == .finished)
        try upgraded.userRules.add(UserRule(path: "/tmp/x", kind: .exclude))
        #expect(try upgraded.userRules.all().count == 1)
    }
}
