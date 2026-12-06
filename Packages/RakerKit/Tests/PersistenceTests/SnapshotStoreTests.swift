import Foundation
import GRDB
import RakerModel
import Testing

@testable import Persistence

@Suite("Snapshot store failure recovery")
struct SnapshotStoreTests {
    private func fixture() throws -> (URL, ScanSnapshot) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "raker-snapshot-store-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let summary = ScanSnapshotSummary(
            rootPath: folder.path, capturedAt: Date(timeIntervalSince1970: 1_780_000_000.5), volumeID: nil,
            minimumBytes: 10_000_000, scannedItemCount: 1, retainedItemCount: 1, rootSize: .zero)
        return (
            folder,
            ScanSnapshot(
                summary: summary,
                entries: [
                    SnapshotEntry(
                        relativePath: "", kind: .folder, size: .zero, modificationDate: Date(timeIntervalSince1970: 1_780_000_000),
                        itemCount: 0)
                ])
        )
    }

    @Test("An index insert failure removes the new file and leaves no visible baseline")
    func failedInsert() throws {
        let (directory, snapshot) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try AppDatabase.inMemory()
        let store = database.snapshots(directory: directory)
        try database.writer.write { db in
            try db.execute(
                sql:
                    "CREATE TRIGGER rejectSnapshot BEFORE INSERT ON savedScan BEGIN SELECT RAISE(ABORT, 'test failure'); END"
            )
        }
        #expect(throws: DatabaseError.self) { try store.save(snapshot) }
        #expect(try store.list().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: store.fileURL(for: snapshot.summary).path))
    }

    @Test("An index delete failure leaves the baseline readable")
    func failedDelete() throws {
        let (directory, snapshot) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try AppDatabase.inMemory()
        let store = database.snapshots(directory: directory)
        try store.save(snapshot)
        try database.writer.write { db in
            try db.execute(
                sql:
                    "CREATE TRIGGER keepSnapshot BEFORE DELETE ON savedScan BEGIN SELECT RAISE(ABORT, 'test failure'); END"
            )
        }
        #expect(throws: DatabaseError.self) { try store.remove(snapshot.summary.id) }
        #expect(try store.load(snapshot.summary.id).entries == snapshot.entries)
        let permissions = try FileManager.default.attributesOfItem(
            atPath: store.fileURL(for: snapshot.summary).path)
        #expect((permissions[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test("Upgrades a v3 database without losing the user's rules")
    func upgradesExistingDatabase() throws {
        let writer = try DatabaseQueue()
        try AppDatabase.migrator.migrate(writer, upTo: "v3: tray")
        try writer.write { db in
            try db.execute(
                sql: "INSERT INTO userRule VALUES (?, ?, ?, ?)",
                arguments: [UUID().uuidString, "/Users/example/Keep", "exclude", Date()])
            #expect(try !db.tableExists("savedScan"))
        }
        let database = try AppDatabase(writer: writer)
        try database.writer.read { db in
            let exists = try db.tableExists("savedScan")
            let count = try Int.fetchOne(db, sql: "SELECT count(*) FROM userRule")
            #expect(exists)
            #expect(count == 1)
        }
    }
}
