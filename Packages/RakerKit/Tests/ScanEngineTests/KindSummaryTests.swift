import Foundation
import Synchronization
import Testing
@testable import ScanEngine
@testable import SpaceIndex

/// The last progress a scan reported.
private final class LastProgress: Sendable {
    private let value = Mutex<ScanProgress?>(nil)
    func record(_ progress: ScanProgress) { value.withLock { $0 = progress } }
    var last: ScanProgress? { value.withLock { $0 } }
}

@Suite("The Overview's kinds")
struct KindSummaryTests {
    @Test("The ring's totals, counted as the scan reads, and each kind's largest items agree with Largest Items")
    func summary() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.file("Downloads/Ubuntu.iso", bytes: 400_000)
        try fixture.file("Downloads/.old.dmg", bytes: 600_000)
        try fixture.file("Pictures/Photos Library.photoslibrary/originals/IMG_1.heic", bytes: 500_000)
        try fixture.file("Pictures/Photos Library.photoslibrary/database/Photos.sqlite", bytes: 90_000)
        try fixture.file("Pictures/trip.mov", bytes: 200_000)
        try fixture.file("Pictures/beach.jpg", bytes: 50_000)
        try FileManager.default.createDirectory(atPath: fixture.path + "/Pictures/Album", withIntermediateDirectories: true)
        try fixture.hardLink("Pictures/Album/trip.mov", to: "Pictures/trip.mov")
        try fixture.file("Projects/app/node_modules/lib/index.js", bytes: 300_000)
        try fixture.file("Apps/Tool.app/Contents/MacOS/Tool", bytes: 250_000)
        try fixture.file("Machines/Windows.pvm/Windows.hdd/disk.hds", bytes: 350_000)
        try fixture.file("notes.txt", bytes: 10_000)
        let progress = LastProgress()
        let report = try await ScanEngine().scan(ScanScope(path: fixture.path), tallyingKinds: true) { progress.record($0) }
        let tree = report.tree
        let summary = StorageKindClassifier.summary(of: tree, under: tree.root, largest: 3)
        func names(_ indices: [SizeTree.Index]?) -> [String] { (indices ?? []).map { tree.name(of: $0) } }

        // What the scan counted as it went ends where the finished tree's totals are.
        #expect(progress.last?.kindBytes == summary.bytes)
        #expect(summary.bytes == StorageKindClassifier.breakdown(of: tree, under: tree.root))
        #expect(summary.bytes.values.reduce(0, +) == tree.allocatedSize(of: tree.root))
        // Packages count whole, as their kind; hidden items count too.
        #expect(names(summary.largest[.installers]) == [".old.dmg", "Ubuntu.iso"])
        #expect(names(summary.largest[.media]) == ["Photos Library.photoslibrary", "trip.mov", "beach.jpg"])
        #expect(names(summary.largest[.other]) == ["Windows.pvm"])
        #expect(names(summary.largest[.documents]) == ["notes.txt"])
        #expect(names(summary.largest[.apps]) == ["Tool.app"])
        #expect(names(summary.largest[.developer]) == ["node_modules"])
        // Each kind's largest items are the first ones Largest Items lists for that kind.
        for kind in StorageKind.allCases {
            let listed = TreeFilter<StorageKind>(kind: kind, showsHidden: true).matches(
                in: tree, under: tree.root, kindOf: { StorageKindClassifier.kind(of: $0, in: tree) }, lastOpened: { _ in nil })
            #expect(Array(listed.prefix(3)) == (summary.largest[kind] ?? []))
        }

        // Other scans don't count kinds.
        let plain = LastProgress()
        _ = try await ScanEngine().scan(ScanScope(path: fixture.path)) { plain.record($0) }
        #expect(plain.last?.kindBytes.isEmpty == true)
    }
}
