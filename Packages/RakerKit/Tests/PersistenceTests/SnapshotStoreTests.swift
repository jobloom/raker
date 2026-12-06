import Foundation
import GRDB
import RakerModel
import Testing

@testable import Persistence

@Suite("Saved-scan store")
struct SnapshotStoreTests {
    /// A folder of its own for each test's saved-scan files, outside any scanned folder.
    struct Workspace {
        let folder: URL
        let database: AppDatabase
        let store: SnapshotStore

        init() throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("raker-store-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            database = try AppDatabase.inMemory()
            store = database.snapshots(directory: folder.appendingPathComponent("Snapshots"))
        }

        func remove() { try? FileManager.default.removeItem(at: folder) }

        /// Every file under the snapshot folder, as paths relative to it.
        func files() -> [String] {
            let base = store.directory.path + "/"
            let enumerator = FileManager.default.enumerator(atPath: store.directory.path)
            return (enumerator?.allObjects as? [String] ?? []).filter { path in
                var isFolder: ObjCBool = false
                FileManager.default.fileExists(atPath: base + path, isDirectory: &isFolder)
                return !isFolder.boolValue
            }.sorted()
        }
    }

    /// A consistent saved scan of `/Users/example/Downloads` with `items` files from 20 MB up,
    /// each 4 kB larger than the one before.
    static func snapshot(
        items: Int = 2, volumeID: String? = "6A3E2D10-0B4C-4F7E-9D1A-2B3C4D5E6F70", id: UUID = UUID(),
        capturedAt: Date = Date(timeIntervalSince1970: 1_780_000_000.5),
        gaps: [SnapshotGap] = [SnapshotGap(path: "/Users/example/Downloads/Locked", reason: .permissionDenied(area: .rootOnly))]
    ) -> ScanSnapshot {
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        let files = (0..<items).map { index in
            let bytes = 20_000_768 + UInt64(index) * 4_096
            return SnapshotEntry(
                relativePath: String(format: "file-%06d.mov", index), kind: .file,
                size: SizeEstimate(logical: bytes, allocated: bytes, reclaimable: bytes), modificationDate: date,
                itemCount: 0)
        }
        let total = files.reduce(UInt64(0)) { $0 + $1.size.allocated }
        let rootSize = SizeEstimate(logical: total, allocated: total, reclaimable: nil)
        let root = SnapshotEntry(relativePath: "", kind: .folder, size: rootSize, modificationDate: date, itemCount: items)
        let summary = ScanSnapshotSummary(
            id: id, rootPath: "/Users/example/Downloads", capturedAt: capturedAt, volumeID: volumeID,
            minimumBytes: 10_000_000, scannedItemCount: items + 10, retainedItemCount: items + 1, rootSize: rootSize,
            gapCount: gaps.count)
        return ScanSnapshot(summary: summary, entries: [root] + files, gaps: gaps)
    }

    @Test("Saves, lists and reopens a scan exactly, in private folders")
    func roundTrip() throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        let snapshot = Self.snapshot()
        try workspace.store.save(snapshot)
        #expect(try workspace.store.list() == [.readable(snapshot.summary)])
        #expect(try workspace.store.load(snapshot.summary.id) == snapshot)
        let file = workspace.store.fileURL(for: snapshot.summary)
        #expect(file.path.hasSuffix("/Snapshots/6A3E2D10-0B4C-4F7E-9D1A-2B3C4D5E6F70/\(snapshot.summary.id.uuidString).rks"))
        func permissions(_ path: String) throws -> Int? {
            try (FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue
        }
        #expect(try permissions(file.path) == 0o600)
        #expect(try permissions(file.deletingLastPathComponent().path) == 0o700)
        #expect(try permissions(workspace.store.directory.path) == 0o700)
        #expect(throws: SnapshotError.alreadyExists) { try workspace.store.save(snapshot) }
    }

    @Test("Each way a saved scan can't open has its own error")
    func specificErrors() throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        let store = workspace.store
        #expect(throws: SnapshotError.unknownID) { try store.load(UUID()) }
        #expect(throws: SnapshotError.unknownID) { try store.remove(UUID()) }

        let first = Self.snapshot()
        let second = Self.snapshot(items: 3)
        try store.save(first)
        try store.save(second)
        let firstFile = store.fileURL(for: first.summary)
        let secondFile = store.fileURL(for: second.summary)
        let firstBytes = try Data(contentsOf: firstFile)

        // Another scan's file under this scan's name: intact, but not this scan.
        try FileManager.default.removeItem(at: firstFile)
        try FileManager.default.copyItem(at: secondFile, to: firstFile)
        #expect(throws: SnapshotError.damaged) { try store.load(first.summary.id) }

        var newer = firstBytes
        newer[8] = 2
        try newer.write(to: firstFile)
        #expect(throws: SnapshotError.unsupportedVersion(2)) { try store.load(first.summary.id) }

        try Data("not a saved scan".utf8).write(to: firstFile)
        #expect(throws: SnapshotError.damaged) { try store.load(first.summary.id) }

        try FileManager.default.removeItem(at: firstFile)
        try FileManager.default.createSymbolicLink(at: firstFile, withDestinationURL: secondFile)
        #expect(throws: SnapshotError.damaged) { try store.load(first.summary.id) }

        try FileManager.default.removeItem(at: firstFile)
        #expect(throws: SnapshotError.fileMissing) { try store.load(first.summary.id) }
        // Still listed, and removable.
        #expect(try store.list().count == 2)
        try store.remove(first.summary.id)
        #expect(try store.list() == [.readable(second.summary)])
    }

    @Test("A row this version can't read is listed as unreadable and can still be removed")
    func unreadableRows() throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        let store = workspace.store
        let good = Self.snapshot()
        try store.save(good)
        let notUUID = "ZZZZZZZZ-ZZZZ-ZZZZ-ZZZZ-ZZZZZZZZZZZZ"
        let negative = UUID().uuidString
        let lowercaseVolume = UUID().uuidString
        let insert = """
            INSERT INTO savedScan (id, rootPath, capturedAtMs, volumeId, requestedMinimumBytes, minimumBytes,
                scannedItemCount, retainedItemCount, rootLogicalBytes, rootAllocatedBytes, rootReclaimableBytes,
                crossesMountPoints, gapCount, unmeasuredCount)
            VALUES (?, '/Users/example/Old', ?, ?, 1, 1, ?, 1, 0, 0, NULL, 0, 0, 0)
            """
        // As a damaged database or a future Raker might leave them, past the CHECK constraints.
        try workspace.database.writer.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA ignore_check_constraints = ON")
            try db.execute(sql: insert, arguments: [notUUID, 1_780_000_001_000, nil, 1])
            try db.execute(sql: insert, arguments: [negative, 1_780_000_002_000, nil, -3])
            try db.execute(sql: insert, arguments: [lowercaseVolume, 1_780_000_003_000, "6a3e2d10-0b4c-4f7e-9d1a-2b3c4d5e6f70", 1])
            try db.execute(sql: "PRAGMA ignore_check_constraints = OFF")
        }
        let listed = try store.list()
        #expect(listed.map(\.id) == [lowercaseVolume, negative, notUUID, good.summary.id.uuidString])
        #expect(listed.compactMap(\.summary) == [good.summary])
        #expect(listed[2] == .unreadable(id: notUUID, rootPath: "/Users/example/Old", capturedAt: Date(timeIntervalSince1970: 1_780_000_001)))
        #expect(throws: SnapshotError.unreadableRecord) { try store.load(UUID(uuidString: negative)!) }

        // Removal never reads the row, so its file goes with it even though the row is damaged.
        let stray = store.directory.appendingPathComponent("unknown/\(negative).rks")
        try FileManager.default.createDirectory(at: stray.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("leftover".utf8).write(to: stray)
        try store.remove(id: negative)
        #expect(!FileManager.default.fileExists(atPath: stray.path))
        try store.remove(id: notUUID)
        try store.remove(id: lowercaseVolume)
        #expect(try store.list() == [.readable(good.summary)])
    }

    @Test("The index refuses values outside its rules")
    func checkConstraints() throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        let insert = """
            INSERT INTO savedScan (id, rootPath, capturedAtMs, volumeId, requestedMinimumBytes, minimumBytes,
                scannedItemCount, retainedItemCount, rootLogicalBytes, rootAllocatedBytes, rootReclaimableBytes,
                crossesMountPoints, gapCount, unmeasuredCount)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        let valid: [(any DatabaseValueConvertible)?] = [
            UUID().uuidString, "/Users/example", 0, nil, 10, 10, 5, 2, 0, 0, nil, 0, 0, 0,
        ]
        try workspace.database.writer.write { db in try db.execute(sql: insert, arguments: StatementArguments(valid)) }
        let broken: [(column: Int, value: any DatabaseValueConvertible)] = [
            (0, UUID().uuidString.lowercased()), (1, "relative/path"), (2, -1), (3, "not-a-volume"),
            (3, UUID().uuidString.lowercased()), (5, 9), (6, 0), (7, 6), (8, -1), (10, -5), (11, 2), (12, -1),
            (13, -1), (2, "text in an integer column"),
        ]
        for (column, value) in broken {
            var arguments = valid
            arguments[0] = UUID().uuidString
            arguments[column] = value
            #expect(throws: DatabaseError.self, "column \(column)") {
                try workspace.database.writer.write { db in try db.execute(sql: insert, arguments: StatementArguments(arguments)) }
            }
        }
    }

    @Test("A failed index insert leaves no file and no saved scan")
    func failedInsert() throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        try workspace.database.writer.write { db in
            try db.execute(
                sql: "CREATE TRIGGER rejectSnapshot BEFORE INSERT ON savedScan BEGIN SELECT RAISE(ABORT, 'test failure'); END")
        }
        #expect(throws: DatabaseError.self) { try workspace.store.save(Self.snapshot()) }
        #expect(try workspace.store.list().isEmpty)
        #expect(workspace.files().isEmpty)
    }

    @Test("A failed commit leaves no file and no saved scan")
    func failedCommit() throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        // A deferred foreign key fails only at COMMIT, the way a full disk or an I/O error can.
        try workspace.database.writer.write { db in
            try db.execute(sql: "CREATE TABLE probeParent (id INTEGER PRIMARY KEY)")
            try db.execute(
                sql: "CREATE TABLE probeChild (parentId INTEGER REFERENCES probeParent(id) DEFERRABLE INITIALLY DEFERRED)")
            try db.execute(
                sql: "CREATE TRIGGER failAtCommit AFTER INSERT ON savedScan BEGIN INSERT INTO probeChild VALUES (42); END")
        }
        let error = #expect(throws: DatabaseError.self) { try workspace.store.save(Self.snapshot()) }
        #expect(error?.extendedResultCode == .SQLITE_CONSTRAINT_FOREIGNKEY)
        #expect(try workspace.store.list().isEmpty)
        #expect(workspace.files().isEmpty)
    }

    @Test("A save never replaces a file that's already there")
    func neverReplaces() throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        let snapshot = Self.snapshot()
        let file = workspace.store.fileURL(for: snapshot.summary)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("someone else's".utf8).write(to: file)
        #expect(throws: SnapshotError.alreadyExists) { try workspace.store.save(snapshot) }
        #expect(try Data(contentsOf: file) == Data("someone else's".utf8))
        #expect(workspace.files() == [file.path.replacingOccurrences(of: workspace.store.directory.path + "/", with: "")])
        #expect(try workspace.store.list().isEmpty)
    }

    @Test("Opening the store removes old leftovers it wrote, and nothing else")
    func leftovers() throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        let saved = Self.snapshot()
        try workspace.store.save(saved)
        let snapshots = workspace.store.directory
        let volume = snapshots.appendingPathComponent("6A3E2D10-0B4C-4F7E-9D1A-2B3C4D5E6F70")
        let old = Date(timeIntervalSinceNow: -3_600)
        func plant(_ url: URL, age: Date = old) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: age], ofItemAtPath: url.path)
        }
        let orphan = volume.appendingPathComponent(UUID().uuidString + ".rks")
        let freshOrphan = volume.appendingPathComponent(UUID().uuidString + ".rks")
        let partial = volume.appendingPathComponent("." + UUID().uuidString + ".rks.partial")
        let freshPartial = volume.appendingPathComponent("." + UUID().uuidString + ".rks.partial")
        let unknownOrphan = snapshots.appendingPathComponent("unknown/" + UUID().uuidString + ".rks")
        try plant(orphan)
        try plant(freshOrphan, age: Date())
        try plant(partial)
        try plant(freshPartial, age: Date())
        try plant(unknownOrphan)
        // Names this store never writes, a folder that isn't a volume folder, and a link to a
        // folder elsewhere: all left alone.
        let foreign = [
            volume.appendingPathComponent("notes.txt"), volume.appendingPathComponent("abc.rks"),
            volume.appendingPathComponent(UUID().uuidString.lowercased() + ".rks"),
            snapshots.appendingPathComponent("Elsewhere/" + UUID().uuidString + ".rks"),
        ]
        for url in foreign { try plant(url) }
        let outside = workspace.folder.appendingPathComponent("outside")
        let behindLink = outside.appendingPathComponent(UUID().uuidString + ".rks")
        try plant(behindLink)
        try FileManager.default.createSymbolicLink(
            at: snapshots.appendingPathComponent(UUID().uuidString), withDestinationURL: outside)

        _ = workspace.database.snapshots(directory: snapshots)

        for removed in [orphan, partial, unknownOrphan] {
            #expect(!FileManager.default.fileExists(atPath: removed.path), "\(removed.lastPathComponent)")
        }
        for kept in [freshOrphan, freshPartial, behindLink, workspace.store.fileURL(for: saved.summary)] + foreign {
            #expect(FileManager.default.fileExists(atPath: kept.path), "\(kept.lastPathComponent)")
        }
        #expect(try workspace.store.load(saved.summary.id) == saved)
    }

    @Test("A scan too large to save keeps its largest items and says so")
    func capRaisesThreshold() throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        let store = SnapshotStore(
            writer: workspace.database.writer, directory: workspace.store.directory, maximumPayloadBytes: 20_000)
        let scan = Self.snapshot(items: 2_000)
        #expect(try SnapshotCodec.encode(scan).payloadBytes > 20_000)
        let saved = try store.save(scan)
        #expect(saved.requestedMinimumBytes == 10_000_000)
        #expect(saved.minimumBytes > 20_000_768)
        #expect(saved.retainedItemCount > 1 && saved.retainedItemCount < 2_001)
        let loaded = try store.load(saved.id)
        #expect(loaded.summary == saved)
        #expect(try SnapshotCodec.encode(loaded).payloadBytes <= 20_000)
        // Exactly the largest items stay, with nothing below the new threshold.
        let largest = scan.entries.dropFirst().map(\.size.allocated).sorted(by: >).prefix(saved.retainedItemCount - 1)
        #expect(loaded.entries.dropFirst().map(\.size.allocated).sorted(by: >) == Array(largest))
        #expect(loaded.entries.dropFirst().allSatisfy { $0.size.allocated >= saved.minimumBytes })
    }

    @Test("Items of equal size stay or go together")
    func keepingLargestTies() {
        let scan = Self.snapshot(items: 3)
        let same = scan.entries[3].size
        let entries = [scan.entries[0], scan.entries[1], scan.entries[2]].map { entry in
            entry.relativePath.isEmpty
                ? entry
                : SnapshotEntry(
                    relativePath: entry.relativePath, kind: entry.kind, size: same,
                    modificationDate: entry.modificationDate, itemCount: 0)
        } + [scan.entries[3]]
        let tied = ScanSnapshot(summary: scan.summary, entries: entries, gaps: scan.gaps)
        let trimmed = tied.keepingLargest(2)
        #expect(trimmed.entries.count == 1)
        #expect(trimmed.summary.minimumBytes == same.allocated + 1)
        #expect(trimmed.invariantViolation() == nil)
        #expect(tied.keepingLargest(3) == tied)
    }

    @Test("A scan whose unreadable locations alone don't fit can't be saved")
    func capFailsOnlyForGaps() throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        let store = SnapshotStore(
            writer: workspace.database.writer, directory: workspace.store.directory, maximumPayloadBytes: 2_000)
        let gaps = (0..<200).map { SnapshotGap(path: "/Users/example/Downloads/Locked \($0)", reason: .notFound) }
        let error = #expect(throws: SnapshotError.self) { try store.save(Self.snapshot(items: 5, gaps: gaps)) }
        guard case .captureFailed? = error else {
            Issue.record("Expected captureFailed, got \(String(describing: error))")
            return
        }
        #expect(workspace.files().isEmpty)
    }

    @Test("Remove all takes every saved scan and its files, and nothing else")
    func removeAll() throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        let store = workspace.store
        try store.save(Self.snapshot())
        try store.save(Self.snapshot(items: 3, volumeID: nil))
        try store.save(Self.snapshot(items: 4, volumeID: "11111111-2222-4333-8444-555555555555"))
        let leftover = store.directory.appendingPathComponent("unknown/." + UUID().uuidString + ".rks.partial")
        try Data("x".utf8).write(to: leftover)
        let foreign = store.directory.appendingPathComponent("unknown/notes.txt")
        try Data("keep".utf8).write(to: foreign)
        let outside = workspace.folder.appendingPathComponent("outside")
        let behindLink = outside.appendingPathComponent(UUID().uuidString + ".rks")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: behindLink)
        try FileManager.default.createSymbolicLink(
            at: store.directory.appendingPathComponent(UUID().uuidString), withDestinationURL: outside)

        #expect(try store.removeAll() == 3)
        #expect(try store.list().isEmpty)
        #expect(workspace.files() == ["unknown/notes.txt"])
        #expect(FileManager.default.fileExists(atPath: behindLink.path))
        // Emptied volume folders go; the one still holding someone's file stays.
        let folders = try FileManager.default.contentsOfDirectory(atPath: store.directory.path).sorted()
        #expect(folders.filter { !$0.hasPrefix(".") }.count == 2)
        #expect(folders.contains("unknown"))
        #expect(try store.removeAll() == 0)
    }

    @Test("A failed index delete leaves the saved scan readable")
    func failedDelete() throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        let snapshot = Self.snapshot()
        try workspace.store.save(snapshot)
        try workspace.database.writer.write { db in
            try db.execute(
                sql: "CREATE TRIGGER keepSnapshot BEFORE DELETE ON savedScan BEGIN SELECT RAISE(ABORT, 'test failure'); END")
        }
        #expect(throws: DatabaseError.self) { try workspace.store.remove(snapshot.summary.id) }
        #expect(try workspace.store.load(snapshot.summary.id) == snapshot)
    }

    @Test(
        "Upgrading keeps the user's rules and cleanup history",
        arguments: ["v3: tray", "v5: running cleanups", "v6: saved scans"])
    func upgradesExistingDatabase(from migration: String) throws {
        let writer = try DatabaseQueue()
        try AppDatabase.migrator.migrate(writer, upTo: migration)
        try writer.write { db in
            try db.execute(
                sql: "INSERT INTO userRule VALUES (?, ?, ?, ?)",
                arguments: [UUID().uuidString, "/Users/example/Keep", "exclude", Date()])
            try db.execute(
                sql: "INSERT INTO cleanup (id, startedAt, finishedAt) VALUES (?, ?, ?)",
                arguments: [UUID().uuidString, Date(), Date()])
            #expect(try !db.tableExists("storageSample"))
        }
        let database = try AppDatabase(writer: writer)
        try database.writer.read { db in
            #expect(try db.tableExists("savedScan") && db.tableExists("storageSample"))
            #expect(try db.tableExists("savedScanRetention"))
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM userRule") == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM cleanup") == 1)
            let applied = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
            #expect(applied.last == "v8: saved-scan retention")
        }
    }
}
