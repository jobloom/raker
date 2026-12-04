import Foundation
import GRDB
import Persistence
import RakerModel
import Testing

@Suite("Storage-monitor persistence")
struct StorageMonitorStoreTests {
    @Test("Settings, bounded observations and alert suppression survive reopening")
    func roundTrip() throws {
        let writer = try DatabaseQueue()
        let db = try AppDatabase(writer: writer)
        #expect(try db.storageMonitor.load() == StorageMonitorState())
        var state = StorageMonitorState()
        state.enabled = true
        state.alertsEnabled = true
        let sample = StorageObservation(
            volumeID: UUID().uuidString, name: "Fixture",
            space: VolumeSpace(total: 100, free: 10, availableIncludingPurgeable: 20))
        try state.record(sample)
        state.markAlerted(sample)
        try db.storageMonitor.save(state)
        #expect(try AppDatabase(writer: writer).storageMonitor.load() == state)
    }

    @Test("Unreadable or future state is preserved and reported, never reset silently")
    func corruption() throws {
        let writer = try DatabaseQueue()
        let db = try AppDatabase(writer: writer)
        let bad = Data("future state".utf8)
        try writer.write { try $0.execute(sql: "INSERT INTO storageMonitor VALUES (1, ?)", arguments: [bad]) }
        #expect(throws: StorageMonitorError.self) { try db.storageMonitor.load() }
        #expect(try writer.read { try Data.fetchOne($0, sql: "SELECT state FROM storageMonitor") } == bad)

        var object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(StorageMonitorState())) as? [String: Any])
        object["version"] = 2
        let future = try JSONSerialization.data(withJSONObject: object)
        try writer.write { try $0.execute(sql: "UPDATE storageMonitor SET state = ?", arguments: [future]) }
        #expect(throws: StorageMonitorError.self) { try db.storageMonitor.load() }
        #expect(try writer.read { try Data.fetchOne($0, sql: "SELECT state FROM storageMonitor") } == future)
    }

    @Test("A failed save leaves the previously recorded preferences intact")
    func failedSave() throws {
        let writer = try DatabaseQueue()
        let db = try AppDatabase(writer: writer)
        let initial = StorageMonitorState()
        try db.storageMonitor.save(initial)
        try writer.write {
            try $0.execute(
                sql:
                    "CREATE TRIGGER refuse_monitor BEFORE UPDATE ON storageMonitor BEGIN SELECT RAISE(ABORT, 'fixture failure'); END"
            )
        }
        var changed = initial
        changed.enabled = true
        #expect(throws: (any Error).self) { try db.storageMonitor.save(changed) }
        #expect(try db.storageMonitor.load() == initial)
    }
}
