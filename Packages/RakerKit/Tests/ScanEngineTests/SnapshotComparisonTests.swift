import Foundation
import RakerModel
import SpaceIndex
import Testing

@Suite("Comparing saved scans")
struct SnapshotComparisonTests {
    static let volume = "F2CE1DC1-307C-41A8-9B73-31444C2E4326"

    /// A consistent saved scan of `root` holding `items` (path and allocated bytes), all
    /// folders unless `files` names them.
    static func scan(
        _ total: UInt64, at time: TimeInterval = 1, root: String = "/scope", volume: String? = volume,
        items: [(String, UInt64)] = [], files: Set<String> = [], gaps: [String] = [], unmeasured: [String] = [],
        threshold: UInt64 = 10, crossesMountPoints: Bool = false
    ) -> ScanSnapshot {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let rootSize = SizeEstimate(logical: total, allocated: total, reclaimable: nil)
        let sorted = items.sorted { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }
        let folder = SnapshotEntry(
            relativePath: "", kind: .folder, size: rootSize, modificationDate: date, itemCount: items.count)
        let entries =
            [folder]
            + sorted.map { path, bytes in
                SnapshotEntry(
                    relativePath: path, kind: files.contains(path) ? .file : .folder,
                    size: SizeEstimate(logical: bytes, allocated: bytes, reclaimable: nil), modificationDate: date,
                    itemCount: 0)
            }
        let summary = ScanSnapshotSummary(
            rootPath: root, capturedAt: Date(timeIntervalSince1970: time), volumeID: volume, minimumBytes: threshold,
            scannedItemCount: entries.count, retainedItemCount: entries.count, rootSize: rootSize,
            crossesMountPoints: crossesMountPoints, gapCount: gaps.count, unmeasuredCount: unmeasured.count)
        return ScanSnapshot(
            summary: summary, entries: entries,
            gaps: gaps.map { SnapshotGap(path: $0, reason: .permissionDenied(area: .rootOnly)) },
            unmeasuredPaths: unmeasured)
    }

    @Test("Ranks exact growth and shrinkage, and leaves unchanged items out")
    func exactChanges() throws {
        let before = Self.scan(1_000, items: [("docs", 400), ("logs", 300), ("same", 100), ("media", 50)])
        let after = Self.scan(1_100, at: 2, items: [("docs", 700), ("logs", 100), ("same", 100), ("media", 90)])
        #expect(before.invariantViolation() == nil && after.invariantViolation() == nil)
        let result = try SnapshotComparison.compare(before, after)
        #expect(result.total.before == 1_000 && result.total.after == 1_100 && result.total.isExact)
        #expect(result.grew.map(\.relativePath) == ["docs", "media"])
        #expect(result.grew.map(\.bytes) == [300, 40])
        #expect(result.grew.allSatisfy { $0.isExact })
        #expect(result.shrank.map(\.relativePath) == ["logs"])
        #expect(result.shrank[0].before == .recorded(300) && result.shrank[0].after == .recorded(100))
        #expect(result.uncertain.isEmpty && result.unreadableCount == 0)

        // Either order compares the earlier scan with the later one.
        let reversed = try SnapshotComparison.compare(after, before)
        #expect(reversed.earlier == before.summary && reversed.later == after.summary)
        #expect(reversed.grew == result.grew && reversed.shrank == result.shrank)
    }

    @Test("An item only one scan recorded is listed with what's known, never as created or deleted")
    func oneSided() throws {
        let before = Self.scan(1_000, items: [("old", 200)])
        let after = Self.scan(1_100, at: 2, items: [("new", 300)], files: ["new"])
        let result = try SnapshotComparison.compare(before, after)
        let new = try #require(result.grew.first)
        #expect(new.relativePath == "new" && new.kind == .file)
        // Under 10 bytes before, or not there: it grew by at least 291.
        #expect(new.before == .notRecorded(threshold: 10) && new.after == .recorded(300))
        #expect(new.bytes == 291 && !new.isExact)
        let old = try #require(result.shrank.first)
        #expect(old.before == .recorded(200) && old.after == .notRecorded(threshold: 10))
        #expect(old.bytes == 191 && !old.isExact)
    }

    @Test("Items under the larger of the two thresholds aren't compared, so a finer scan adds no noise")
    func differentThresholds() throws {
        let fine = Self.scan(1_000, items: [("big", 500), ("gone", 150), ("small", 15)], threshold: 10)
        let coarse = Self.scan(1_000, at: 2, items: [("big", 600), ("fresh", 120)], threshold: 100)
        let result = try SnapshotComparison.compare(fine, coarse)
        #expect(result.threshold == 100)
        #expect(result.grew.map(\.relativePath) == ["fresh", "big"])
        #expect(result.grew.map(\.bytes) == [111, 100])
        // "gone" is now under 100 bytes or not there; "small" was under that already.
        #expect(result.shrank.map(\.relativePath) == ["gone"])
        #expect(result.shrank[0].bytes == 51 && result.shrank[0].after == .notRecorded(threshold: 100))

        let coarseFirst = Self.scan(1_000, items: [("big", 500)], threshold: 100)
        let fineLater = Self.scan(1_000, at: 2, items: [("big", 500), ("fresh", 150), ("small", 15)], threshold: 10)
        let other = try SnapshotComparison.compare(coarseFirst, fineLater)
        #expect(other.grew.map(\.relativePath) == ["fresh"])
        #expect(other.grew[0].bytes == 51 && other.grew[0].before == .notRecorded(threshold: 100))
        #expect(other.shrank.isEmpty)
    }

    @Test("A location either scan couldn't read leaves what holds it or sits inside it uncertain, not its neighbours")
    func unreadableLocations() throws {
        let before = Self.scan(
            2_000,
            items: [
                ("docs", 100), ("logs", 200), ("logs/app", 150), ("logs/locked", 40), ("logstash", 400),
                ("media", 500), ("media/clip", 300),
            ], gaps: ["/scope/logs/locked", "/scope/vault"])
        let after = Self.scan(
            2_000, at: 2,
            items: [
                ("docs", 120), ("logs", 250), ("logs/app", 180), ("logstash", 700), ("media", 10),
                ("vault", 90), ("vault/key", 80),
            ],
            gaps: ["/scope/logs/locked", "/scope/media"], unmeasured: ["/scope/docs/file.bin"])
        let result = try SnapshotComparison.compare(before, after)
        // "logs/locked" couldn't be read in either scan; it counts once.
        #expect(!result.total.isExact && result.unreadableCount == 4)
        // Exact: neither holds nor sits inside an unreadable location.
        #expect(result.grew.map(\.relativePath) == ["logstash", "logs/app"])
        #expect(result.grew.map(\.bytes) == [300, 30])
        #expect(result.shrank.isEmpty)
        // Uncertain: folders holding one, the locations themselves, and items inside one.
        #expect(
            Set(result.uncertain.map(\.relativePath))
                == ["docs", "logs", "logs/locked", "media", "media/clip", "vault", "vault/key"])
        let media = try #require(result.uncertain.first { $0.relativePath == "media" })
        #expect(media.before == .recorded(500) && media.after == .recorded(10) && media.bytes == 490)
        let clip = try #require(result.uncertain.first { $0.relativePath == "media/clip" })
        #expect(clip.after == .notRecorded(threshold: 10))
        #expect(result.uncertain.map(\.bytes) == result.uncertain.map(\.bytes).sorted(by: >))
    }

    @Test("A location whose name starts with a combining mark still counts as inside its folder")
    func combiningMark() throws {
        let before = Self.scan(1_000, items: [("a", 300), ("b", 100)])
        let after = Self.scan(1_000, at: 2, items: [("a", 400), ("b", 200)], gaps: ["/scope/a/\u{301}x"])
        let result = try SnapshotComparison.compare(before, after)
        #expect(result.uncertain.map(\.relativePath) == ["a"])
        #expect(result.grew.map(\.relativePath) == ["b"])
    }

    @Test("Names that differ only in Unicode normalization are compared separately")
    func normalizationTwins() throws {
        let composed = "caf\u{E9}"
        let decomposed = "cafe\u{301}"
        let before = Self.scan(1_000, items: [(composed, 100), (decomposed, 200)])
        let after = Self.scan(1_000, at: 2, items: [(composed, 150), (decomposed, 200)])
        let result = try SnapshotComparison.compare(before, after)
        #expect(result.grew.map { Array($0.relativePath.utf8) } == [Array(composed.utf8)])
        #expect(result.grew.first?.bytes == 50)
        #expect(result.shrank.isEmpty && result.uncertain.isEmpty)
    }

    @Test("A whole-disk scan compares the paths below /")
    func wholeDisk() throws {
        let before = Self.scan(5_000, root: "/", items: [("Users", 500), ("Users/me", 400), ("private", 300)])
        let after = Self.scan(
            5_500, at: 2, root: "/", items: [("Users", 700), ("Users/me", 600), ("private", 350)],
            gaps: ["/private/var/db"])
        let result = try SnapshotComparison.compare(before, after)
        #expect(result.grew.map(\.relativePath) == ["Users", "Users/me"])
        #expect(result.uncertain.map(\.relativePath) == ["private"])
        #expect(!result.total.isExact)
    }

    @Test("Refuses scans it can't compare, each with its own reason")
    func refusals() throws {
        let scan = Self.scan(1_000, at: 2)
        #expect(throws: ComparisonError.sameScan) { try SnapshotComparison.compare(scan, scan) }
        #expect(throws: ComparisonError.differentFolders) {
            try SnapshotComparison.compare(scan, Self.scan(1_000, at: 3, root: "/other"))
        }
        let otherDisk = "11111111-2222-4333-8444-555555555555"
        #expect(throws: ComparisonError.differentDisks) {
            try SnapshotComparison.compare(scan, Self.scan(1_000, at: 3, volume: otherDisk))
        }
        #expect(throws: ComparisonError.unknownDisk) {
            try SnapshotComparison.compare(scan, Self.scan(1_000, at: 3, volume: nil))
        }
        #expect(throws: ComparisonError.differentScope) {
            try SnapshotComparison.compare(scan, Self.scan(1_000, at: 3, crossesMountPoints: true))
        }
        // A scan whose items aren't in order is damaged, not compared.
        let valid = Self.scan(1_000, at: 3, items: [("a", 100), ("b", 100)])
        let damaged = ScanSnapshot(
            summary: valid.summary, entries: [valid.entries[0], valid.entries[2], valid.entries[1]])
        #expect(throws: SnapshotError.damaged) { try SnapshotComparison.compare(scan, damaged) }
    }

    @Test("Stops when its task is cancelled")
    func cancellation() async throws {
        let before = Self.scan(1_000, items: [("a", 100)])
        let after = Self.scan(1_000, at: 2, items: [("a", 200)])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try SnapshotComparison.compare(before, after)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("Many unreadable locations don't make a large comparison slow")
    func manyUnreadableLocations() throws {
        // Every item checked against every location would take minutes here.
        let items = (0..<100_000).map { (String(format: "folder%03d/item%06d", $0 % 500, $0), UInt64(100)) }
        let gaps = (0..<5_000).map { "/scope/locked\($0)/inner" }
        let before = Self.scan(10_000_000, items: items, gaps: gaps)
        let after = Self.scan(10_000_000, at: 2, items: items.map { ($0.0, $0.1 + 1) }, gaps: gaps)
        let start = ContinuousClock.now
        let result = try SnapshotComparison.compare(before, after)
        #expect(ContinuousClock.now - start < .seconds(30))
        #expect(result.grew.count == 100_000 && result.uncertain.isEmpty)
    }

    @Test("Sizes near the largest byte count don't overflow")
    func hugeSizes() throws {
        let before = Self.scan(1, items: [("x", 10)])
        let after = Self.scan(.max, at: 2, items: [("x", .max), ("y", .max)])
        let result = try SnapshotComparison.compare(before, after)
        // Typed outside #expect, whose expansion leaves Swift 6.2 reading the literals as Int.
        let changes: [UInt64] = [.max - 9, .max - 10]
        #expect(result.total.after == .max)
        #expect(result.grew.map(\.bytes) == changes)
        let shrunk = try SnapshotComparison.compare(after, Self.scan(1, at: 3, items: [("x", 10)]))
        #expect(shrunk.shrank.map(\.bytes) == changes)
    }

    @Test("The JSON names each value plainly")
    func json() throws {
        let before = Self.scan(1_000, items: [("old", 200)])
        let after = Self.scan(1_100, at: 2, items: [("new", 300)])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let text = String(decoding: try encoder.encode(SnapshotComparison.compare(before, after)), as: UTF8.self)
        #expect(text.contains(#""grew":[{"after":{"bytes":300},"before":{"notRecordedUnder":10},"changeBytes":291"#))
        #expect(text.contains(#""total":{"afterBytes":1100,"beforeBytes":1000,"exact":true}"#))
        #expect(!text.contains("_0"))
    }
}
