import Darwin
import FileSystemKit
import Foundation
import RakerModel
import SafetyPolicy
import ScanEngine
import Testing
@testable import DuplicateEngine

/// A throwaway folder tree with controllable contents.
private struct Fixture {
    let path: String

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-dupes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        path = try FileStatus.resolvedPath(base.path)
    }

    /// Writes `bytes` bytes of a repeating pattern seeded by `seed`.
    @discardableResult
    func file(_ relative: String, bytes: Int, seed: UInt8 = 1, modified: Date? = nil) throws -> String {
        let full = path + "/" + relative
        try FileManager.default.createDirectory(atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let data = Data((0 ..< bytes).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
        try data.write(to: URL(fileURLWithPath: full))
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: full)
        }
        return full
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: path)
    }
}

/// Synced items, and everything inside synced folders, as iCloud reports them.
private struct SyncedFiles: CloudFileChecking {
    var paths: Set<String>
    var unreadable: Set<String> = []
    func status(of path: String) -> CloudStatus {
        if paths.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return .synced }
        return unreadable.contains(path) ? .unknown : .local
    }
}

/// Counts which paths are asked about.
private final class CountingCloud: CloudFileChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [String] = []

    var paths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return asked
    }

    func status(of path: String) -> CloudStatus {
        lock.lock()
        asked.append(path)
        lock.unlock()
        return .local
    }
}

@Suite("DuplicateFinder")
struct DuplicateFinderTests {
    @Test("Only files that share a size with another one are checked for cloud sync")
    func cloudChecksOnlyForSizeMatches() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.file("a/one.bin", bytes: 50_000)
        let second = try fixture.file("b/nested/two.bin", bytes: 50_000)
        try fixture.file("a/unique.bin", bytes: 60_000)
        try fixture.file("c/other.bin", bytes: 70_000, seed: 3)
        let tree = try await ScanEngine().scan(ScanScope(path: fixture.path)).tree
        let cloud = CountingCloud()
        let sets = await DuplicateFinder(options: .init(minimumSize: 1_000, homeDirectory: fixture.path), cloudFiles: cloud)
            .find(in: tree)
        #expect(sets.count == 1)
        #expect(Set(cloud.paths) == [first, second])
    }

    @Test("Downloaded cloud files, synced folders and unreadable cloud status are excluded from duplicate comparisons")
    func materializedCloudFiles() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let cloud = try fixture.file("Documents/cloud.bin", bytes: 50_000)
        try fixture.file("Documents/local.bin", bytes: 50_000)
        try fixture.file("Desktop/local-copy.bin", bytes: 50_000)
        try fixture.file("SyncedFolder/another-copy.bin", bytes: 50_000)
        let unreadable = try fixture.file("Pictures/unreadable.bin", bytes: 50_000)
        let tree = try await ScanEngine().scan(ScanScope(path: fixture.path)).tree
        let finder = DuplicateFinder(options: .init(minimumSize: 1_000, homeDirectory: fixture.path),
                                     cloudFiles: SyncedFiles(paths: [cloud, fixture.path + "/SyncedFolder"], unreadable: [unreadable]))
        let sets = await finder.find(in: tree)
        #expect(sets.count == 1)
        #expect(sets.first?.files.map { ($0.path as NSString).lastPathComponent }.sorted() == ["local-copy.bin", "local.bin"])
    }

    private func sets(in fixture: Fixture, minimumSize: UInt64 = 1_000) async throws -> [DuplicateSet] {
        let tree = try await ScanEngine().scan(ScanScope(path: fixture.path)).tree
        return await DuplicateFinder(options: .init(minimumSize: minimumSize, homeDirectory: fixture.path)).find(in: tree)
    }

    @Test("Finds identical files in different folders and ignores look-alikes")
    func identicalFiles() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.file("Pictures/beach.jpg", bytes: 200_000, seed: 7)
        try fixture.file("Downloads/beach (1).jpg", bytes: 200_000, seed: 7)
        try fixture.file("Desktop/backup/beach.jpg", bytes: 200_000, seed: 7)
        try fixture.file("Documents/other.bin", bytes: 200_000, seed: 9)
        // Same size, same first and last 16 KB, different middle.
        var different = Data((0 ..< 200_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        different[100_000] ^= 0xFF
        try different.write(to: URL(fileURLWithPath: fixture.path + "/Documents/almost.jpg"))

        let found = try await sets(in: fixture)

        #expect(found.count == 1)
        let set = try #require(found.first)
        #expect(set.size == 200_000)
        #expect(set.files.map { ($0.path as NSString).lastPathComponent }.sorted() == ["beach (1).jpg", "beach.jpg", "beach.jpg"])
    }

    @Test("Hard links are one file, not duplicates")
    func hardLinks() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let original = try fixture.file("a/original.bin", bytes: 50_000)
        try FileManager.default.createDirectory(atPath: fixture.path + "/b", withIntermediateDirectories: true)
        #expect(link(original, fixture.path + "/b/link.bin") == 0)

        #expect(try await sets(in: fixture).isEmpty)
    }

    @Test("APFS clones are duplicates that free nothing")
    func clones() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let original = try fixture.file("a/original.bin", bytes: 300_000)
        guard clonefile(original, fixture.path + "/a/clone.bin", 0) == 0 else { return }  // not APFS

        let set = try #require(try await sets(in: fixture).first)

        #expect(set.sharesAllData)
        #expect(set.reclaimable(keeping: original) == 0)
    }

    @Test("Leaves out folders the user excluded")
    func exclusions() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.file("Pictures/a.bin", bytes: 50_000, seed: 3)
        try fixture.file("Backups/a.bin", bytes: 50_000, seed: 3)
        let tree = try await ScanEngine().scan(ScanScope(path: fixture.path)).tree

        let excluded = await DuplicateFinder(options: .init(minimumSize: 1_000, homeDirectory: fixture.path,
                                                            exclusions: [fixture.path + "/Backups"])).find(in: tree)

        #expect(excluded.isEmpty)
    }

    @Test("Skips small files, hidden folders, app bundles and ~/Library")
    func defaultExclusions() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.file("small1.txt", bytes: 500)
        try fixture.file("small2.txt", bytes: 500)
        try fixture.file(".hidden/a.bin", bytes: 50_000)
        try fixture.file("Tool.app/Contents/a.bin", bytes: 50_000)
        try fixture.file("Library/Caches/a.bin", bytes: 50_000)
        try fixture.file("Documents/a.bin", bytes: 50_000)

        #expect(try await sets(in: fixture).isEmpty)
    }
}

@Suite("SurvivorStrategy")
struct SurvivorStrategyTests {
    private func file(_ path: String, modified: TimeInterval) -> DuplicateFile {
        DuplicateFile(path: path, identity: FileIdentity(device: 1, inode: 1, size: 1, modificationTime: 0),
                      modified: Date(timeIntervalSince1970: modified), reclaimable: 1)
    }

    @Test("Picks the copy that looks like the original")
    func original() {
        let set = DuplicateSet(id: "x", size: 1, allocatedPerCopy: 1, files: [
            file("/Users/alex/Downloads/report.pdf", modified: 1),
            file("/Users/alex/Documents/report copy.pdf", modified: 2),
            file("/Users/alex/Documents/report.pdf", modified: 3),
        ])
        #expect(SurvivorStrategy.original.keeper(in: set, home: "/Users/alex").path == "/Users/alex/Documents/report.pdf")
    }

    @Test("Oldest, newest, shortest path and locked originals")
    func otherStrategies() {
        let set = DuplicateSet(id: "x", size: 1, allocatedPerCopy: 1, files: [
            file("/a/long/path/photo.jpg", modified: 100),
            file("/b/photo.jpg", modified: 300),
            file("/c/photo (1).jpg", modified: 200),
        ])
        #expect(SurvivorStrategy.oldest.keeper(in: set).path == "/a/long/path/photo.jpg")
        #expect(SurvivorStrategy.newest.keeper(in: set).path == "/b/photo.jpg")
        #expect(SurvivorStrategy.shortestPath.keeper(in: set).path == "/b/photo.jpg")
        #expect(SurvivorStrategy.newest.keeper(in: set, locked: ["/c/photo (1).jpg"]).path == "/c/photo (1).jpg")
        #expect(SurvivorStrategy.newest.keeper(in: set, locked: ["/a/long"]).path == "/a/long/path/photo.jpg")
    }

    @Test("The copy in the highest-ranked preferred folder stays; a locked original or an app's copy still wins")
    func preferredFolders() {
        let set = DuplicateSet(id: "x", size: 1, allocatedPerCopy: 1, files: [
            file("/Archive/2020/photo.jpg", modified: 100),
            file("/Archive/photo.jpg", modified: 50),
            file("/Desktop/photo.jpg", modified: 300),
            file("/Inbox/photo.jpg", modified: 10),
        ])
        // The highest-ranked folder that holds a copy wins, whatever the strategy prefers.
        #expect(SurvivorStrategy.oldest.keeper(in: set, preferred: ["/Desktop", "/Archive"]).path == "/Desktop/photo.jpg")
        #expect(SurvivorStrategy.oldest.keeper(in: set, preferred: ["/Missing", "/Archive/2020", "/Desktop"]).path
            == "/Archive/2020/photo.jpg")
        // Several copies in that folder: the strategy picks among them.
        #expect(SurvivorStrategy.oldest.keeper(in: set, preferred: ["/Archive"]).path == "/Archive/photo.jpg")
        #expect(SurvivorStrategy.newest.keeper(in: set, preferred: ["/Archive"]).path == "/Archive/2020/photo.jpg")
        // A folder with no copy changes nothing.
        #expect(SurvivorStrategy.oldest.keeper(in: set, preferred: ["/Elsewhere"]).path == "/Inbox/photo.jpg")
        // A name that only starts like the folder isn't inside it.
        #expect(SurvivorStrategy.oldest.keeper(in: set, preferred: ["/Desk"]).path == "/Inbox/photo.jpg")
        // A locked original still wins.
        #expect(SurvivorStrategy.oldest.keeper(in: set, locked: ["/Inbox/photo.jpg"], preferred: ["/Desktop"]).path
            == "/Inbox/photo.jpg")
        // So does a copy an app manages.
        var managed = set
        managed.files[3].managedBy = ManagedLocation(id: "example", title: "Example library", app: "Example",
                                                     paths: ["/Inbox"], explanation: "Example's library.")
        #expect(SurvivorStrategy.oldest.keeper(in: managed, preferred: ["/Desktop"]).path == "/Inbox/photo.jpg")
    }

    @Test("Recognizes copy-style names", arguments: [
        ("/x/report copy.pdf", true), ("/x/report copy 2.pdf", true), ("/x/report (1).pdf", true),
        ("/x/report 2.pdf", true), ("/x/report.pdf", false), ("/x/copyright.pdf", false), ("/x/2024 taxes.pdf", false),
    ])
    func copyNames(path: String, isCopy: Bool) {
        #expect(SurvivorStrategy.looksLikeCopy(path) == isCopy)
    }

    @Test("Findings never include the copy that stays")
    func findingsExcludeKeeper() {
        let set = DuplicateSet(id: "x", size: 10, allocatedPerCopy: 4_096, files: [
            file("/a/one.bin", modified: 1), file("/b/one.bin", modified: 2),
        ])
        let keeper = set.files[0]
        let findings = set.findings(removing: ["/a/one.bin", "/b/one.bin"], keeping: keeper)
        #expect(findings.count == 1)
        #expect(findings.first?.evidence == [.duplicateOf(path: "/a/one.bin", identity: keeper.identity)])
        #expect(findings.first?.safety == .review)
    }
}
