import Foundation
import RakerModel

// The saved-scan file format, version 1.
//
// These types are the format, so they never change: don't rename, remove or retype a field or
// a key. New values of the open enumerations (kinds, reasons, areas) are fine, because an older
// Raker reads them as unknown. Any other change needs new types and a new version number in
// `SnapshotCodec`, and Raker keeps reading version 1 files through these types. The golden file
// in PersistenceTests must keep decoding.

/// The payload of a version 1 file: one saved scan.
struct SnapshotFileV1: Codable, Equatable {
    var id: String
    var rootPath: String
    var capturedAtMilliseconds: Int64
    var volumeID: String?
    var requestedMinimumBytes: UInt64
    var minimumBytes: UInt64
    var scannedItemCount: UInt64
    var crossesMountPoints: Bool
    var entries: [EntryV1]
    var gaps: [GapV1]
    var unmeasuredPaths: [String]

    enum CodingKeys: String, CodingKey {
        case id = "id"
        case rootPath = "root"
        case capturedAtMilliseconds = "capturedAtMs"
        case volumeID = "volume"
        case requestedMinimumBytes = "requestedMinimum"
        case minimumBytes = "minimum"
        case scannedItemCount = "scanned"
        case crossesMountPoints = "crossesMounts"
        case entries = "entries"
        case gaps = "gaps"
        case unmeasuredPaths = "unmeasured"
    }
}

/// One kept item. Short keys, because a saved scan can hold many thousands of them.
struct EntryV1: Codable, Equatable {
    var path: String
    var kind: KindV1
    var logicalBytes: UInt64
    var allocatedBytes: UInt64
    var reclaimableBytes: UInt64?
    var modifiedSeconds: Int64
    var itemCount: UInt64

    enum CodingKeys: String, CodingKey {
        case path = "p"
        case kind = "k"
        case logicalBytes = "l"
        case allocatedBytes = "a"
        case reclaimableBytes = "r"
        case modifiedSeconds = "m"
        case itemCount = "n"
    }
}

/// What an item is; a value this version doesn't know reads as `unknown`.
enum KindV1: Codable, Equatable {
    case folder, file
    case unknown(String)

    init(from decoder: any Decoder) throws {
        switch try decoder.singleValueContainer().decode(String.self) {
        case "folder": self = .folder
        case "file": self = .file
        case let other: self = .unknown(other)
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .folder: try container.encode("folder")
        case .file: try container.encode("file")
        case .unknown(let value): try container.encode(value)
        }
    }
}

/// A location the scan couldn't read.
struct GapV1: Codable, Equatable {
    var path: String
    var reason: ReasonV1
    /// For `permissionDenied`: the area's name from `AreaV1`.
    var area: String?
    /// For `ioError`: the errno value.
    var errorCode: Int64?

    enum CodingKeys: String, CodingKey {
        case path = "p"
        case reason = "r"
        case area = "a"
        case errorCode = "e"
    }
}

/// Why a location couldn't be read; a value this version doesn't know reads as `unknown`.
enum ReasonV1: Codable, Equatable {
    case permissionDenied, notFound, ioError
    case unknown(String)

    init(from decoder: any Decoder) throws {
        switch try decoder.singleValueContainer().decode(String.self) {
        case "permissionDenied": self = .permissionDenied
        case "notFound": self = .notFound
        case "ioError": self = .ioError
        case let other: self = .unknown(other)
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .permissionDenied: try container.encode("permissionDenied")
        case .notFound: try container.encode("notFound")
        case .ioError: try container.encode("ioError")
        case .unknown(let value): try container.encode(value)
        }
    }
}

/// The names version 1 gives protected areas. They're spelled out rather than taken from the
/// enum's raw values, so renaming a case in the app can't change the format, and a new area
/// doesn't compile until it has a name here.
enum AreaV1 {
    static func name(of area: ProtectedArea) -> String {
        switch area {
        case .desktop: "desktop"
        case .documents: "documents"
        case .downloads: "downloads"
        case .removableVolumes: "removableVolumes"
        case .networkVolumes: "networkVolumes"
        case .mail: "mail"
        case .messages: "messages"
        case .safari: "safari"
        case .otherAppsData: "otherAppsData"
        case .trash: "trash"
        case .deviceBackups: "deviceBackups"
        case .fullDiskAccess: "fullDiskAccess"
        case .rootOnly: "rootOnly"
        }
    }

    static func area(named name: String) -> ProtectedArea? {
        ProtectedArea.allCases.first { self.name(of: $0) == name }
    }
}

// MARK: - Mapping to and from the app's types

extension SnapshotFileV1 {
    /// The file for a saved scan. Throws `captureFailed` for a value version 1 can't hold.
    init(_ snapshot: ScanSnapshot) throws {
        let summary = snapshot.summary
        guard let milliseconds = Int64(exactly: (summary.capturedAt.timeIntervalSince1970 * 1_000).rounded()),
            let scanned = UInt64(exactly: summary.scannedItemCount)
        else { throw SnapshotError.captureFailed("its time or item count can't be saved") }
        id = summary.id.uuidString
        rootPath = summary.rootPath
        capturedAtMilliseconds = milliseconds
        volumeID = summary.volumeID
        requestedMinimumBytes = summary.requestedMinimumBytes
        minimumBytes = summary.minimumBytes
        scannedItemCount = scanned
        crossesMountPoints = summary.crossesMountPoints
        entries = try snapshot.entries.map(EntryV1.init)
        gaps = snapshot.gaps.map(GapV1.init)
        unmeasuredPaths = snapshot.unmeasuredPaths
    }

    /// The saved scan this file holds. Throws `damaged` for a value out of range.
    func snapshot() throws -> ScanSnapshot {
        guard let uuid = UUID(uuidString: id), uuid.uuidString == id, capturedAtMilliseconds >= 0,
            let scanned = Int(exactly: scannedItemCount), !entries.isEmpty
        else { throw SnapshotError.damaged }
        let items = try entries.map { try $0.entry() }
        let summary = ScanSnapshotSummary(
            id: uuid, rootPath: rootPath, capturedAt: Date(timeIntervalSince1970: Double(capturedAtMilliseconds) / 1_000),
            volumeID: volumeID, requestedMinimumBytes: requestedMinimumBytes, minimumBytes: minimumBytes,
            scannedItemCount: scanned, retainedItemCount: items.count, rootSize: items[0].size,
            crossesMountPoints: crossesMountPoints, gapCount: gaps.count, unmeasuredCount: unmeasuredPaths.count)
        return ScanSnapshot(summary: summary, entries: items, gaps: gaps.map(\.gap), unmeasuredPaths: unmeasuredPaths)
    }
}

extension EntryV1 {
    init(_ entry: SnapshotEntry) throws {
        guard let items = UInt64(exactly: entry.itemCount),
            let seconds = Int64(exactly: entry.modificationDate.timeIntervalSince1970.rounded(.down))
        else { throw SnapshotError.captureFailed("an item's count or date can't be saved") }
        path = entry.relativePath
        kind =
            switch entry.kind {
            case .folder: .folder
            case .file: .file
            case .other: .unknown("other")
            }
        logicalBytes = entry.size.logical
        allocatedBytes = entry.size.allocated
        reclaimableBytes = entry.size.reclaimable
        modifiedSeconds = seconds
        itemCount = items
    }

    func entry() throws -> SnapshotEntry {
        guard let items = Int(exactly: itemCount) else { throw SnapshotError.damaged }
        let mappedKind: SnapshotEntry.Kind =
            switch kind {
            case .folder: .folder
            case .file: .file
            case .unknown: .other
            }
        return SnapshotEntry(
            relativePath: path, kind: mappedKind,
            size: SizeEstimate(logical: logicalBytes, allocated: allocatedBytes, reclaimable: reclaimableBytes),
            modificationDate: Date(timeIntervalSince1970: TimeInterval(modifiedSeconds)), itemCount: items)
    }
}

extension GapV1 {
    init(_ gap: SnapshotGap) {
        path = gap.path
        area = nil
        errorCode = nil
        switch gap.reason {
        case .permissionDenied(let protectedArea)?:
            reason = .permissionDenied
            area = AreaV1.name(of: protectedArea)
        case .notFound?:
            reason = .notFound
        case .ioError(let code)?:
            reason = .ioError
            errorCode = Int64(code)
        case nil:
            reason = .unknown("unknown")
        }
    }

    var gap: SnapshotGap {
        let mapped: SkippedLocation.Reason? =
            switch reason {
            case .permissionDenied: area.flatMap(AreaV1.area(named:)).map { .permissionDenied(area: $0) }
            case .notFound: .notFound
            case .ioError: errorCode.flatMap { Int32(exactly: $0) }.map { .ioError(code: $0) }
            case .unknown: nil
            }
        return SnapshotGap(path: path, reason: mapped)
    }
}
