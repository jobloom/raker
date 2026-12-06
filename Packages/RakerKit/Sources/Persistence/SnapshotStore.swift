import Foundation
import GRDB
import RakerModel

/// A small SQLite index and immutable snapshot files, all owned by Raker.
public struct SnapshotStore: Sendable {
    let writer: any DatabaseWriter
    public let directory: URL

    public func list(rootPath: String? = nil) throws -> [ScanSnapshotSummary] {
        try writer.read { db in
            let rows: [Row]
            if let rootPath {
                rows = try Row.fetchAll(
                    db, sql: "SELECT metadata FROM savedScan WHERE rootPath = ? ORDER BY capturedAt DESC, id",
                    arguments: [rootPath])
            } else {
                rows = try Row.fetchAll(
                    db, sql: "SELECT metadata FROM savedScan ORDER BY capturedAt DESC, id")
            }
            return try rows.map {
                try JSONDecoder().decode(
                    ScanSnapshotSummary.self, from: Data(($0["metadata"] as String).utf8))
            }
        }
    }

    public func save(_ snapshot: ScanSnapshot) throws {
        if let problem = snapshot.invariantViolation() { throw SnapshotError.captureFailed(problem) }
        let encoded = try SnapshotCodec.encode(snapshot)
        guard encoded.payloadBytes <= ScanSnapshot.maximumPayloadBytes else {
            throw SnapshotError.captureFailed("it has too many items; choose a higher minimum size")
        }
        let summary = snapshot.summary
        let metadata = String(decoding: try JSONEncoder().encode(summary), as: UTF8.self)
        let file = fileURL(for: summary)
        try writer.write { db in
            guard
                try Int.fetchOne(
                    db, sql: "SELECT 1 FROM savedScan WHERE id = ?", arguments: [summary.id.uuidString])
                    == nil,
                !FileManager.default.fileExists(atPath: file.path)
            else { throw SnapshotError.alreadyExists }
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try encoded.data.write(to: file, options: .atomic)
            do {
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                try db.execute(
                    sql: "INSERT INTO savedScan (id, rootPath, capturedAt, metadata) VALUES (?, ?, ?, ?)",
                    arguments: [summary.id.uuidString, summary.rootPath, summary.capturedAt, metadata])
            } catch {
                try? FileManager.default.removeItem(at: file)
                throw error
            }
        }
    }

    public func load(_ id: UUID) throws -> ScanSnapshot {
        let summary = try metadata(id)
        let file = fileURL(for: summary)
        let size: Int
        do { size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 } catch let error
            as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile
        {
            throw SnapshotError.fileMissing
        }
        guard size <= SnapshotCodec.maximumFileBytes else { throw SnapshotError.damaged }
        let snapshot = try SnapshotCodec.decode(Data(contentsOf: file, options: .mappedIfSafe))
        guard snapshot.summary == summary else { throw SnapshotError.damaged }
        return snapshot
    }

    /// Removes only this history file and index row. Source files are never opened or removed.
    public func remove(_ id: UUID) throws {
        let summary = try metadata(id)
        try writer.write { db in
            try db.execute(sql: "DELETE FROM savedScan WHERE id = ?", arguments: [id.uuidString])
            let file = fileURL(for: summary)
            do { try FileManager.default.removeItem(at: file) } catch let error as CocoaError
                where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile
            {}
        }
    }

    public func fileURL(for summary: ScanSnapshotSummary) -> URL {
        let volume = summary.volumeID.flatMap(UUID.init(uuidString:))?.uuidString ?? "unknown"
        return directory.appendingPathComponent(volume, isDirectory: true).appendingPathComponent(
            summary.id.uuidString + ".rks")
    }

    private func metadata(_ id: UUID) throws -> ScanSnapshotSummary {
        try writer.read { db in
            guard
                let json = try String.fetchOne(
                    db, sql: "SELECT metadata FROM savedScan WHERE id = ?", arguments: [id.uuidString])
            else { throw SnapshotError.unknownID }
            guard let summary = try? JSONDecoder().decode(ScanSnapshotSummary.self, from: Data(json.utf8)),
                summary.id == id
            else { throw SnapshotError.unreadableRecord }
            return summary
        }
    }
}
