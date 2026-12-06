import FileSystemKit
import Foundation
import RakerModel
import SpaceIndex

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
            guard entries.count < 200_000 else {
                throw SnapshotError.captureFailed("it has more than 200,000 items; choose a higher minimum size")
            }
            entries.append(
                SnapshotEntry(
                    relativePath: index == tree.root ? "" : relativePath(of: index, in: tree),
                    kind: kind == .directory ? .folder : .file,
                    size: tree.size(of: index), modificationDate: tree.modificationDate(of: index),
                    itemCount: tree.descendantCount(of: index)))
        }
        // UTF-8 byte order: the same on every Mac, and it keeps "café" spelled with one code
        // point apart from "café" spelled with two, which String comparison treats as equal.
        let sorted = entries.sorted { $0.relativePath.utf8.lexicographicallyPrecedes($1.relativePath.utf8) }
        // Names that aren't valid UTF-8 (possible on some network and FAT volumes) can decode
        // to the same text. Keep the first; the others still count in their folder's size.
        entries = sorted.enumerated().filter { position, entry in
            position == 0 || !sorted[position - 1].relativePath.utf8.elementsEqual(entry.relativePath.utf8)
        }.map(\.element)
        let gaps = report.skipped.map(SnapshotGap.init)
        let summary = ScanSnapshotSummary(
            id: id, rootPath: tree.rootPath, capturedAt: Self.millisecondPrecision(capturedAt ?? report.finishedAt),
            volumeID: report.volumeID, minimumBytes: minimumBytes,
            scannedItemCount: tree.count, retainedItemCount: entries.count, rootSize: tree.size(of: tree.root),
            crossesMountPoints: report.scope.crossesMountPoints, gapCount: gaps.count,
            unmeasuredCount: unmeasuredPaths.count)
        let snapshot = ScanSnapshot(summary: summary, entries: entries, gaps: gaps, unmeasuredPaths: unmeasuredPaths)
        if let problem = snapshot.invariantViolation() { throw SnapshotError.captureFailed(problem) }
        return snapshot
    }

    /// The path below the scanned folder, joined from the names' bytes. Cutting the absolute
    /// path by characters would merge a name's leading combining mark into the "/" before it.
    static func relativePath(of index: SizeTree.Index, in tree: SizeTree) -> String {
        var components: [ArraySlice<UInt8>] = []
        var current = index
        while let parent = tree.parent(of: current) {
            components.append(tree.nameUTF8(of: current))
            current = parent
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(components.reduce(components.count) { $0 + $1.count })
        for (position, component) in components.reversed().enumerated() {
            if position > 0 { bytes.append(UInt8(ascii: "/")) }
            bytes.append(contentsOf: component)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Saved scans keep times to the millisecond, so a time reads back exactly as it was saved.
    static func millisecondPrecision(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1_000).rounded(.down) / 1_000)
    }
}
