import FileSystemKit
import Foundation
import Persistence
import Testing
@testable import AppShell

private struct TimedOut: Error {}

private struct SyncedFiles: CloudFileChecking {
    let paths: Set<String>
    var unreadable: Set<String> = []
    func status(of path: String) -> CloudStatus {
        paths.contains(path) ? .synced : unreadable.contains(path) ? .unknown : .local
    }
}

@MainActor
private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw TimedOut() }
        try await Task.sleep(for: .milliseconds(20))
    }
}

/// An empty folder of its own, under the temporary directory.
private func makeFolder() throws -> String {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-largest-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return try FileStatus.resolvedPath(base.path)
}

private func write(_ count: Int, to path: String) throws {
    try Data(repeating: 0x42, count: count).write(to: URL(fileURLWithPath: path))
}

/// A model whose history, rules and Tray live in memory, after scanning `folder`.
@MainActor
private func scanned(_ folder: String) async throws -> AppModel {
    let model = AppModel(database: try AppDatabase.inMemory())
    model.scope = .folder(URL(fileURLWithPath: folder))
    model.startScan()
    try await waitUntil { model.phase == .finished }
    return model
}

@Suite("Largest Items in the app model")
@MainActor
struct LargestItemsModelTests {
    @Test("Largest Items marks downloaded cloud files and refuses to stage them")
    func cloudSelection() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let path = folder + "/report.pdf"
        try write(100_000, to: path)
        let model = AppModel(database: try AppDatabase.inMemory(), cloudFiles: SyncedFiles(paths: [path]))
        model.scope = .folder(URL(fileURLWithPath: folder))
        model.startScan()
        try await waitUntil { model.phase == .finished }
        let tree = try #require(model.report?.tree)
        model.selection = .largest
        model.largestSelection = [try #require(tree.index(ofPath: path))]
        let finding = try #require(model.inspectedFinding)
        #expect(finding.isSynced)
        #expect(!model.canStageFromExplorer(finding))
        model.toggleStaged(finding)
        #expect(model.tray.isEmpty)
    }

    @Test("A new scan starts afresh, without the old tree's selection, hover or Space Lens")
    func rescan() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try write(300_000, to: folder + "/a.bin")
        try write(200_000, to: folder + "/b.bin")
        let model = try await scanned(folder)

        let old = try #require(model.report?.tree)
        let b = try #require(old.children(of: old.root).first { old.name(of: $0) == "b.bin" })
        model.selection = .largest
        model.largestMode = .lens
        model.largestSelection = [b]
        model.lensHovered = .item(b)
        #expect(model.lensSegments.count == 2)

        try write(400_000, to: folder + "/c.bin")
        model.startScan()
        // Space Lens stays on screen while the new scan runs, still showing the old tree.
        #expect(model.lensSegments.count == 2)
        try await waitUntil { model.phase == .finished }

        let tree = try #require(model.report?.tree)
        #expect(model.largestSelection.isEmpty)
        #expect(model.inspectedLocation == tree.root)
        #expect(model.lensHovered == nil)
        let names = model.lensSegments.compactMap { segment -> String? in
            guard case .item(let index) = segment.key else { return nil }
            return tree.name(of: index)
        }
        #expect(names.sorted() == ["a.bin", "b.bin", "c.bin"])
    }

    @Test("Largest Items filters the scan by kind, lists hidden items only on request, and stages a match")
    func filters() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try write(300_000, to: folder + "/disk.dmg")
        try FileManager.default.createDirectory(atPath: folder + "/sub", withIntermediateDirectories: true)
        try write(200_000, to: folder + "/sub/movie.mov")
        try write(100_000, to: folder + "/.hidden.bin")
        let model = try await scanned(folder)
        let tree = try #require(model.report?.tree)
        model.selection = .largest
        func names() -> [String] { model.largestRows.map { tree.name(of: $0) } }

        // Hidden items stay out, and the list says how much space they take.
        #expect(names() == ["disk.dmg", "sub"])
        let hidden = try #require(model.largestHiddenItems)
        #expect(hidden.count == 1 && hidden.bytes >= 100_000)
        model.largestFilter.showsHidden = true
        #expect(names() == ["disk.dmg", "sub", ".hidden.bin"])
        #expect(model.largestHiddenItems == nil)

        // A kind lists matches from every folder below; nothing shows until they're found, and a
        // selected row the matches leave out is deselected.
        let disk = try #require(tree.index(ofPath: folder + "/disk.dmg"))
        model.largestSelection = [disk]
        model.largestFilter.kind = .media
        #expect(model.largestRows.isEmpty && model.isFilteringLargest)
        try await waitUntil { model.largestMatches != nil }
        #expect(names() == ["movie.mov"])
        #expect(model.largestSelection.isEmpty)
        let match = try #require(model.largestMatches?.first)
        model.setStaged([match], true)
        #expect(model.tray.items.map(\.finding.path) == [folder + "/sub/movie.mov"])

        await model.loadLargestDetails(for: model.largestRows)
        #expect(model.largestDetails[folder + "/sub/movie.mov"] != nil)

        // Disk images are installers' kind; the last matches stay until the new ones are in.
        model.largestFilter.kind = .installers
        #expect(names() == ["movie.mov"])
        try await waitUntil { !model.isFilteringLargest }
        #expect(names() == ["disk.dmg"])

        // Clearing keeps the view options, and the folder's own items come back.
        model.clearLargestFilters()
        #expect(model.largestFilter.kind == nil && model.largestFilter.showsHidden)
        #expect(model.largestMatches == nil)
        #expect(model.largestRows.count == 3)
    }

    @Test("A filter kept from the last scan looks again in the next one")
    func filterAcrossScans() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try write(300_000, to: folder + "/old.zip")
        let model = try await scanned(folder)
        model.largestFilter.name = "zip"
        try await waitUntil { model.largestMatches?.count == 1 }

        try write(400_000, to: folder + "/new.zip")
        model.startScan()
        try await waitUntil { model.phase == .finished }
        let tree = try #require(model.report?.tree)
        try await waitUntil { model.largestMatches?.count == 2 }
        #expect(model.largestRows.map { tree.name(of: $0) } == ["new.zip", "old.zip"])
    }

    @Test("Space Lens fills each ring, however many items a folder holds")
    func crowdedFolder() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try write(1_000_000, to: folder + "/big.bin")
        for number in 0 ..< 2_100 {
            try write(5_000, to: folder + "/small-\(number).bin")
        }
        let model = try await scanned(folder)

        let tree = try #require(model.report?.tree)
        let big = try #require(tree.children(of: tree.root).first { tree.name(of: $0) == "big.bin" })
        let ring = model.lensSegments.filter { $0.depth == 1 }
        #expect(ring.map(\.key) == [.item(big), .smaller(parent: tree.root)])
        #expect(abs((ring.last?.end ?? 0) - 1) < 1e-9)
    }
}
