import Foundation

/// A bounded historical view of a folder scan, never a cleanup plan.
public struct SnapshotEntry: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable { case folder, file }

    /// Empty for the scanned root; otherwise relative to that root.
    public let relativePath: String
    public let kind: Kind
    public let size: SizeEstimate
    public let modificationDate: Date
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

public struct ScanSnapshotSummary: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public let rootPath: String
    public let capturedAt: Date
    public let volumeID: String?
    public let minimumBytes: UInt64
    public let scannedItemCount: Int
    public let retainedItemCount: Int
    public let rootSize: SizeEstimate
    public let skipped: [SkippedLocation]
    public let crossesMountPoints: Bool
    /// Entries whose attributes were not readable, even if the surrounding directory was.
    public let unmeasuredPaths: [String]

    public init(
        id: UUID = UUID(), rootPath: String, capturedAt: Date, volumeID: String?, minimumBytes: UInt64,
        scannedItemCount: Int, retainedItemCount: Int, rootSize: SizeEstimate,
        skipped: [SkippedLocation], crossesMountPoints: Bool = false, unmeasuredPaths: [String] = []
    ) {
        self.id = id
        self.rootPath = rootPath
        self.capturedAt = capturedAt
        self.volumeID = volumeID
        self.minimumBytes = minimumBytes
        self.scannedItemCount = scannedItemCount
        self.retainedItemCount = retainedItemCount
        self.rootSize = rootSize
        self.skipped = skipped
        self.crossesMountPoints = crossesMountPoints
        self.unmeasuredPaths = unmeasuredPaths
    }
}

public struct ScanSnapshot: Codable, Sendable {
    public let summary: ScanSnapshotSummary
    public let entries: [SnapshotEntry]

    public init(summary: ScanSnapshotSummary, entries: [SnapshotEntry]) {
        self.summary = summary
        self.entries = entries
    }

    /// Validates decoded history before any path is displayed or compared. Paths are checked
    /// as UTF-8 bytes: a "/" followed by a combining mark is one Character, so splitting text
    /// could hide a ".." component.
    public func validate() throws {
        let root = summary.rootPath.utf8
        guard root.first == UInt8(ascii: "/"),
            summary.rootPath == "/" || Self.isPlainRelativePath(root.dropFirst()),
            summary.capturedAt.timeIntervalSince1970.isFinite,
            summary.scannedItemCount >= entries.count,
            summary.retainedItemCount == entries.count, !entries.isEmpty,
            entries.count <= 200_000,
            entries.first?.relativePath == "", entries.first?.kind == .folder,
            entries.first?.size == summary.rootSize
        else { throw SnapshotError.invalidData }
        for (position, entry) in entries.enumerated() {
            guard entry.itemCount >= 0, entry.modificationDate.timeIntervalSince1970.isFinite,
                position == 0
                    || (Self.isPlainRelativePath(entry.relativePath.utf8)
                        && entry.size.allocated >= summary.minimumBytes
                        // Sorted by bytes, so a repeated path shows up as a pair out of order,
                        // and two spellings of the same text stay two items.
                        && entries[position - 1].relativePath.utf8.lexicographicallyPrecedes(entry.relativePath.utf8))
            else { throw SnapshotError.invalidData }
        }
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

public enum SnapshotError: Error, LocalizedError, Sendable {
    case incompleteScan, tooLarge, invalidData, unsupportedVersion, missing, alreadyExists

    public var errorDescription: String? {
        switch self {
        case .incompleteScan:
            "A stopped scan cannot become a historical baseline. Finish the scan first."
        case .tooLarge: "This historical view is too large. Choose a higher minimum size."
        case .invalidData:
            "The saved scan is damaged or invalid. It has been kept, but cannot be opened."
        case .unsupportedVersion: "This saved scan needs a different version of Raker."
        case .missing: "The saved scan file is missing. Run another scan to create a new baseline."
        case .alreadyExists: "A saved scan with this identifier already exists."
        }
    }
}
