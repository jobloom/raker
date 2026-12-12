import FileSystemKit
import Foundation
import Persistence
import RakerModel
import ScanEngine
import SpaceIndex
import Testing
@testable import AppShell

private struct TimedOut: Error {}

@MainActor
private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw TimedOut() }
        try await Task.sleep(for: .milliseconds(20))
    }
}

/// Settings kept in memory, never in the Mac's preferences.
private final class MemoryPreferences: PreferenceStore {
    private var values: [String: Any] = [:]
    func object(forKey defaultName: String) -> Any? { values[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
}

private struct SyncedFiles: CloudFileChecking {
    let paths: Set<String>
    func status(of path: String) -> CloudStatus { paths.contains(path) ? .synced : .local }
}

/// A scanned folder of its own, under the temporary directory, in a model whose history, rules
/// and Tray live in memory.
@MainActor
private struct Scanned {
    let folder: String
    let model: AppModel

    init(_ files: [(String, Int)], synced: [String] = [], links: [(String, String)] = []) async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-lens-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        folder = try FileStatus.resolvedPath(base.path)
        for (relative, bytes) in files {
            let path = folder + "/" + relative
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data(repeating: 0x2A, count: bytes).write(to: URL(fileURLWithPath: path))
        }
        for (link, target) in links {
            try FileManager.default.createSymbolicLink(atPath: folder + "/" + link, withDestinationPath: folder + "/" + target)
        }
        let folder = folder
        model = AppModel(database: try AppDatabase.inMemory(), cloudFiles: SyncedFiles(paths: Set(synced.map { folder + "/" + $0 })),
                         preferences: MemoryPreferences())
        try await rescan()
    }

    func rescan() async throws {
        model.scope = .folder(URL(fileURLWithPath: folder))
        model.startScan()
        let model = model
        try await waitUntil { model.phase == .finished }
        model.selection = .largest
        model.largestMode = .lens
    }

    var tree: SizeTree {
        get throws { try #require(model.report?.tree) }
    }

    func index(_ relative: String) throws -> SizeTree.Index {
        try #require(try tree.index(ofPath: folder + "/" + relative), "\(relative) isn't in the scan")
    }

    /// What removing the item would mean, once the lens has worked it out.
    func safety(_ relative: String) async throws -> ItemSafety {
        let index = try index(relative)
        let model = model
        _ = model.lensSafety(of: index)
        try await waitUntil { model.lensSafety(of: index) != nil }
        return try #require(model.lensSafety(of: index))
    }

    func remove() { try? FileManager.default.removeItem(atPath: folder) }
}

@Suite("Space Lens in the app model")
@MainActor
struct SpaceLensModelTests {
    @Test("Colors by what removing each item would mean, and only what may go in the Tray drags there")
    func safety() async throws {
        let scanned = try await Scanned([
            ("report.pdf", 300_000), ("Old Projects/Archive.photoslibrary/database/Photos.sqlite", 200_000),
            ("Old Projects/notes.txt", 1_000), ("synced.txt", 50_000), ("box/kept.bin", 40_000),
        ], synced: ["synced.txt"], links: [("link", "report.pdf")])
        defer { scanned.remove() }
        let model = scanned.model
        model.lensColoring = .safety
        model.addUserRule(.lockOriginal, for: scanned.folder + "/box/kept.bin")

        let review = ItemSafety(band: .review, mayStage: true)
        #expect(try await scanned.safety("report.pdf") == review)
        // A library somewhere inside makes the folder app data: it goes in the Tray only after asking.
        #expect(try await scanned.safety("Old Projects") == ItemSafety(band: .appData, mayStage: true))
        #expect(try await scanned.safety("Old Projects/Archive.photoslibrary") == ItemSafety(band: .appData, mayStage: true))
        #expect(try await scanned.safety("Old Projects/Archive.photoslibrary/database") == ItemSafety(band: .appData, mayStage: false))
        #expect(try await scanned.safety("synced.txt") == ItemSafety(band: .synced, mayStage: false))
        #expect(try await scanned.safety("link") == ItemSafety(band: .review, mayStage: false))
        // Removing the folder would take the locked original along.
        #expect(try await scanned.safety("box") == ItemSafety(band: .protected, mayStage: false))
        #expect(try await scanned.safety("box/kept.bin") == ItemSafety(band: .protected, mayStage: false))
        // Nothing app data is ever colored as rebuilding itself.
        #expect(try await scanned.safety("Old Projects").band != .rebuildsAutomatically)

        // Only what may go in the Tray drags.
        for relative in ["report.pdf", "Old Projects", "Old Projects/Archive.photoslibrary"] {
            #expect(model.lensDrag(for: try scanned.index(relative)) != nil, "\(relative)")
        }
        for relative in ["synced.txt", "link", "box", "box/kept.bin", "Old Projects/Archive.photoslibrary/database"] {
            #expect(model.lensDrag(for: try scanned.index(relative)) == nil, "\(relative)")
        }
    }

    @Test("A segment or tile dropped on the Tray stages as Add to Tray would, and the Tray checks it again")
    func drops() async throws {
        let scanned = try await Scanned([
            ("report.pdf", 300_000), ("Old Projects/Archive.photoslibrary/database/Photos.sqlite", 200_000),
            ("synced.txt", 50_000), ("box/kept.bin", 40_000),
        ], synced: ["synced.txt"])
        defer { scanned.remove() }
        let model = scanned.model
        model.addUserRule(.lockOriginal, for: scanned.folder + "/box/kept.bin")
        func payload(_ relative: String) throws -> String {
            try #require(model.lensDragPayload(for: try scanned.index(relative)))
        }

        let report = try payload("report.pdf")
        #expect(model.stageDropped([report]))
        #expect(model.tray.contains("largest:\(scanned.folder)/report.pdf"))
        #expect(model.tray.items.first?.source == .largest)
        // Dropping it again takes it, and stages it once.
        #expect(model.stageDropped([report]))
        #expect(model.tray.count == 1)

        // App data asks first, and nothing goes in until the person says yes.
        #expect(model.stageDropped([try payload("Old Projects")]))
        #expect(model.isConfirmingAppData)
        #expect(!model.tray.contains("largest:\(scanned.folder)/Old Projects"))
        model.isConfirmingAppData = false
        #expect(model.tray.count == 1)

        // The Tray checks again whatever a drag carries: synced items, a folder holding a locked
        // original, and anything not in the scan are refused.
        #expect(!model.stageDropped([try payload("synced.txt")]))
        #expect(!model.stageDropped([try payload("box")]))
        #expect(!model.stageDropped(["raker-item:largest:\(scanned.folder)/missing.bin"]))
        #expect(!model.stageDropped(["raker-item:largest:/etc/hosts"]))
        // Text dropped from elsewhere never stages anything.
        #expect(!model.stageDropped(["largest:\(scanned.folder)/report.pdf"]))
        #expect(model.tray.count == 1)

        // Add to Tray in the list refuses the folder holding the locked original too.
        model.setStaged([try scanned.index("box")], true)
        #expect(model.tray.count == 1)
    }

    @Test("Hovering the lens lights up the row its item belongs to, and hovering a row lights up its segments")
    func hover() async throws {
        let scanned = try await Scanned([
            ("a/a1/x.bin", 400_000), ("a/a2.bin", 100_000), ("b.bin", 200_000), ("c.bin", 100_000),
        ])
        defer { scanned.remove() }
        let model = scanned.model
        let a = try scanned.index("a")
        let a1 = try scanned.index("a/a1")
        let x = try scanned.index("a/a1/x.bin")
        let b = try scanned.index("b.bin")
        let tree = try scanned.tree
        #expect(model.lensRows == [a, b, try scanned.index("c.bin")])

        // A segment deep in a: its row is a's.
        model.lensHovered = .item(x)
        #expect(model.lensHoveredRow == a)
        // Lit: x and the folders back to the center.
        #expect(model.lensHighlight == [.item(x), .item(a1), .item(a)])
        model.lensHovered = .item(b)
        #expect(model.lensHoveredRow == b)
        model.lensHovered = .smaller(parent: tree.root)
        #expect(model.lensHoveredRow == nil)

        // a's row hovered: a, and everything inside it the lens draws, light up; b doesn't.
        model.lensHovered = .item(a)
        let lit = model.lensHighlight
        #expect(lit.isSuperset(of: [.item(a), .item(a1), .item(x), .item(try scanned.index("a/a2.bin"))]))
        #expect(!lit.contains(.item(b)))
        // The treemap's tiles light up the same way.
        let tiles = model.lensTreemap(width: 800, height: 600)
        let litTiles = model.lensHighlight(among: tiles.map(\.key))
        #expect(litTiles.contains(.item(a1)) && !litTiles.contains(.item(b)))

        // Zoomed into a, the rows are a's items, and x's row is a1's.
        model.browsedIndex = a
        #expect(model.lensRows == [a1, try scanned.index("a/a2.bin")])
        model.lensHovered = .item(x)
        #expect(model.lensHoveredRow == a1)
    }

    @Test("A row of an item too small to draw on its own lights up the smaller items holding it")
    func smallerItems() async throws {
        let scanned = try await Scanned([("big.bin", 10_000_000), ("tiny.bin", 1), ("tinier.bin", 1)])
        defer { scanned.remove() }
        let model = scanned.model
        let tree = try scanned.tree
        let tiny = try scanned.index("tiny.bin")
        #expect(model.lensSegments.contains { $0.key == .smaller(parent: tree.root) })
        #expect(!model.lensSegments.contains { $0.key == .item(tiny) })
        #expect(model.lensRows.contains(tiny))
        model.lensHovered = .item(tiny)
        #expect(model.lensHighlight == [.item(tiny), .smaller(parent: tree.root)])
        #expect(model.lensHoveredRow == tiny)
    }

    @Test("The treemap is of the folder shown, laid out once per size, and starts afresh with each scan")
    func treemap() async throws {
        let scanned = try await Scanned([
            ("a/a1/x.bin", 400_000), ("a/a2.bin", 100_000), ("b.bin", 200_000), ("c.bin", 100_000),
        ])
        defer { scanned.remove() }
        let model = scanned.model
        let tree = try scanned.tree
        model.spaceLens.layout = .treemap

        let tiles = model.lensTreemap(width: 800.4, height: 600)
        #expect(Set(tiles.filter { $0.depth == 1 }.map(\.key)) == Set(tree.children(of: tree.root).map { .item($0) }))
        #expect(model.spaceLens.treemapKeys(of: tree.root) == tiles.map(\.key))
        // Less than a point more is the same layout.
        #expect(model.lensTreemap(width: 800.9, height: 600.2) == tiles)
        let a = try scanned.index("a")
        let tileA = try #require(tiles.first { $0.key == .item(a) })
        #expect(tileA.showsItems)
        #expect(model.spaceLens.treemapBranches(of: tree.root)[a] == tileA.branch)
        // Nothing for a folder whose treemap isn't laid out.
        #expect(model.spaceLens.treemapKeys(of: a).isEmpty)

        // Zoomed into a: its items fill the treemap.
        model.browsedIndex = a
        let zoomed = model.lensTreemap(width: 800, height: 600)
        #expect(Set(zoomed.filter { $0.depth == 1 }.map(\.key)) == Set(tree.children(of: a).map { .item($0) }))

        // Another scan of the folder lays out its own tree.
        try Data(repeating: 1, count: 300_000).write(to: URL(fileURLWithPath: scanned.folder + "/d.bin"))
        try await scanned.rescan()
        let rescanned = model.lensTreemap(width: 800, height: 600)
        let d = try scanned.index("d.bin")
        #expect(rescanned.contains { $0.key == .item(d) && $0.depth == 1 })
    }

    @Test("A change to the person's rules works every item out again")
    func rulesChange() async throws {
        let scanned = try await Scanned([("report.pdf", 300_000), ("notes.txt", 10_000)])
        defer { scanned.remove() }
        let model = scanned.model
        #expect(try await scanned.safety("report.pdf") == ItemSafety(band: .review, mayStage: true))
        model.addUserRule(.exclude, for: scanned.folder + "/report.pdf")
        #expect(try await scanned.safety("report.pdf") == ItemSafety(band: .protected, mayStage: false))
        #expect(model.lensDrag(for: try scanned.index("report.pdf")) == nil)
    }
}
