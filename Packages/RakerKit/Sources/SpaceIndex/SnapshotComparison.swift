import Foundation
import RakerModel

/// Changes to measured allocated bytes at a path; no signed integer conversion or overflow.
public enum ByteChange: Codable, Sendable, Equatable {
    case increased(UInt64)
    case decreased(UInt64)
    case unchanged

    public init(before: UInt64, after: UInt64) {
        self = after > before ? .increased(after - before) : (before > after ? .decreased(before - after) : .unchanged)
    }

    public var magnitude: UInt64 {
        switch self {
        case .increased(let bytes), .decreased(let bytes): bytes
        case .unchanged: 0
        }
    }
}

public struct EntryGrowth: Encodable, Identifiable, Sendable {
    public enum Measurement: String, Codable, Sendable, Equatable {
        case exact, notRecordedBefore, notRecordedAfter, incomplete
    }
    public let relativePath: String
    public let before: SnapshotEntry?
    public let after: SnapshotEntry?
    public let measurement: Measurement
    public var id: String { relativePath }
    public var kind: SnapshotEntry.Kind { after?.kind ?? before!.kind }
    public var change: ByteChange? {
        guard measurement == .exact, let before, let after else { return nil }
        return ByteChange(before: before.size.allocated, after: after.size.allocated)
    }

    private enum CodingKeys: String, CodingKey { case relativePath, before, after, measurement, change }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(relativePath, forKey: .relativePath)
        try container.encodeIfPresent(before, forKey: .before)
        try container.encodeIfPresent(after, forKey: .after)
        try container.encode(measurement, forKey: .measurement)
        try container.encodeIfPresent(change, forKey: .change)
    }
}

public struct SnapshotComparison: Encodable, Sendable {
    public let before: ScanSnapshotSummary
    public let after: ScanSnapshotSummary
    public let rootChange: ByteChange?
    public let changes: [EntryGrowth]
    public let hasAccessGaps: Bool

    public static func compare(_ older: ScanSnapshot, with newer: ScanSnapshot) throws -> SnapshotComparison {
        try older.validate()
        try newer.validate()
        guard older.summary.rootPath == newer.summary.rootPath,
            older.summary.crossesMountPoints == newer.summary.crossesMountPoints
        else { throw ComparisonError.differentScope }
        guard let oldVolume = older.summary.volumeID, let newVolume = newer.summary.volumeID else {
            throw ComparisonError.unknownVolume
        }
        guard oldVolume.lowercased() == newVolume.lowercased() else { throw ComparisonError.differentVolume }
        guard older.summary.capturedAt <= newer.summary.capturedAt else { throw ComparisonError.reverseDates }
        let old = Dictionary(uniqueKeysWithValues: older.entries.map { ($0.relativePath, $0) })
        let new = Dictionary(uniqueKeysWithValues: newer.entries.map { ($0.relativePath, $0) })
        let gaps =
            older.summary.skipped.map(\.path) + older.summary.unmeasuredPaths
            + newer.summary.skipped.map(\.path) + newer.summary.unmeasuredPaths
        let root = older.summary.rootPath
        func affected(_ relative: String) -> Bool {
            let path = relative.isEmpty ? root : (root == "/" ? "/" + relative : root + "/" + relative)
            return gaps.contains { gap in
                gap == path || gap.hasPrefix(path == "/" ? "/" : path + "/")
                    || path.hasPrefix(gap == "/" ? "/" : gap + "/")
            }
        }
        var changes: [EntryGrowth] = []
        for path in Set(old.keys).union(new.keys) where !path.isEmpty {
            let before = old[path]
            let after = new[path]
            let measurement: EntryGrowth.Measurement =
                affected(path)
                ? .incomplete
                : (before == nil ? .notRecordedBefore : (after == nil ? .notRecordedAfter : .exact))
            let row = EntryGrowth(relativePath: path, before: before, after: after, measurement: measurement)
            if row.change != .unchanged { changes.append(row) }
        }
        changes.sort {
            let a = $0.change?.magnitude ?? max($0.before?.size.allocated ?? 0, $0.after?.size.allocated ?? 0)
            let b = $1.change?.magnitude ?? max($1.before?.size.allocated ?? 0, $1.after?.size.allocated ?? 0)
            return a == b ? $0.relativePath < $1.relativePath : a > b
        }
        return SnapshotComparison(
            before: older.summary, after: newer.summary,
            rootChange: affected("")
                ? nil : ByteChange(before: older.summary.rootSize.allocated, after: newer.summary.rootSize.allocated),
            changes: changes, hasAccessGaps: !gaps.isEmpty)
    }
}

public enum ComparisonError: LocalizedError, Sendable {
    case differentScope, differentVolume, unknownVolume, reverseDates
    public var errorDescription: String? {
        switch self {
        case .differentScope: "Choose baselines of the same folder with the same mount-point policy."
        case .differentVolume: "These baselines belong to different volumes."
        case .unknownVolume: "A baseline has no persistent volume identity. Its path alone cannot verify the same disk."
        case .reverseDates: "Choose an older baseline and a newer comparison scan."
        }
    }
}
