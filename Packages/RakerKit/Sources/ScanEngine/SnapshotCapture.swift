import FileSystemKit
import Foundation
import RakerModel
import SpaceIndex

/// Turns a finished scan into a saved scan: the scanned folder plus every file and folder at
/// or above a size threshold, rather than the whole live tree.
public enum SnapshotCapture {
    /// 10 MB, in decimal units like every size Raker shows (architecture §6.4, §11.14).
    public static let defaultMinimumBytes: UInt64 = 10_000_000

    /// Call off the main actor. A completed traversal can still contain named access gaps.
    /// The volume and the time come from the scan itself, so saving a scan later records when
    /// and where it was observed; `capturedAt` overrides the time, to the millisecond.
    ///
    /// Never fails because a scan is large: when the items at the threshold couldn't possibly
    /// fit in `payloadBudget`, the threshold goes up first, so memory stays in proportion to
    /// what can be saved. The store then measures the real encoded size and raises it further
    /// if it has to.
    public static func make(
        _ report: ScanReport, minimumBytes: UInt64 = defaultMinimumBytes,
        capturedAt: Date? = nil, id: UUID = UUID(), payloadBudget: Int = ScanSnapshot.maximumPayloadBytes
    ) throws -> ScanSnapshot {
        guard report.completed else { throw SnapshotError.incompleteScan }
        let tree = report.tree
        // Sizes go into the index as signed 64-bit integers.
        let requested = min(minimumBytes, UInt64(Int64.max))
        var candidates: [(index: SizeTree.Index, allocated: UInt64)] = []
        var unmeasuredPaths: [String] = []
        // Each item's path length below the root; a parent always comes before its children.
        var pathBytes = [Int](repeating: 0, count: tree.count)
        for index in 0..<tree.count {
            if index % 4_096 == 0 { try Task.checkCancellation() }
            if let parent = tree.parent(of: index) {
                let name = tree.nameUTF8(of: index).count
                pathBytes[index] = parent == tree.root ? name : pathBytes[parent] + 1 + name
            }
            if tree.flags(of: index).contains(.attributeError) {
                unmeasuredPaths.append(tree.path(of: index))
            }
            let kind = tree.kind(of: index)
            guard index != tree.root, kind == .directory || kind == .file else { continue }
            let allocated = tree.allocatedSize(of: index)
            if allocated >= requested { candidates.append((index, allocated)) }
        }
        let gaps = report.skipped.map(SnapshotGap.init)
        var threshold = requested
        let fixed = (gaps.map(\.path) + unmeasuredPaths).reduce(0) { $0 + leastEncodedBytes(pathBytes: $1.utf8.count) }
        let budget = payloadBudget - fixed
        if candidates.reduce(0, { $0 + leastEncodedBytes(pathBytes: pathBytes[$1.index]) }) > budget {
            candidates.sort { $0.allocated > $1.allocated }
            var used = 0
            var fitting = 0
            while fitting < candidates.count {
                used += leastEncodedBytes(pathBytes: pathBytes[candidates[fitting].index])
                if used > budget { break }
                fitting += 1
            }
            let cut = candidates[fitting].allocated
            threshold = cut == .max ? .max : cut + 1
            candidates.removeAll { $0.allocated < threshold }
        }
        let root = SnapshotEntry(
            relativePath: "", kind: .folder, size: tree.size(of: tree.root),
            modificationDate: tree.modificationDate(of: tree.root), itemCount: tree.descendantCount(of: tree.root))
        let items = candidates.map { candidate in
            SnapshotEntry(
                relativePath: relativePath(of: candidate.index, in: tree),
                kind: tree.kind(of: candidate.index) == .directory ? .folder : .file,
                size: tree.size(of: candidate.index), modificationDate: tree.modificationDate(of: candidate.index),
                itemCount: tree.descendantCount(of: candidate.index))
        }
        // UTF-8 byte order: the same on every Mac, and it keeps "café" spelled with one code
        // point apart from "café" spelled with two, which String comparison treats as equal.
        let sorted = items.sorted { $0.relativePath.utf8.lexicographicallyPrecedes($1.relativePath.utf8) }
        // Names that aren't valid UTF-8 (possible on some network and FAT volumes) can decode
        // to the same text. Keep the first; the others still count in their folder's size.
        let entries = [root] + sorted.enumerated().filter { position, entry in
            position == 0 || !sorted[position - 1].relativePath.utf8.elementsEqual(entry.relativePath.utf8)
        }.map(\.element)
        let summary = ScanSnapshotSummary(
            id: id, rootPath: tree.rootPath, capturedAt: Self.millisecondPrecision(capturedAt ?? report.finishedAt),
            volumeID: report.volumeID, requestedMinimumBytes: requested, minimumBytes: threshold,
            scannedItemCount: tree.count, retainedItemCount: entries.count, rootSize: tree.size(of: tree.root),
            crossesMountPoints: report.scope.crossesMountPoints, gapCount: gaps.count,
            unmeasuredCount: unmeasuredPaths.count)
        let snapshot = ScanSnapshot(summary: summary, entries: entries, gaps: gaps, unmeasuredPaths: unmeasuredPaths)
        if let problem = snapshot.invariantViolation() { throw SnapshotError.captureFailed(problem) }
        return snapshot
    }

    /// Fewer bytes than a path of `pathBytes` UTF-8 bytes can take in the file: property
    /// lists store a path as ASCII or UTF-16 (at least two thirds of its UTF-8 length) plus
    /// a record of at least 24 bytes. Being low, it only drops items that couldn't fit anyway.
    static func leastEncodedBytes(pathBytes: Int) -> Int {
        pathBytes * 2 / 3 + 24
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
