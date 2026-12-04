import Foundation
import GRDB
import RakerModel

public struct StorageMonitorStore: Sendable {
    let writer: any DatabaseWriter

    public func load() throws -> StorageMonitorState {
        try writer.read { db in
            guard let data = try Data.fetchOne(db, sql: "SELECT state FROM storageMonitor WHERE id = 1") else {
                return StorageMonitorState()
            }
            guard data.count <= 131_072 else { throw StorageMonitorError.invalidState }
            let state: StorageMonitorState
            do { state = try JSONDecoder().decode(StorageMonitorState.self, from: data) } catch {
                throw StorageMonitorError.invalidState
            }
            try state.validate()
            return state
        }
    }

    public func save(_ state: StorageMonitorState) throws {
        try state.validate()
        let data = try JSONEncoder().encode(state)
        guard data.count <= 131_072 else { throw StorageMonitorError.invalidState }
        try writer.write { db in
            try db.execute(
                sql:
                    "INSERT INTO storageMonitor (id, state) VALUES (1, ?) ON CONFLICT (id) DO UPDATE SET state = excluded.state",
                arguments: [data])
        }
    }
}
