import Foundation
import RakerModel
import SpaceIndex
import Testing

@Suite("What grew comparisons")
struct SnapshotComparisonTests {
    private let volume = "F2CE1DC1-307C-41A8-9B73-31444C2E4326"

    private func snapshot(
        _ bytes: UInt64, date: TimeInterval = 1, root: String = "/scope", volume: String? = nil,
        entries: [(String, UInt64)] = [], gaps: [SkippedLocation] = [], unmeasured: [String] = [],
        minimum: UInt64 = 10, crossMounts: Bool = false
    ) -> ScanSnapshot {
        let size = SizeEstimate(logical: bytes, allocated: bytes, reclaimable: nil)
        let rows =
            [
                SnapshotEntry(
                    relativePath: "", kind: .folder, size: size, modificationDate: Date(), itemCount: entries.count)
            ]
            + entries.map {
                SnapshotEntry(
                    relativePath: $0.0, kind: .folder,
                    size: SizeEstimate(logical: $0.1, allocated: $0.1, reclaimable: nil), modificationDate: Date(),
                    itemCount: 0)
            }
        return ScanSnapshot(
            summary: ScanSnapshotSummary(
                rootPath: root, capturedAt: Date(timeIntervalSince1970: date),
                volumeID: volume ?? self.volume, minimumBytes: minimum, scannedItemCount: rows.count,
                retainedItemCount: rows.count, rootSize: size, skipped: gaps, crossesMountPoints: crossMounts,
                unmeasuredPaths: unmeasured), entries: rows)
    }

    @Test("Ranks measured growth and shrinkage without adding overlapping folders")
    func measuredChanges() throws {
        let before = snapshot(1_000, entries: [("docs", 400), ("logs", 300), ("same", 100)])
        let after = snapshot(1_100, date: 2, entries: [("docs", 700), ("logs", 100), ("same", 100)])
        let result = try SnapshotComparison.compare(before, with: after)
        #expect(result.rootChange == .increased(100))
        #expect(result.changes.map(\.relativePath) == ["docs", "logs"])
        #expect(result.changes[0].change == .increased(300))
        #expect(result.changes[1].change == .decreased(200))
    }

    @Test("A one-sided sparse entry is not called created, deleted or zero bytes")
    func sparseEntries() throws {
        let before = snapshot(1_000, entries: [("old", 200)])
        let after = snapshot(1_100, date: 2, entries: [("new", 300)])
        let result = try SnapshotComparison.compare(before, with: after)
        let old = try #require(result.changes.first { $0.relativePath == "old" })
        let new = try #require(result.changes.first { $0.relativePath == "new" })
        #expect(old.measurement == .notRecordedAfter && old.change == nil)
        #expect(new.measurement == .notRecordedBefore && new.change == nil)
    }

    @Test("Named access gaps mask affected paths, not similarly named siblings")
    func accessGaps() throws {
        let before = snapshot(1_000, entries: [("logs", 200), ("logstash", 400)])
        let gap = SkippedLocation(path: "/scope/logs", reason: .permissionDenied(area: .rootOnly))
        let after = snapshot(1_000, date: 2, entries: [("logstash", 700)], gaps: [gap])
        let result = try SnapshotComparison.compare(before, with: after)
        #expect(result.rootChange == nil && result.hasAccessGaps)
        #expect(result.changes.first { $0.relativePath == "logs" }?.measurement == .incomplete)
        #expect(result.changes.first { $0.relativePath == "logstash" }?.change == .increased(300))
        let unreadableFile = snapshot(
            1_000, date: 3, entries: [("logstash", 700)], unmeasured: ["/scope/logstash/file"])
        #expect(
            try SnapshotComparison.compare(before, with: unreadableFile).changes.first {
                $0.relativePath == "logstash"
            }?.change == nil)
    }

    @Test("Rejects different folders, volumes, traversal policies and reversed dates")
    func identityAndOrder() throws {
        let before = snapshot(1_000, date: 2)
        for other in [
            snapshot(1_000, date: 3, root: "/other"),
            snapshot(1_000, date: 3, volume: UUID().uuidString),
            snapshot(1_000, date: 3, crossMounts: true), snapshot(1_000, date: 1),
        ] {
            #expect(throws: (any Error).self) { try SnapshotComparison.compare(before, with: other) }
        }
        let summary = before.summary
        let missingIdentity = ScanSnapshot(
            summary: ScanSnapshotSummary(
                rootPath: summary.rootPath,
                capturedAt: summary.capturedAt, volumeID: nil, minimumBytes: summary.minimumBytes,
                scannedItemCount: summary.scannedItemCount, retainedItemCount: summary.retainedItemCount,
                rootSize: summary.rootSize, skipped: []), entries: before.entries)
        #expect(throws: (any Error).self) {
            try SnapshotComparison.compare(missingIdentity, with: snapshot(1_000, date: 3))
        }
    }

    @Test("Unsigned byte counts can cross Int64.max without an overflow")
    func hugeCounts() throws {
        let result = try SnapshotComparison.compare(snapshot(1), with: snapshot(.max, date: 2))
        #expect(result.rootChange == .increased(UInt64.max - 1))
        #expect(ByteChange(before: .max, after: 0) == .decreased(.max))
    }
}
