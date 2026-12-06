import CryptoKit
import FileSystemKit
import Foundation
import RakerModel
import Testing

@testable import Persistence
@testable import ScanEngine
@testable import SpaceIndex

@Suite("Saved scans")
struct SnapshotTests {
    private func fixture() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "raker-snapshot-" + UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("docs"), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 32_000).write(
            to: directory.appendingPathComponent("docs/report.bin"))
        try Data([1]).write(to: directory.appendingPathComponent("small.txt"))
        return directory.resolvingSymlinksInPath()
    }

    /// Raker's own state for a test: a folder of its own, never inside the scanned folder.
    private func stateFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("raker-state-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Every item under `root` with its kind, size, permissions, dates and, for files, the
    /// SHA-256 of its contents; read through a path that doesn't follow links.
    private func inventory(of root: URL) throws -> [String] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .attributeModificationDateKey]
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return [] }
        var lines: [String] = []
        for case let url as URL in walker {
            let values = try url.resourceValues(forKeys: Set(keys))
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            var line = "\(url.path.dropFirst(root.path.count)) dir=\(values.isDirectory ?? false) "
                + "size=\(values.fileSize ?? -1) mode=\(attributes[.posixPermissions] ?? "") "
                + "modified=\(values.contentModificationDate?.timeIntervalSince1970 ?? 0) "
                + "changed=\(values.attributeModificationDate?.timeIntervalSince1970 ?? 0)"
            if values.isDirectory != true {
                line += " sha256=\(SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined())"
            }
            lines.append(line)
        }
        return lines.sorted()
    }

    @Test("Saving, reading and removing a scan never touches the scanned folder")
    func roundTrip() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = try stateFolder()
        defer { try? FileManager.default.removeItem(at: state) }
        let report = try await ScanEngine().scan(ScanScope(path: root.path))
        let before = try inventory(of: root)
        #expect(before.count == 3)
        let snapshot = try SnapshotCapture.make(report, minimumBytes: 16_000)
        #expect(snapshot.entries.map(\.relativePath) == ["", "docs", "docs/report.bin"])
        #expect(snapshot.summary.scannedItemCount == 4)
        #expect(snapshot.summary.retainedItemCount == 3)
        let url = state.appendingPathComponent("raker.sqlite")
        let files = state.appendingPathComponent("Snapshots")
        let database = try AppDatabase.open(at: url)
        let store = database.snapshots(directory: files)
        try store.save(snapshot)
        let encoded = try Data(contentsOf: store.fileURL(for: snapshot.summary))
        #expect(encoded.starts(with: Data("RAKERSNP".utf8)))
        let reopened = try AppDatabase.open(at: url).snapshots(directory: files)
        #expect(try reopened.list() == [.readable(snapshot.summary)])
        let loaded = try reopened.load(snapshot.summary.id)
        #expect(loaded.summary == snapshot.summary)
        #expect(loaded.entries == snapshot.entries)
        #expect(throws: SnapshotError.alreadyExists) { try store.save(snapshot) }
        try store.remove(snapshot.summary.id)
        #expect(try store.list().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: store.fileURL(for: snapshot.summary).path))
        #expect(try inventory(of: root) == before)
    }

    @Test("The volume and the time come from the scan, not from when it's saved")
    func scanFacts() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let before = Date()
        let report = try await ScanEngine().scan(ScanScope(path: root.path))
        let after = Date()
        let volume = try #require(report.volumeID)
        #expect(volume == UUID(uuidString: volume)?.uuidString)
        #expect(volume == VolumeInfo.identifier(containing: root.path))
        #expect(report.finishedAt >= before && report.finishedAt <= after)

        let snapshot = try SnapshotCapture.make(report)
        #expect(snapshot.summary.volumeID == volume)
        #expect(abs(snapshot.summary.capturedAt.timeIntervalSince(report.finishedAt)) < 0.001)

        // Saved a day later: still the observation's time and volume, never a fresh lookup.
        let observed = Date(timeIntervalSince1970: 1_780_000_000.123_456)
        let earlier = ScanReport(
            scope: report.scope, tree: report.tree, duration: report.duration, completed: true,
            finishedAt: observed, volumeID: nil)
        let later = try SnapshotCapture.make(earlier)
        #expect(later.summary.volumeID == nil)
        #expect(later.summary.capturedAt == Date(timeIntervalSince1970: 1_780_000_000.123))
    }

    @Test("A name that starts with a combining mark keeps it")
    func combiningMark() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "\u{301}big.bin"
        try Data(repeating: 2, count: 32_000).write(to: root.appendingPathComponent(name))
        let report = try await ScanEngine().scan(ScanScope(path: root.path))
        let snapshot = try SnapshotCapture.make(report, minimumBytes: 16_000)
        let paths = snapshot.entries.map { Array($0.relativePath.utf8) }
        #expect(paths.contains(Array(name.utf8)))
        #expect(paths.contains(Array("docs/report.bin".utf8)))
    }

    @Test("Names that differ only in Unicode normalization stay two items")
    func normalizationTwins() throws {
        // APFS refuses such twins in one folder, but network and FAT volumes can hold both.
        let composed = "caf\u{E9}.mov"
        let decomposed = "cafe\u{301}.mov"
        let tree = Self.flatTree(root: "/Volumes/Share", files: [composed, decomposed], size: 20_000_000)
        let report = ScanReport(scope: ScanScope(path: tree.rootPath), tree: tree, duration: .zero, completed: true)
        let snapshot = try SnapshotCapture.make(report)
        let expected = [""] + [composed, decomposed].sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        #expect(snapshot.entries.map { Array($0.relativePath.utf8) } == expected.map { Array($0.utf8) })
        let reread = try SnapshotCodec.decode(SnapshotCodec.encode(snapshot).data)
        #expect(reread.entries.map { Array($0.relativePath.utf8) } == expected.map { Array($0.utf8) })
    }

    @Test("Capture raises the threshold for items that couldn't fit, instead of failing")
    func captureBudget() throws {
        let names = (0..<5_000).map { String(format: "clip-%05d.mov", $0) }
        let tree = Self.flatTree(root: "/Volumes/Archive", files: names, size: 20_000_000)
        let report = ScanReport(scope: ScanScope(path: tree.rootPath), tree: tree, duration: .zero, completed: true)
        let roomy = try SnapshotCapture.make(report)
        #expect(roomy.entries.count == 5_001)
        #expect(roomy.summary.minimumBytes == roomy.summary.requestedMinimumBytes)
        // Equal sizes stay or go together, so a budget too small for all of them keeps none.
        let tight = try SnapshotCapture.make(report, payloadBudget: 50_000)
        #expect(tight.entries.count == 1)
        #expect(tight.summary.minimumBytes == 20_000_001)
        #expect(tight.summary.requestedMinimumBytes == SnapshotCapture.defaultMinimumBytes)
        #expect(tight.invariantViolation() == nil)
    }

    /// A root folder holding `files`, each `size` bytes, built without touching the disk.
    static func flatTree(root: String, files: [String], size: UInt64) -> SizeTree {
        var nameBytes = Array(root.utf8)
        var offsets: [UInt32] = [0]
        var lengths: [UInt16] = [UInt16(root.utf8.count)]
        for name in files {
            offsets.append(UInt32(nameBytes.count))
            lengths.append(UInt16(name.utf8.count))
            nameBytes += Array(name.utf8)
        }
        let others = files.count
        let sizes = [size * UInt64(others)] + Array(repeating: size, count: others)
        return SizeTree(
            rootPath: root, nameBytes: nameBytes, nameOffsets: offsets, nameLengths: lengths,
            parents: [.max] + Array(repeating: 0, count: others),
            childStarts: [1] + Array(repeating: 0, count: others),
            childCounts: [UInt32(others)] + Array(repeating: 0, count: others),
            kinds: [.directory] + Array(repeating: .file, count: others),
            flags: Array(repeating: [], count: others + 1), logical: sizes, allocated: sizes, reclaimable: sizes,
            modificationTimes: Array(repeating: 1_700_000_000, count: others + 1),
            descendants: [UInt32(others)] + Array(repeating: 0, count: others), skipped: [])
    }

    @Test("A stopped traversal never becomes a baseline")
    func incomplete() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let report = try await ScanEngine().scan(ScanScope(path: root.path))
        let stopped = ScanReport(
            scope: report.scope, tree: report.tree, duration: report.duration, completed: false)
        #expect(throws: SnapshotError.incompleteScan) { try SnapshotCapture.make(stopped) }
    }

    @Test("Keeps the root below the threshold and carries named gaps")
    func sparseRoot() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let report = try await ScanEngine().scan(ScanScope(path: root.path))
        let snapshot = try SnapshotCapture.make(report, minimumBytes: .max)
        #expect(snapshot.entries.count == 1)
        #expect(snapshot.entries[0].relativePath.isEmpty)
        #expect(snapshot.entries[0].size == report.tree.size(of: report.tree.root))
        #expect(snapshot.gaps == report.skipped.map(SnapshotGap.init))
        #expect(try SnapshotCodec.decode(SnapshotCodec.encode(snapshot).data) == snapshot)
    }

    @Test("Refuses corrupt, truncated, oversized and future-version data")
    func corruptPayloads() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = try SnapshotCapture.make(await ScanEngine().scan(ScanScope(path: root.path)))
        let encoded = try SnapshotCodec.encode(snapshot).data
        let padded = Data(repeating: 0, count: 60) + encoded
        #expect(try SnapshotCodec.decode(padded[60...]) == snapshot)
        for length in [0, 8, 20, 49, encoded.count - 3] {
            #expect(throws: SnapshotError.damaged) { try SnapshotCodec.decode(Data(encoded.prefix(length))) }
        }
        var corrupt = encoded
        corrupt[20] ^= 1
        #expect(throws: SnapshotError.damaged) { try SnapshotCodec.decode(corrupt) }
        corrupt = encoded
        corrupt[8] = 99
        #expect(throws: SnapshotError.unsupportedVersion(99)) { try SnapshotCodec.decode(corrupt) }
        corrupt = encoded
        for index in 10..<18 { corrupt[index] = 255 }
        #expect(throws: SnapshotError.damaged) { try SnapshotCodec.decode(corrupt) }
    }

    @Test("A saved scan whose file is gone can still be removed, and the scanned folder stays")
    func missingFile() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = try SnapshotCapture.make(await ScanEngine().scan(ScanScope(path: root.path)))
        let before = try inventory(of: root)
        let state = try stateFolder()
        defer { try? FileManager.default.removeItem(at: state) }
        let store = try AppDatabase.inMemory().snapshots(directory: state.appendingPathComponent("Snapshots"))
        try store.save(snapshot)
        try FileManager.default.removeItem(at: store.fileURL(for: snapshot.summary))
        #expect(throws: SnapshotError.fileMissing) { try store.load(snapshot.summary.id) }
        #expect(try store.list().count == 1)
        try store.remove(snapshot.summary.id)
        #expect(try store.list().isEmpty)
        #expect(try inventory(of: root) == before)
    }

    @Test("Malformed relative paths are refused even before encoding")
    func pathValidation() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = try SnapshotCapture.make(
            await ScanEngine().scan(ScanScope(path: root.path)), minimumBytes: 0)
        for path in ["../outside", "/absolute", "docs//report", "docs/./report", "../\u{301}outside", "docs/\0"] {
            var entries = snapshot.entries
            entries[1] = SnapshotEntry(
                relativePath: path, kind: .file, size: entries[1].size,
                modificationDate: entries[1].modificationDate, itemCount: 0)
            let invalid = ScanSnapshot(summary: snapshot.summary, entries: entries)
            #expect(invalid.invariantViolation() != nil)
            let state = try stateFolder()
            defer { try? FileManager.default.removeItem(at: state) }
            let store = try AppDatabase.inMemory().snapshots(directory: state.appendingPathComponent("Snapshots"))
            let error = #expect(throws: SnapshotError.self) { try store.save(invalid) }
            guard case .captureFailed? = error else {
                Issue.record("Expected captureFailed, got \(String(describing: error))")
                continue
            }
        }
    }
}
