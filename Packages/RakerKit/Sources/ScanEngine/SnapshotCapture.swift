import FileSystemKit
import Foundation
import RakerModel

/// Keeps large folders/items and the root, rather than retaining a million-entry live tree.
public enum SnapshotCapture {
    /// 10 MB, in decimal units like every size Raker shows (architecture §6.4, §11.14).
    public static let defaultMinimumBytes: UInt64 = 10_000_000

    /// Call off the main actor. A completed traversal can still contain named access gaps.
    /// The volume and the time come from the scan itself, so saving a scan later records when
    /// and where it was observed; `capturedAt` overrides the time, to the millisecond.
    public static func make(
        _ report: ScanReport, minimumBytes: UInt64 = defaultMinimumBytes,
        capturedAt: Date? = nil, id: UUID = UUID()
    ) throws -> ScanSnapshot {
        guard report.completed else { throw SnapshotError.incompleteScan }
        let tree = report.tree
        var entries: [SnapshotEntry] = []
        var unmeasuredPaths: [String] = []
        for index in 0..<tree.count {
            if index % 4_096 == 0 { try Task.checkCancellation() }
            let kind = tree.kind(of: index)
            if tree.flags(of: index).contains(.attributeError) {
                unmeasuredPaths.append(tree.path(of: index))
            }
            guard
                index == tree.root
                    || ((kind == .directory || kind == .file)
                        && tree.allocatedSize(of: index) >= minimumBytes)
            else { continue }
            guard entries.count < 200_000 else { throw SnapshotError.tooLarge }
            let path = tree.path(of: index)
            let relative =
                index == tree.root
                ? "" : String(path.dropFirst(tree.rootPath == "/" ? 1 : tree.rootPath.count + 1))
            entries.append(
                SnapshotEntry(
                    relativePath: relative, kind: kind == .directory ? .folder : .file,
                    size: tree.size(of: index), modificationDate: tree.modificationDate(of: index),
                    itemCount: tree.descendantCount(of: index)))
        }
        entries.sort { $0.relativePath < $1.relativePath }
        let summary = ScanSnapshotSummary(
            id: id, rootPath: tree.rootPath, capturedAt: Self.millisecondPrecision(capturedAt ?? report.finishedAt),
            volumeID: report.volumeID, minimumBytes: minimumBytes,
            scannedItemCount: tree.count, retainedItemCount: entries.count,
            rootSize: tree.size(of: tree.root), skipped: report.skipped,
            crossesMountPoints: report.scope.crossesMountPoints, unmeasuredPaths: unmeasuredPaths)
        let snapshot = ScanSnapshot(summary: summary, entries: entries)
        try snapshot.validate()
        return snapshot
    }

    /// Saved scans keep times to the millisecond, so a time reads back exactly as it was saved.
    static func millisecondPrecision(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1_000).rounded(.down) / 1_000)
    }
}
