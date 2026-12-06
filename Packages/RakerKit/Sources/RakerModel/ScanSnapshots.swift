import Foundation

/// One item a saved scan kept: the scanned folder itself, or a file or folder that used at
/// least the scan's size threshold. History only: never a cleanup finding.
public struct SnapshotEntry: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case folder, file
        /// A kind saved by a newer Raker that this version doesn't know.
        case other
    }

    /// "" for the scanned folder; otherwise the path below it, "/"-separated.
    public let relativePath: String
    public let kind: Kind
    public let size: SizeEstimate
    /// To the second, as scans record it.
    public let modificationDate: Date
    /// Items below a folder, at any depth; 0 for a file.
    public let itemCount: Int

    public init(
        relativePath: String, kind: Kind, size: SizeEstimate, modificationDate: Date, itemCount: Int
    ) {
        self.relativePath = relativePath
        self.kind = kind
        self.size = size
        self.modificationDate = modificationDate
        self.itemCount = itemCount
    }
}

/// A location the scan couldn't read.
public struct SnapshotGap: Codable, Sendable, Hashable {
    public let path: String
    /// Nil when the scan was saved by a newer Raker that knows a reason this version doesn't.
    public let reason: SkippedLocation.Reason?

    public init(path: String, reason: SkippedLocation.Reason?) {
        self.path = path
        self.reason = reason
    }

    public init(_ location: SkippedLocation) {
        self.init(path: location.path, reason: location.reason)
    }
}

/// What Raker knows about a saved scan without opening its file: counts and the scanned
/// folder's own size, but no path below the folder.
public struct ScanSnapshotSummary: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public let rootPath: String
    /// When the scan finished, to the millisecond.
    public let capturedAt: Date
    /// The scanned volume's UUID in uppercase; nil when the volume reported none or changed
    /// during the scan.
    public let volumeID: String?
    /// The size threshold that was asked for.
    public let requestedMinimumBytes: UInt64
    /// The threshold the saved scan uses: the requested one, or higher when the scan had to be
    /// trimmed to fit `ScanSnapshot.maximumPayloadBytes`.
    public let minimumBytes: UInt64
    public let scannedItemCount: Int
    public let retainedItemCount: Int
    public let rootSize: SizeEstimate
    public let crossesMountPoints: Bool
    /// Locations the scan couldn't read.
    public let gapCount: Int
    /// Items whose attributes couldn't be read, though their folder could.
    public let unmeasuredCount: Int

    public init(
        id: UUID = UUID(), rootPath: String, capturedAt: Date, volumeID: String?,
        requestedMinimumBytes: UInt64? = nil, minimumBytes: UInt64, scannedItemCount: Int,
        retainedItemCount: Int, rootSize: SizeEstimate, crossesMountPoints: Bool = false, gapCount: Int = 0,
        unmeasuredCount: Int = 0
    ) {
        self.id = id
        self.rootPath = rootPath
        self.capturedAt = capturedAt
        self.volumeID = volumeID
        self.requestedMinimumBytes = requestedMinimumBytes ?? minimumBytes
        self.minimumBytes = minimumBytes
        self.scannedItemCount = scannedItemCount
        self.retainedItemCount = retainedItemCount
        self.rootSize = rootSize
        self.crossesMountPoints = crossesMountPoints
        self.gapCount = gapCount
        self.unmeasuredCount = unmeasuredCount
    }
}

/// A saved scan: the scanned folder and every file and folder at or above the threshold, with
/// the locations that couldn't be read. The file format is `SnapshotFileV1` in Persistence;
/// these types are Codable only for the command line's JSON output.
public struct ScanSnapshot: Codable, Sendable, Hashable {
    /// The most one saved scan may hold, measured as its uncompressed contents: 64 MB.
    public static let maximumPayloadBytes = 64_000_000

    public let summary: ScanSnapshotSummary
    /// The scanned folder first, then everything else in the UTF-8 byte order of its path.
    public let entries: [SnapshotEntry]
    public let gaps: [SnapshotGap]
    /// Absolute paths of items whose attributes couldn't be read, though their folder could.
    public let unmeasuredPaths: [String]

    public init(
        summary: ScanSnapshotSummary, entries: [SnapshotEntry], gaps: [SnapshotGap] = [],
        unmeasuredPaths: [String] = []
    ) {
        self.summary = summary
        self.entries = entries
        self.gaps = gaps
        self.unmeasuredPaths = unmeasuredPaths
    }

    /// What's inconsistent about this saved scan, or nil when nothing is. Paths are checked as
    /// UTF-8 bytes: a "/" followed by a combining mark is one Character, so splitting text
    /// could hide a ".." component.
    public func invariantViolation() -> String? {
        let rootPath = summary.rootPath.utf8
        guard rootPath.first == UInt8(ascii: "/"), summary.rootPath == "/" || Self.isPlainRelativePath(rootPath.dropFirst())
        else { return "the scanned folder's path isn't a plain absolute path" }
        let time = summary.capturedAt.timeIntervalSince1970
        guard time.isFinite, time >= 0 else { return "the time of the scan is invalid" }
        if let volume = summary.volumeID, UUID(uuidString: volume)?.uuidString != volume {
            return "the volume identifier isn't an uppercase UUID"
        }
        guard summary.requestedMinimumBytes <= summary.minimumBytes else { return "the threshold is below the one asked for" }
        guard let root = entries.first, root.relativePath.isEmpty, root.kind == .folder, root.size == summary.rootSize
        else { return "the first item isn't the scanned folder" }
        guard summary.retainedItemCount == entries.count, summary.scannedItemCount >= entries.count,
            summary.gapCount == gaps.count, summary.unmeasuredCount == unmeasuredPaths.count
        else { return "the counts don't match the items" }
        for (position, entry) in entries.enumerated() {
            guard entry.itemCount >= 0, entry.modificationDate.timeIntervalSince1970.isFinite else {
                return "an item's count or date is invalid"
            }
            guard position > 0 else { continue }
            guard Self.isPlainRelativePath(entry.relativePath.utf8) else { return "an item's path isn't a plain relative path" }
            guard entry.size.allocated >= summary.minimumBytes else { return "an item is below the threshold" }
            // Sorted by bytes, so a repeated path shows up as a pair out of order, and two
            // spellings of the same text stay two items.
            guard entries[position - 1].relativePath.utf8.lexicographicallyPrecedes(entry.relativePath.utf8) else {
                return "items repeat or aren't in byte order"
            }
        }
        for path in gaps.map(\.path) + unmeasuredPaths where path.utf8.first != UInt8(ascii: "/") || path.utf8.contains(0) {
            return "an unreadable location's path isn't absolute"
        }
        return nil
    }

    /// The same scan with the threshold raised so that at most `count` items besides the
    /// scanned folder remain. Items of equal size stay or go together, and a folder is never
    /// smaller than what it holds, so every kept item's folders stay too.
    public func keepingLargest(_ count: Int) -> ScanSnapshot {
        let others = entries.dropFirst()
        guard others.count > count else { return self }
        // The largest size that has to go; only larger items stay.
        let cut = others.map(\.size.allocated).sorted(by: >)[max(0, count)]
        let threshold = max(summary.minimumBytes, cut == .max ? .max : cut + 1)
        let kept = [entries[0]] + others.filter { $0.size.allocated >= threshold }
        let trimmed = ScanSnapshotSummary(
            id: summary.id, rootPath: summary.rootPath, capturedAt: summary.capturedAt, volumeID: summary.volumeID,
            requestedMinimumBytes: summary.requestedMinimumBytes, minimumBytes: threshold,
            scannedItemCount: summary.scannedItemCount, retainedItemCount: kept.count, rootSize: summary.rootSize,
            crossesMountPoints: summary.crossesMountPoints, gapCount: summary.gapCount,
            unmeasuredCount: summary.unmeasuredCount)
        return ScanSnapshot(summary: trimmed, entries: kept, gaps: gaps, unmeasuredPaths: unmeasuredPaths)
    }

    /// "/"-separated components with none empty, "." or "..", and no NUL byte.
    static func isPlainRelativePath<Path: Collection<UInt8>>(_ path: Path) -> Bool {
        !path.contains(0)
            && path.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).allSatisfy { component in
                !component.isEmpty && !component.elementsEqual([UInt8(ascii: ".")])
                    && !component.elementsEqual([UInt8(ascii: "."), UInt8(ascii: ".")])
            }
    }
}

/// Why a scan couldn't be saved or a saved scan couldn't be opened.
public enum SnapshotError: Error, Equatable, Sendable, LocalizedError {
    /// The scan was stopped before it finished.
    case incompleteScan
    /// A finished scan couldn't be saved; the text says why.
    case captureFailed(String)
    /// No saved scan has this identifier.
    case unknownID
    /// The saved scan is listed, but its file is gone.
    case fileMissing
    /// The saved scan's file is there but isn't readable as a saved scan.
    case damaged
    /// The saved scan's file uses a format version this Raker can't read.
    case unsupportedVersion(Int)
    /// The saved scan's index record can't be read by this version of Raker.
    case unreadableRecord
    /// A saved scan with this identifier already exists.
    case alreadyExists

    public var errorDescription: String? {
        switch self {
        case .incompleteScan:
            "This scan was stopped before it finished, so it can't be saved. Scan again and let it finish."
        case .captureFailed(let reason): "Raker couldn't save this scan: \(reason)."
        case .unknownID: "There's no saved scan with this identifier."
        case .fileMissing: "This saved scan's file is missing, so it can't be opened. You can remove it."
        case .damaged: "This saved scan's file is damaged and can't be opened. Raker kept it; you can remove it."
        case .unsupportedVersion(let version):
            "This saved scan uses file format \(version), which this version of Raker can't open."
        case .unreadableRecord: "This version of Raker can't read this saved scan's record. You can remove it."
        case .alreadyExists: "A saved scan with this identifier already exists."
        }
    }
}
