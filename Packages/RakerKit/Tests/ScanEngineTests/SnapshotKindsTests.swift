import Foundation
import RakerModel
import SpaceIndex
import Testing

@testable import ScanEngine

@Suite("Change per kind between saved scans")
struct SnapshotKindsTests {
    private static func scan(
        _ total: UInt64, at time: TimeInterval = 1, items: [(String, UInt64)], files: Set<String>,
        gaps: [String] = []
    ) -> ScanSnapshot {
        SnapshotComparisonTests.scan(total, at: time, items: items, files: files, gaps: gaps)
    }

    @Test("Files count by their name, apps and developer folders as one item, other folders through their items")
    func kinds() throws {
        let files: Set<String> = [
            "Movies/clip.mov", "Movies/talk.mp4", "Downloads/Xcode.xip", "Downloads/notes.pdf", "Downloads/new.dmg",
            "Applications/Tool.app/Contents/big.bin", "Projects/web/node_modules/cache.bin", "Projects/data.bin",
            "Old/gone.zip", "Locked/inner/inside.mov",
        ]
        let before = Self.scan(
            10_000,
            items: [
                ("Movies", 900), ("Movies/clip.mov", 500), ("Movies/talk.mp4", 300), ("Downloads", 700),
                ("Downloads/Xcode.xip", 400), ("Downloads/notes.pdf", 200), ("Applications", 400),
                ("Applications/Tool.app", 300), ("Applications/Tool.app/Contents/big.bin", 250), ("Projects", 900),
                ("Projects/web", 600), ("Projects/web/node_modules", 500), ("Projects/web/node_modules/cache.bin", 200),
                ("Projects/data.bin", 100), ("Old", 300), ("Old/gone.zip", 200), ("Locked", 100),
                ("Locked/inner", 90), ("Locked/inner/inside.mov", 80),
            ], files: files)
        let after = Self.scan(
            12_000, at: 2,
            items: [
                ("Movies", 1_000), ("Movies/clip.mov", 800), ("Movies/talk.mp4", 100), ("Downloads", 1_500),
                ("Downloads/Xcode.xip", 400), ("Downloads/notes.pdf", 260), ("Downloads/new.dmg", 900),
                ("Applications", 600), ("Applications/Tool.app", 450), ("Applications/Tool.app/Contents/big.bin", 400),
                ("Projects", 1_300), ("Projects/web", 1_000), ("Projects/web/node_modules", 900),
                ("Projects/web/node_modules/cache.bin", 700), ("Projects/data.bin", 150), ("Locked", 300),
            ], files: files, gaps: ["/scope/Locked/inner"])
        let comparison = try SnapshotComparison.compare(before, after)
        let changes = StorageKindClassifier.changes(in: comparison)
        #expect(changes.map(\.kind) == StorageKind.allCases)
        let byKind = Dictionary(uniqueKeysWithValues: changes.map { ($0.kind, $0) })

        // clip.mov grew by 300 and talk.mp4 shrank by 200; inside.mov is in a location the later scan couldn't read.
        let media = try #require(byKind[.media])
        #expect(media.grewBytes == 300 && media.grewCount == 1 && media.shrankBytes == 200 && media.shrankCount == 1)
        #expect(media.changeBytes == 100)
        // The app counts as one item: not the file inside it.
        #expect(byKind[.apps]?.grewBytes == 150 && byKind[.apps]?.grewCount == 1)
        // node_modules counts as one item, the file inside it doesn't.
        #expect(byKind[.developer]?.grewBytes == 400 && byKind[.developer]?.grewCount == 1)
        #expect(byKind[.documents]?.grewBytes == 60)
        // data.bin is the only "other" item; folders like Projects and Movies count through their items.
        #expect(byKind[.other]?.grewBytes == 50 && byKind[.other]?.grewCount == 1)
        // new.dmg and gone.zip were recorded by one scan only: they count apart, with the least they
        // changed given the threshold of 10 bytes, and not in the exact change.
        let installers = try #require(byKind[.installers])
        #expect(!installers.hasExactChange && installers.changeBytes == 0 && !installers.isUnchanged)
        #expect(installers.onlyLaterCount == 1 && installers.onlyLaterBytes == 891 && installers.onlyEarlierCount == 0)
        let archives = try #require(byKind[.archives])
        #expect(!archives.hasExactChange && archives.onlyEarlierCount == 1 && archives.onlyEarlierBytes == 191)
        // Locked and everything in it hold or sit in the location the later scan couldn't read:
        // inside.mov counts nowhere, not even as only in the earlier scan.
        #expect(media.onlyLaterCount == 0 && media.onlyEarlierCount == 0)
    }

    @Test("A package counts as one item of its kind, as in the Overview, and nothing inside it counts")
    func packages() throws {
        let files: Set<String> = [
            "Pictures/Photos Library.photoslibrary/originals/IMG_1.heic", "Machines/Windows.pvm/disk.hds",
            "Backups/Old.sparsebundle/bands/0", "Pictures/trip.mov",
        ]
        let before = Self.scan(
            10_000,
            items: [
                ("Pictures", 2_000), ("Pictures/Photos Library.photoslibrary", 1_500),
                ("Pictures/Photos Library.photoslibrary/originals", 1_200),
                ("Pictures/Photos Library.photoslibrary/originals/IMG_1.heic", 1_000), ("Pictures/trip.mov", 300),
                ("Machines", 900), ("Machines/Windows.pvm", 900), ("Machines/Windows.pvm/disk.hds", 850),
                ("Backups", 600), ("Backups/Old.sparsebundle", 600), ("Backups/Old.sparsebundle/bands/0", 500),
            ], files: files)
        let after = Self.scan(
            12_000, at: 2,
            items: [
                ("Pictures", 2_900), ("Pictures/Photos Library.photoslibrary", 2_300),
                ("Pictures/Photos Library.photoslibrary/originals", 1_900),
                ("Pictures/Photos Library.photoslibrary/originals/IMG_1.heic", 1_600), ("Pictures/trip.mov", 400),
                ("Machines", 1_500), ("Machines/Windows.pvm", 1_500), ("Machines/Windows.pvm/disk.hds", 1_400),
                ("Backups", 400), ("Backups/Old.sparsebundle", 400), ("Backups/Old.sparsebundle/bands/0", 300),
            ], files: files)
        let changes = StorageKindClassifier.changes(in: try SnapshotComparison.compare(before, after))
        let byKind = Dictionary(uniqueKeysWithValues: changes.map { ($0.kind, $0) })

        // The library grew by 800 as one item of media, and the movie by 100; the photo inside
        // the library counts with it, not again on its own.
        #expect(byKind[.media]?.grewBytes == 900 && byKind[.media]?.grewCount == 2)
        // A virtual machine is one item of other; a sparse bundle, a disk image, one installer.
        #expect(byKind[.other]?.grewBytes == 600 && byKind[.other]?.grewCount == 1)
        #expect(byKind[.installers]?.shrankBytes == 200 && byKind[.installers]?.shrankCount == 1)
        // The same kinds the Overview gives each of them.
        for (path, kind) in [("Pictures/Photos Library.photoslibrary", StorageKind.media),
                             ("Machines/Windows.pvm", .other), ("Backups/Old.sparsebundle", .installers)] {
            #expect(StorageKindClassifier.kind(ofSavedItem: path, kind: .folder) == kind)
            #expect(StorageKindClassifier.kind(ofFolderNamed: String(path.split(separator: "/").last ?? "")) == kind)
        }
        #expect(StorageKindClassifier.kind(ofSavedItem: "Pictures/Photos Library.photoslibrary/originals/IMG_1.heic",
                                           kind: .file) == nil)
    }

    @Test("A name that starts with a combining mark still counts as inside its developer folder")
    func combiningMark() {
        #expect(StorageKindClassifier.kind(ofSavedItem: "web/node_modules/\u{301}x.mov", kind: .file) == nil)
        #expect(StorageKindClassifier.kind(ofSavedItem: "web/node_modules", kind: .folder) == .developer)
        #expect(StorageKindClassifier.kind(ofSavedItem: "web/node_modules", kind: .file) == .other)
        #expect(StorageKindClassifier.kind(ofSavedItem: "web/clip.MOV", kind: .file) == .media)
        #expect(StorageKindClassifier.kind(ofSavedItem: "web", kind: .folder) == nil)
        #expect(StorageKindClassifier.kind(ofSavedItem: "web/thing", kind: .other) == nil)
    }

    @Test("Finds a saved size by its path's bytes")
    func recordedSizes() {
        let scan = SnapshotComparisonTests.scan(1_000, items: [("a", 100), ("a/b", 50), ("caf\u{E9}", 20)])
        #expect(scan.recordedSizes(of: ["a/b", "a", "cafe\u{301}", "caf\u{E9}", "zz", ""]) == [50, 100, nil, 20, nil, nil])
    }

    @Test("Encodes each kind with its signed exact change and, apart, what only one scan recorded")
    func json() throws {
        var change = StorageKindChange(kind: .media)
        change.grewBytes = 100
        change.grewCount = 1
        change.shrankBytes = 300
        change.shrankCount = 2
        change.onlyLaterCount = 1
        change.onlyLaterBytes = 4_000
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let text = String(decoding: try encoder.encode(change), as: UTF8.self)
        #expect(
            text
                == #"{"changeBytes":-200,"grewBytes":100,"grewCount":1,"kind":"media","onlyEarlierAtLeastBytes":0,"#
                + #""onlyEarlierCount":0,"onlyLaterAtLeastBytes":4000,"onlyLaterCount":1,"shrankBytes":300,"#
                + #""shrankCount":2}"#
        )
    }
}
