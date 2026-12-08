import Foundation
import Testing
@testable import ScanEngine
@testable import SpaceIndex

@Suite("TreeFilter")
struct TreeFilterTests {
    @Test("Finds items by name, kind, size and age; hidden items and package contents only on request")
    func filters() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.file("Downloads/Ubuntu.iso", bytes: 400_000)
        try fixture.file("Downloads/old-tool.dmg", bytes: 300_000)
        try fixture.file("Movies/Trip/clip.mov", bytes: 350_000)
        try fixture.file("Projects/app/node_modules/lib/index.js", bytes: 200_000)
        try fixture.file("Projects/Report.pdf", bytes: 50_000)
        try fixture.file("Applications/Tool.app/Contents/MacOS/Tool", bytes: 250_000)
        try fixture.file("Applications/Tool.app/Contents/Info.plist", bytes: 1_000)
        try fixture.file(".cache/blob.bin", bytes: 500_000)
        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-800 * 86_400)],
                                              ofItemAtPath: fixture.path + "/Downloads/old-tool.dmg")
        let tree = try await ScanEngine().scan(ScanScope(path: fixture.path)).tree
        let opened = ["Ubuntu.iso": now.addingTimeInterval(-400 * 86_400), "clip.mov": now.addingTimeInterval(-10 * 86_400)]
        func names(_ filter: TreeFilter<StorageKind>, limit: Int = 500) -> [String] {
            filter.matches(in: tree, under: tree.root, limit: limit, now: now,
                           kindOf: { StorageKindClassifier.kind(of: $0, in: tree) },
                           lastOpened: { opened[tree.name(of: $0)] })
                .map { tree.name(of: $0) }
        }

        #expect(!TreeFilter<StorageKind>().isSearching)
        #expect(TreeFilter<StorageKind>(name: " ").isSearching == false)
        // Size alone lists files and packages, never the folders above them; hidden ones stay out.
        #expect(names(.init(minimumSize: 1))
            == ["Ubuntu.iso", "clip.mov", "old-tool.dmg", "Tool.app", "node_modules", "Report.pdf"])
        #expect(names(.init(minimumSize: 1, showsHidden: true)).first == "blob.bin")
        #expect(names(.init(minimumSize: 300_000)) == ["Ubuntu.iso", "clip.mov", "old-tool.dmg"])
        #expect(names(.init(minimumSize: 1), limit: 2) == ["Ubuntu.iso", "clip.mov"])
        // Kind: installers include disk images; an app and a developer folder are one item each.
        #expect(names(.init(kind: .installers)) == ["Ubuntu.iso", "old-tool.dmg"])
        #expect(names(.init(kind: .apps)) == ["Tool.app"])
        #expect(names(.init(kind: .developer)) == ["node_modules"])
        #expect(names(.init(name: "ubuntu", kind: .installers)) == ["Ubuntu.iso"])
        // Name, in any case: folders match too, and a package stays one item unless asked.
        #expect(names(.init(name: "TOOL")) == ["old-tool.dmg", "Tool.app"])
        #expect(names(.init(name: "tool", showsPackageContents: true)) == ["old-tool.dmg", "Tool.app", "Tool"])
        #expect(names(.init(name: "trip")) == ["Trip"])
        // Age: when last opened, or when it changed if that's unknown.
        #expect(names(.init(notOpenedForDays: 365)) == ["Ubuntu.iso", "old-tool.dmg"])
        #expect(names(.init(kind: .installers, minimumSize: 350_000, notOpenedForDays: 365)) == ["Ubuntu.iso"])
        // Stopped: nothing, rather than part of the list.
        #expect(TreeFilter<StorageKind>(minimumSize: 1).matches(
            in: tree, under: tree.root, kindOf: { _ in nil }, lastOpened: { _ in nil }, isCancelled: { true }).isEmpty)

        let hidden = try #require(tree.index(ofPath: fixture.path + "/.cache"))
        #expect(!TreeFilter<StorageKind>().shows(hidden, in: tree))
        #expect(TreeFilter<StorageKind>(showsHidden: true).shows(hidden, in: tree))
        let app = try #require(tree.index(ofPath: fixture.path + "/Applications/Tool.app"))
        #expect(TreeFilter<StorageKind>().isOneItem(app, in: tree))
        #expect(!TreeFilter<StorageKind>(showsPackageContents: true).isOneItem(app, in: tree))
        // Clearing keeps the view options and nothing else.
        let busy = TreeFilter<StorageKind>(name: "x", kind: .apps, minimumSize: 5, notOpenedForDays: 90,
                                           showsHidden: true, showsPackageContents: true)
        #expect(busy.cleared == TreeFilter<StorageKind>(showsHidden: true, showsPackageContents: true))
        #expect(!busy.cleared.isSearching)
    }

    @Test("A package is one item of its kind; a folder Finder hides is searched only on request")
    func packages() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.file("Pictures/Photos Library.photoslibrary/originals/A/IMG_1.heic", bytes: 600_000)
        try fixture.file("Pictures/Photos Library.photoslibrary/database/Photos.sqlite", bytes: 100_000)
        try fixture.file("Pictures/trip.mov", bytes: 200_000)
        try fixture.file("Machines/Windows.pvm/Windows.hdd/disk.hds", bytes: 500_000)
        try fixture.file("Backups/Old.sparsebundle/bands/0", bytes: 300_000)
        try fixture.file("Documents/Plan.pages/Index.zip", bytes: 90_000)
        try fixture.file("Library/Caches/blob.cache", bytes: 800_000)
        let tree = try await ScanEngine().scan(ScanScope(path: fixture.path)).tree
        let library = try #require(tree.index(ofPath: fixture.path + "/Library"))
        // A folder Finder hides, as it hides Library, reads as hidden like a dot folder.
        try #require(chflags(fixture.path + "/Library", UInt32(UF_HIDDEN)) == 0)
        let flagged = try await ScanEngine().scan(ScanScope(path: fixture.path)).tree
        func names(_ filter: TreeFilter<StorageKind>, in tree: SizeTree) -> [String] {
            filter.matches(in: tree, under: tree.root, kindOf: { StorageKindClassifier.kind(of: $0, in: tree) },
                           lastOpened: { _ in nil }).map { tree.name(of: $0) }
        }

        // Each package is one item, with the kind of what it holds; nothing inside it is listed.
        #expect(names(.init(minimumSize: 1), in: tree)
            == ["blob.cache", "Photos Library.photoslibrary", "Windows.pvm", "Old.sparsebundle", "trip.mov", "Plan.pages"])
        #expect(names(.init(kind: .media), in: tree) == ["Photos Library.photoslibrary", "trip.mov"])
        #expect(names(.init(kind: .installers), in: tree) == ["Old.sparsebundle"])
        #expect(names(.init(kind: .documents), in: tree) == ["Plan.pages"])
        #expect(names(.init(kind: .other), in: tree) == ["blob.cache", "Windows.pvm"])
        #expect(names(.init(name: "img"), in: tree).isEmpty)
        #expect(names(.init(name: "img", showsPackageContents: true), in: tree) == ["IMG_1.heic"])
        #expect(names(.init(kind: .media, showsPackageContents: true), in: tree)
            == ["Photos Library.photoslibrary", "IMG_1.heic", "trip.mov"])
        // Library, once Finder hides it, stays out until hidden items are asked for.
        #expect(!TreeFilter<StorageKind>().shows(library, in: flagged))
        #expect(!names(.init(minimumSize: 1), in: flagged).contains("blob.cache"))
        #expect(names(.init(minimumSize: 1, showsHidden: true), in: flagged).first == "blob.cache")
        // A size the folders above can't reach skips them, with the same answer.
        #expect(names(.init(minimumSize: 550_000), in: tree) == ["blob.cache", "Photos Library.photoslibrary"])

        #expect(StorageKindClassifier.kind(ofFolderNamed: "Xcode.app") == .apps)
        #expect(StorageKindClassifier.kind(ofFolderNamed: "node_modules") == .developer)
        #expect(StorageKindClassifier.kind(ofFolderNamed: "Build.xcarchive") == .developer)
        #expect(StorageKindClassifier.kind(ofFolderNamed: "Music Library.musiclibrary") == .media)
        #expect(StorageKindClassifier.kind(ofFolderNamed: "Helper.bundle") == .other)
        #expect(StorageKindClassifier.kind(ofFolderNamed: "Projects") == nil)
        #expect(StorageKindClassifier.kind(ofFileNamed: "Backup.sparseimage") == .installers)
        #expect(Packages.isPackage(named: "Windows 11.PVM"))
        #expect(!Packages.isPackage(named: "photos"))
    }
}
