import Foundation
import RakerModel
import Testing

@testable import Persistence

@Suite("Saved-scan file format")
struct SnapshotFormatTests {
    /// What Fixtures/golden-v1.rks holds. That file was written once by the version 1 encoder
    /// and must never be regenerated: every future Raker has to read it exactly like this.
    static let golden: ScanSnapshot = {
        let rootSize = SizeEstimate(logical: 9_000_000_000, allocated: 9_100_000_000, reclaimable: 8_000_000_000)
        func entry(_ path: String, _ kind: SnapshotEntry.Kind, _ logical: UInt64, _ allocated: UInt64, _ reclaimable: UInt64?, items: Int)
            -> SnapshotEntry
        {
            SnapshotEntry(
                relativePath: path, kind: kind,
                size: SizeEstimate(logical: logical, allocated: allocated, reclaimable: reclaimable),
                modificationDate: Date(timeIntervalSince1970: 1_700_000_000), itemCount: items)
        }
        let entries = [
            SnapshotEntry(
                relativePath: "", kind: .folder, size: rootSize, modificationDate: Date(timeIntervalSince1970: 1_699_999_999),
                itemCount: 1_233),
            entry("Cafe\u{301}", .folder, 20_000_000, 20_480_000, 20_480_000, items: 3),
            entry("Caf\u{E9}", .folder, 30_000_000, 30_720_000, nil, items: 7),
            entry("Installers", .folder, 8_000_000_000, 8_000_100_000, 8_000_100_000, items: 2),
            entry("Installers/Xcode 26.xip", .file, 7_900_000_000, 7_900_004_352, 0, items: 0),
            entry("\u{301}notes.bin", .file, 12_000_000, 12_001_280, 12_001_280, items: 0),
        ]
        let gaps = [
            SnapshotGap(path: "/Users/example/Downloads/Private", reason: .permissionDenied(area: .otherAppsData)),
            SnapshotGap(path: "/Users/example/Downloads/Gone", reason: .notFound),
            SnapshotGap(path: "/Users/example/Downloads/Bad", reason: .ioError(code: 5)),
        ]
        let summary = ScanSnapshotSummary(
            id: UUID(uuidString: "0E0F1A2B-3C4D-4E5F-8A6B-7C8D9E0F1A2B")!, rootPath: "/Users/example/Downloads",
            capturedAt: Date(timeIntervalSince1970: 1_780_000_000.123),
            volumeID: "6A3E2D10-0B4C-4F7E-9D1A-2B3C4D5E6F70", requestedMinimumBytes: 10_000_000,
            minimumBytes: 10_000_000, scannedItemCount: 1_234, retainedItemCount: entries.count, rootSize: rootSize,
            gapCount: gaps.count, unmeasuredCount: 1)
        return ScanSnapshot(
            summary: summary, entries: entries, gaps: gaps, unmeasuredPaths: ["/Users/example/Downloads/broken.bin"])
    }()

    /// Equal as values and byte for byte in every path: String equality would let an NFC path
    /// match its NFD spelling.
    static func expectIdentical(_ actual: ScanSnapshot, _ expected: ScanSnapshot) {
        #expect(actual == expected)
        #expect(actual.entries.map { Array($0.relativePath.utf8) } == expected.entries.map { Array($0.relativePath.utf8) })
        #expect(Array(actual.summary.rootPath.utf8) == Array(expected.summary.rootPath.utf8))
    }

    @Test("The version 1 golden file still reads exactly as it was written")
    func goldenVersion1() throws {
        let url = try #require(Bundle.module.url(forResource: "golden-v1", withExtension: "rks", subdirectory: "Fixtures"))
        let data = try Data(contentsOf: url)
        #expect(data.prefix(10) == Data("RAKERSNP".utf8) + [1, 0])
        Self.expectIdentical(try SnapshotCodec.decode(data), Self.golden)
    }

    @Test("Today's encoder writes what the decoder reads back")
    func roundTrip() throws {
        Self.expectIdentical(try SnapshotCodec.decode(SnapshotCodec.encode(Self.golden).data), Self.golden)
    }

    @Test("Every corrupted checksum or payload byte is caught")
    func corruptionSweep() throws {
        let encoded = try SnapshotCodec.encode(Self.golden).data
        let checksum = 26..<SnapshotCodec.headerSize
        var harmless: [Int] = []
        for position in checksum.lowerBound..<encoded.count {
            for flip: UInt8 in [0x01, 0x80, 0xFF] {
                var copy = encoded
                copy[position] ^= flip
                do {
                    let read = try SnapshotCodec.decode(copy)
                    // A few bytes of LZFSE's end marker don't change the output; the checksum
                    // then proves the payload is the same.
                    #expect(!checksum.contains(position), "checksum byte \(position) accepted")
                    Self.expectIdentical(read, Self.golden)
                    harmless.append(position)
                } catch let error as SnapshotError {
                    #expect(error == .damaged, "byte \(position)")
                }
            }
        }
        #expect(Set(harmless).count < 16)
        // The header's own fields: lengths are checked, and a version this Raker doesn't know
        // is reported as such.
        for position in 10..<26 {
            var copy = encoded
            copy[position] ^= 0x01
            #expect(throws: SnapshotError.damaged, "length byte \(position)") { try SnapshotCodec.decode(copy) }
        }
        var version = encoded
        version[8] = 2
        #expect(throws: SnapshotError.unsupportedVersion(2)) { try SnapshotCodec.decode(version) }
        version[8] = 0
        #expect(throws: SnapshotError.damaged) { try SnapshotCodec.decode(version) }
    }

    @Test("Values a newer Raker might write read as unknown instead of failing")
    func unknownValues() throws {
        var file = try SnapshotFileV1(Self.golden)
        file.entries[1].kind = .unknown("package")
        file.gaps[0].area = "photos"
        file.gaps[1].reason = .unknown("timedOut")
        let read = try SnapshotCodec.decode(SnapshotCodec.encode(file).data)
        #expect(read.entries[1].kind == .other)
        #expect(read.gaps.map(\.reason) == [nil, nil, .ioError(code: 5)])
        #expect(read.gaps.map(\.path) == Self.golden.gaps.map(\.path))
    }

    @Test("Every protected area has its own version 1 name")
    func areaNames() {
        let names = ProtectedArea.allCases.map(AreaV1.name(of:))
        #expect(Set(names).count == names.count)
        for area in ProtectedArea.allCases { #expect(AreaV1.area(named: AreaV1.name(of: area)) == area) }
    }
}
