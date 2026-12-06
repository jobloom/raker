import FileSystemKit
import Foundation
import RakerModel
import RuleEngine
import SafetyPolicy
import ScanEngine
import Testing
@testable import DuplicateEngine

/// A fake home where some copies are data an app manages.
private struct Home {
    let root: String
    var home: String { root + "/home" }
    let managed: [ManagedLocation]

    static let trice = "Library/Containers/com.jobloom.trice/Data/Library/Application Support/Trice"

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-appdata-dupes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try FileStatus.resolvedPath(base.path)
        let environment = PathEnvironment(home: root + "/home", userRoot: root, userDirectory: root + "/0",
                                          userTemporary: root + "/T", userCache: root + "/C")
        managed = try RulePackLoader.baseline().managedData(in: environment)
    }

    /// Writes 300 KB of a pattern seeded by `seed`: the same seed, the same content.
    @discardableResult
    func file(_ relative: String, seed: UInt8, modified: Date? = nil) throws -> String {
        let path = home + "/" + relative
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data((0 ..< 300_000).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ Int(seed)) }).write(to: URL(fileURLWithPath: path))
        if let modified { try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: path) }
        return path
    }

    func sets() async throws -> [DuplicateSet] {
        let tree = try await ScanEngine().scan(ScanScope(path: home)).tree
        return await DuplicateFinder(options: .init(minimumSize: 100_000, homeDirectory: home, managedData: managed)).find(in: tree)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: root)
    }
}

@Suite("Data apps manage, in duplicates")
struct AppDataDuplicateTests {
    @Test("A copy of a Trice video in Downloads is the one offered; Trice's copy always stays")
    func downloadsCopyOffered() async throws {
        let home = try Home()
        defer { home.remove() }
        let library = try home.file(Home.trice + "/Media/clip.mp4", seed: 3, modified: Date(timeIntervalSinceNow: -86_400))
        let download = try home.file("Downloads/clip.mp4", seed: 3)
        // A cache copy in ~/Library isn't app data, so it isn't compared at all.
        try home.file("Library/Caches/com.example.App/clip.bin", seed: 3)

        let sets = try await home.sets()
        let set = try #require(sets.first { $0.files.contains { $0.path == download } })
        #expect(set.files.map(\.path).sorted() == [library, download].sorted())
        let kept = try #require(set.files.first { $0.path == library })
        #expect(kept.isProtected)
        #expect(kept.managedBy?.id == "trice.library")

        for strategy in SurvivorStrategy.allCases {
            let keeper = strategy.keeper(in: set, home: home.home)
            #expect(keeper.path == library, "\(strategy)")
            // Asking to remove every copy still offers only the one in Downloads.
            let offered = set.findings(removing: Set(set.files.map(\.path)), keeping: keeper)
            #expect(offered.map(\.id) == ["duplicates:\(download)"], "\(strategy)")
            #expect(offered.first?.evidence == [.duplicateOf(path: library, identity: kept.identity)])
        }
        // Only the copy that can go counts toward what removing copies frees.
        let downloaded = try #require(set.files.first { $0.path == download })
        #expect(set.reclaimable(keeping: library) == downloaded.reclaimable)
        #expect(set.reclaimable(keeping: download) == 0)
    }

    @Test("A set whose copies an app all manages isn't offered, and every app copy stays")
    func protectedSets() async throws {
        let home = try Home()
        defer { home.remove() }
        try home.file(Home.trice + "/Media/a.mp4", seed: 4)
        try home.file(Home.trice + "/Media/b.mp4", seed: 4)
        let song = try home.file("Music/Music/Media.localized/Music/Artist/song.m4a", seed: 5,
                                 modified: Date(timeIntervalSinceNow: -400 * 86_400))
        let copy = try home.file("Documents/song.m4a", seed: 5)
        let second = try home.file(Home.trice + "/Media/song.m4a", seed: 5)

        let sets = try await home.sets()
        #expect(!sets.contains { $0.files.allSatisfy(\.isProtected) })
        #expect(!sets.contains { $0.files.contains { $0.path.hasSuffix("/a.mp4") } })
        let songs = try #require(sets.first { $0.files.contains { $0.path == copy } })
        #expect(Set(songs.files.filter(\.isProtected).map(\.path)) == [song, second])
        for strategy in SurvivorStrategy.allCases {
            let keeper = strategy.keeper(in: songs, home: home.home)
            #expect(keeper.isProtected, "\(strategy)")
            #expect(songs.findings(removing: Set(songs.files.map(\.path)), keeping: keeper).map(\.id) == ["duplicates:\(copy)"])
        }
    }
}
