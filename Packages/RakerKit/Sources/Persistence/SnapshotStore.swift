import Darwin
import Foundation
import GRDB
import RakerModel

/// A saved scan as the index lists it.
public enum SavedScan: Sendable, Hashable, Identifiable {
    case readable(ScanSnapshotSummary)
    /// An index row this version of Raker can't interpret. It can still be removed by `id`.
    case unreadable(id: String, rootPath: String?, capturedAt: Date?)

    /// The identifier as stored: an uppercase UUID unless the row is damaged.
    public var id: String {
        switch self {
        case .readable(let summary): summary.id.uuidString
        case .unreadable(let id, _, _): id
        }
    }

    public var summary: ScanSnapshotSummary? {
        if case .readable(let summary) = self { summary } else { nil }
    }
}

/// Saved scans: one row per scan in the `savedScan` table, and one file per scan in
/// `<directory>/<volume UUID or "unknown">/<scan UUID>.rks`. The table decides what exists; a
/// file without a row is a leftover. Nothing here opens, changes or removes the scanned files.
public struct SnapshotStore: Sendable {
    let writer: any DatabaseWriter
    public let directory: URL
    /// How old a file without a row must be to count as a leftover. A younger one may be a
    /// save in progress in another process, between its rename and its row.
    let leftoverAge: TimeInterval
    /// The most one saved scan may hold; tests lower it.
    let maximumPayloadBytes: Int

    init(
        writer: any DatabaseWriter, directory: URL, leftoverAge: TimeInterval = 600,
        maximumPayloadBytes: Int = ScanSnapshot.maximumPayloadBytes
    ) {
        self.writer = writer
        self.directory = directory
        self.leftoverAge = leftoverAge
        self.maximumPayloadBytes = maximumPayloadBytes
    }

    /// Every saved scan, newest first. A row this version can't read is listed as unreadable
    /// instead of hiding the others.
    public func list(rootPath: String? = nil) throws -> [SavedScan] {
        try writer.read { db in
            let rows =
                if let rootPath {
                    try Row.fetchAll(
                        db, sql: "SELECT * FROM savedScan WHERE rootPath = ? ORDER BY capturedAtMs DESC, id",
                        arguments: [rootPath])
                } else {
                    try Row.fetchAll(db, sql: "SELECT * FROM savedScan ORDER BY capturedAtMs DESC, id")
                }
            return rows.map(SavedScanRow.listing(from:))
        }
    }

    /// Saves a scan: its file first, written durably under a temporary name in its folder and
    /// renamed into place, then its row. If the row can't be written or committed, the file is
    /// removed again. The database isn't held while the file is written.
    ///
    /// A scan whose encoded contents exceed the limit keeps only its largest items: the
    /// threshold goes up until it fits, and the returned summary says which threshold was used.
    @discardableResult
    public func save(_ scan: ScanSnapshot) throws -> ScanSnapshotSummary {
        if let problem = scan.invariantViolation() { throw SnapshotError.captureFailed(problem) }
        var snapshot = scan
        var encoded = try SnapshotCodec.encode(snapshot)
        while encoded.payloadBytes > maximumPayloadBytes {
            let others = snapshot.entries.count - 1
            guard others > 0 else {
                throw SnapshotError.captureFailed("the locations it couldn't read don't fit in one saved scan")
            }
            // The items take most of the space: keep the share that fits, with some room.
            let share = Double(maximumPayloadBytes) / Double(encoded.payloadBytes)
            snapshot = snapshot.keepingLargest(min(others - 1, Int(Double(others) * share * 0.9)))
            encoded = try SnapshotCodec.encode(snapshot)
        }
        let row = try SavedScanRow(snapshot.summary)
        let id = snapshot.summary.id.uuidString
        let exists = try writer.read { db in
            try Bool.fetchOne(db, sql: "SELECT 1 FROM savedScan WHERE id = ?", arguments: [id]) ?? false
        }
        guard !exists else { throw SnapshotError.alreadyExists }
        let file = fileURL(for: snapshot.summary)
        try Self.createPrivateFolder(directory)
        try Self.createPrivateFolder(file.deletingLastPathComponent())
        try DurableFile.write(encoded.data, to: file, temporaryName: Self.partialFileName(id))
        do {
            try writer.write { db in try row.insert(db) }
        } catch {
            unlink(file.path)
            if let error = error as? DatabaseError, error.extendedResultCode == .SQLITE_CONSTRAINT_PRIMARYKEY {
                throw SnapshotError.alreadyExists
            }
            throw error
        }
        return snapshot.summary
    }

    /// Opens a saved scan, checking its file against its index row.
    public func load(_ id: UUID) throws -> ScanSnapshot {
        let row = try writer.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM savedScan WHERE id = ?", arguments: [id.uuidString])
        }
        guard let row else { throw SnapshotError.unknownID }
        guard let summary = SavedScanRow.summary(from: row) else { throw SnapshotError.unreadableRecord }
        let snapshot = try SnapshotCodec.decode(readFile(at: fileURL(for: summary)))
        guard snapshot.summary == summary else { throw SnapshotError.damaged }
        return snapshot
    }

    public func remove(_ id: UUID) throws {
        try remove(id: id.uuidString)
    }

    /// Removes one saved scan by its stored identifier without reading its row or its file,
    /// so a damaged record can still go.
    public func remove(id: String) throws {
        let removed = try writer.write { db in
            try db.execute(sql: "DELETE FROM savedScan WHERE id = ?", arguments: [id])
            return db.changesCount
        }
        guard removed > 0 else { throw SnapshotError.unknownID }
        removeFile(of: id)
    }

    /// Removes every saved scan: all rows, then every file this store writes, whatever its
    /// age, and the emptied volume folders. Files with other names and anything behind a link
    /// stay. Returns how many saved scans were removed.
    @discardableResult
    public func removeAll() throws -> Int {
        let removed = try writer.write { db in
            try db.execute(sql: "DELETE FROM savedScan")
            return db.changesCount
        }
        for folder in volumeFolders() {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names where Self.scanID(fileName: name) != nil || Self.scanID(partialFileName: name) != nil {
                let path = folder.appendingPathComponent(name).path
                var status = stat()
                if lstat(path, &status) == 0, status.st_mode & S_IFMT == S_IFREG { unlink(path) }
            }
            rmdir(folder.path)
        }
        return removed
    }

    public func fileURL(for summary: ScanSnapshotSummary) -> URL {
        directory.appendingPathComponent(summary.volumeID ?? Self.unknownVolumeFolder, isDirectory: true)
            .appendingPathComponent(Self.fileName(summary.id.uuidString))
    }

    /// Removes what a crash or a failed save can leave: files that no row lists, and unfinished
    /// temporary files. Only names this store writes, only in its volume folders, never through
    /// links, and only once they're `leftoverAge` old. Empty folders stay: removing one could
    /// race a save that has just created it. Best effort: anything it can't remove waits for
    /// the next time the store opens.
    func removeLeftovers(now: Date = Date()) {
        guard let indexed = try? writer.read({ db in Set(try String.fetchAll(db, sql: "SELECT id FROM savedScan")) })
        else { return }
        for folder in volumeFolders() {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { continue }
            for name in names {
                if let id = Self.scanID(fileName: name) {
                    guard !indexed.contains(id) else { continue }
                } else if Self.scanID(partialFileName: name) == nil {
                    continue
                }
                let path = folder.appendingPathComponent(name).path
                var status = stat()
                guard lstat(path, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
                    now.timeIntervalSince1970 - TimeInterval(status.st_mtimespec.tv_sec) >= leftoverAge
                else { continue }
                unlink(path)
            }
        }
    }

    // MARK: - Files

    static let unknownVolumeFolder = "unknown"

    static func fileName(_ id: String) -> String { id + ".rks" }
    static func partialFileName(_ id: String) -> String { "." + id + ".rks.partial" }

    /// The scan identifier in a file name this store writes, or nil for any other name.
    static func scanID(fileName name: String) -> String? {
        guard name.hasSuffix(".rks") else { return nil }
        let id = String(name.dropLast(4))
        return isUppercaseUUID(id) ? id : nil
    }

    static func scanID(partialFileName name: String) -> String? {
        guard name.hasPrefix("."), name.hasSuffix(".rks.partial") else { return nil }
        let id = String(name.dropFirst().dropLast(12))
        return isUppercaseUUID(id) ? id : nil
    }

    /// Creates a folder only the user can open, or makes an existing one so. Refuses a link.
    static func createPrivateFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var status = stat()
        guard lstat(url.path, &status) == 0 else { throw DurableFile.lastError() }
        guard status.st_mode & S_IFMT == S_IFDIR else { throw POSIXError(.ENOTDIR) }
        if status.st_mode & 0o077 != 0, chmod(url.path, 0o700) != 0 { throw DurableFile.lastError() }
    }

    /// The only identifiers this store writes, for scans and volume folders alike.
    static func isUppercaseUUID(_ text: some StringProtocol) -> Bool {
        UUID(uuidString: String(text))?.uuidString == String(text)
    }

    /// The volume folders this store writes: named with an uppercase UUID or "unknown", and
    /// real folders rather than links.
    func volumeFolders() -> [URL] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names.filter { $0 == Self.unknownVolumeFolder || Self.isUppercaseUUID($0) }.map {
            directory.appendingPathComponent($0, isDirectory: true)
        }.filter { folder in
            var status = stat()
            return lstat(folder.path, &status) == 0 && status.st_mode & S_IFMT == S_IFDIR
        }
    }

    /// Removes one saved scan's file from whichever volume folder holds it. If that fails,
    /// the file is a leftover that no row lists.
    func removeFile(of id: String) {
        guard Self.isUppercaseUUID(id) else { return }
        for folder in volumeFolders() {
            unlink(folder.appendingPathComponent(Self.fileName(id)).path)
        }
    }

    /// Reads a whole file, refusing links and anything larger than a saved scan can be.
    func readFile(at url: URL) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            let code = errno
            if code == ENOENT { throw SnapshotError.fileMissing }
            if code == ELOOP { throw SnapshotError.damaged }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard status.st_mode & S_IFMT == S_IFREG, status.st_size <= SnapshotCodec.maximumFileBytes else {
            throw SnapshotError.damaged
        }
        var data = Data(count: Int(status.st_size))
        var offset = 0
        while offset < data.count {
            let count = data.withUnsafeMutableBytes { buffer in
                Darwin.read(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
            }
            if count < 0, errno == EINTR { continue }
            if count < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            // The file shrank while being read.
            if count == 0 { throw SnapshotError.damaged }
            offset += count
        }
        return data
    }
}

/// The `savedScan` row of one saved scan: scalars only, so listing and removing never need
/// the file format.
struct SavedScanRow {
    private let arguments: StatementArguments

    /// Throws `captureFailed` for a value SQLite's signed 64-bit integers can't hold.
    init(_ summary: ScanSnapshotSummary) throws {
        func integer(_ value: UInt64) throws -> Int64 {
            guard let integer = Int64(exactly: value) else {
                throw SnapshotError.captureFailed("a size is too large to record")
            }
            return integer
        }
        guard let milliseconds = Int64(exactly: (summary.capturedAt.timeIntervalSince1970 * 1_000).rounded()) else {
            throw SnapshotError.captureFailed("its time can't be recorded")
        }
        arguments = [
            summary.id.uuidString, summary.rootPath, milliseconds, summary.volumeID,
            try integer(summary.requestedMinimumBytes), try integer(summary.minimumBytes), summary.scannedItemCount,
            summary.retainedItemCount, try integer(summary.rootSize.logical), try integer(summary.rootSize.allocated),
            try summary.rootSize.reclaimable.map(integer), summary.crossesMountPoints ? 1 : 0, summary.gapCount,
            summary.unmeasuredCount,
        ]
    }

    func insert(_ db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO savedScan (id, rootPath, capturedAtMs, volumeId, requestedMinimumBytes, minimumBytes,
                    scannedItemCount, retainedItemCount, rootLogicalBytes, rootAllocatedBytes, rootReclaimableBytes,
                    crossesMountPoints, gapCount, unmeasuredCount)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: arguments)
    }

    static func listing(from row: Row) -> SavedScan {
        if let summary = summary(from: row) { return .readable(summary) }
        return .unreadable(
            id: text(row, "id") ?? "", rootPath: text(row, "rootPath"),
            capturedAt: integer(row, "capturedAtMs").map { Date(timeIntervalSince1970: Double($0) / 1_000) })
    }

    /// The summary in a row, or nil when a value is missing, of the wrong type or out of range.
    static func summary(from row: Row) -> ScanSnapshotSummary? {
        func count(_ column: String) -> Int? { integer(row, column).flatMap { $0 >= 0 ? Int(exactly: $0) : nil } }
        func bytes(_ column: String) -> UInt64? { integer(row, column).flatMap(UInt64.init(exactly:)) }
        guard let idText = text(row, "id"), SnapshotStore.isUppercaseUUID(idText), let id = UUID(uuidString: idText),
            let rootPath = text(row, "rootPath"), rootPath.hasPrefix("/"),
            let milliseconds = integer(row, "capturedAtMs"), milliseconds >= 0,
            let requested = bytes("requestedMinimumBytes"), let minimum = bytes("minimumBytes"), requested <= minimum,
            let scanned = count("scannedItemCount"), let retained = count("retainedItemCount"),
            retained >= 1, retained <= scanned,
            let logical = bytes("rootLogicalBytes"), let allocated = bytes("rootAllocatedBytes"),
            let crosses = integer(row, "crossesMountPoints"), crosses == 0 || crosses == 1,
            let gaps = count("gapCount"), let unmeasured = count("unmeasuredCount"),
            let volumeValue = value(row, "volumeId"), let reclaimableValue = value(row, "rootReclaimableBytes")
        else { return nil }
        var volume: String?
        if !volumeValue.isNull {
            guard let text = String.fromDatabaseValue(volumeValue), SnapshotStore.isUppercaseUUID(text) else { return nil }
            volume = text
        }
        var reclaimable: UInt64?
        if !reclaimableValue.isNull {
            guard let stored = Int64.fromDatabaseValue(reclaimableValue).flatMap(UInt64.init(exactly:)) else { return nil }
            reclaimable = stored
        }
        return ScanSnapshotSummary(
            id: id, rootPath: rootPath, capturedAt: Date(timeIntervalSince1970: Double(milliseconds) / 1_000),
            volumeID: volume, requestedMinimumBytes: requested, minimumBytes: minimum, scannedItemCount: scanned,
            retainedItemCount: retained,
            rootSize: SizeEstimate(logical: logical, allocated: allocated, reclaimable: reclaimable),
            crossesMountPoints: crosses == 1, gapCount: gaps, unmeasuredCount: unmeasured)
    }

    /// The stored value, NULL included; nil only when the column is missing. Asking GRDB for a
    /// DatabaseValue never fails, so a damaged row can't crash the read.
    private static func value(_ row: Row, _ column: String) -> DatabaseValue? {
        row.hasColumn(column) ? (row[column] as DatabaseValue) : nil
    }
    private static func text(_ row: Row, _ column: String) -> String? {
        value(row, column).flatMap(String.fromDatabaseValue)
    }
    private static func integer(_ row: Row, _ column: String) -> Int64? {
        value(row, column).flatMap(Int64.fromDatabaseValue)
    }
}
