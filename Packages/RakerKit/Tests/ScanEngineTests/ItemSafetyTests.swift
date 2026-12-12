import FileSystemKit
import Foundation
import RuleEngine
import SafetyPolicy
import SpaceIndex
import Testing
@testable import ScanEngine

/// Synced and unreadable items by path; everything else is local.
private struct Cloud: CloudFileChecking {
    var synced: Set<String> = []
    var unknown: Set<String> = []
    func status(of path: String) -> CloudStatus {
        synced.contains(path) ? .synced : unknown.contains(path) ? .unknown : .local
    }
}

/// A fake home with data apps manage beside caches, logs and the person's own files, scanned.
private struct SafetyHome {
    static let trice = "home/Library/Containers/com.jobloom.trice/Data/Library/Application Support/Trice"

    let fixture: Fixture
    let environment: PathEnvironment
    let pack: RulePack
    let tree: SizeTree

    init() async throws {
        fixture = try Fixture()
        environment = PathEnvironment(home: fixture.path + "/home", userRoot: fixture.path, userDirectory: fixture.path + "/0",
                                      userTemporary: fixture.path + "/T", userCache: fixture.path + "/C")
        pack = try RulePackLoader.baseline()
        for (path, bytes) in [
            (Self.trice + "/library.json", 20_000), (Self.trice + "/Media/clip.mp4", 300_000),
            ("home/Library/Application Support/Gosmos/learner.sqlite", 50_000),
            ("home/Pictures/Photos Library.photoslibrary/database/Photos.sqlite", 200_000),
            ("home/Music/Music/Media/song.m4a", 100_000),
            ("home/Movies/Old Projects/Archive.photoslibrary/database/Photos.sqlite", 100_000),
            ("home/Movies/Old Projects/notes.txt", 1_000),
            ("home/Library/Caches/com.example.App/data.bin", 50_000),
            ("home/Library/Caches/com.apple.Safari/cache.db", 50_000),
            ("home/Library/Caches/ms-playwright/chromium/chrome", 80_000),
            ("home/Library/Logs/DiagnosticReports/crash.ips", 5_000),
            ("home/.cache/pip/wheel.whl", 30_000),
            ("home/.cache/huggingface/hub/model.bin", 90_000),
            ("home/Library/Keychains/login.keychain-db", 10_000),
            ("home/Downloads/clip.mp4", 300_000),
            ("home/Downloads/keep.zip", 10_000),
            ("home/Documents/notes.txt", 5_000),
            ("home/Documents/odd.bin", 5_000),
            ("home/Library/Caches/com.example.Locked/kept/original.bin", 5_000),
        ] {
            try fixture.file(path, bytes: bytes)
        }
        try FileManager.default.createSymbolicLink(atPath: fixture.path + "/home/Downloads/link",
                                                   withDestinationPath: fixture.path + "/home/Downloads/clip.mp4")
        tree = try await ScanEngine().scan(ScanScope(path: fixture.path + "/home")).tree
    }

    func path(_ relative: String) -> String { fixture.path + "/" + relative }

    func policy(exclusions: [String] = [], locked: [String] = []) -> SafetyPolicy {
        SafetyPolicy(homeDirectory: environment.home, exclusions: exclusions, lockedOriginals: locked,
                     managedData: pack.managedData(in: environment))
    }

    func classifier(cloud: Cloud = Cloud(), exclusions: [String] = [], locked: [String] = [], now: Date = Date())
        -> ItemSafetyClassifier {
        ItemSafetyClassifier(policy: policy(exclusions: exclusions, locked: locked), cloudFiles: cloud, pack: pack,
                             environment: environment, now: now)
    }

    func safety(_ relative: String, _ classifier: ItemSafetyClassifier) throws -> ItemSafety {
        let index = try #require(tree.index(ofPath: path(relative)), "\(relative) isn't in the scan")
        return classifier.safety(of: index, in: tree, holdingLibraries: classifier.foldersHoldingLibraries(in: tree))
    }
}

@Suite("Item safety")
struct ItemSafetyTests {
    @Test("Data apps manage, and folders that hold some, are app data, never rebuilding itself")
    func appData() async throws {
        let home = try await SafetyHome()
        defer { home.fixture.remove() }
        let classifier = home.classifier()
        for relative in [
            SafetyHome.trice, SafetyHome.trice + "/Media/clip.mp4", "home/Library/Containers/com.jobloom.trice",
            "home/Library/Application Support/Gosmos/learner.sqlite", "home/Library/Application Support/Gosmos",
            "home/Pictures/Photos Library.photoslibrary", "home/Music/Music",
            // Only the scan tells that this folder holds a library someone moved into it.
            "home/Movies/Old Projects", "home/Movies/Old Projects/Archive.photoslibrary",
        ] {
            let safety = try home.safety(relative, classifier)
            #expect(safety == ItemSafety(band: .appData, mayStage: true), "\(relative)")
        }
        // Inside a library: part of it, which only goes with the whole library.
        #expect(try home.safety("home/Pictures/Photos Library.photoslibrary/database", classifier)
            == ItemSafety(band: .appData, mayStage: false))
        // The folders around them are the home folder's own.
        for relative in ["home/Pictures", "home/Music", "home/Movies", "home/Library/Containers", "home/Library/Application Support"] {
            #expect(try home.safety(relative, classifier).band == .protected, "\(relative)")
        }
        let holders = classifier.foldersHoldingLibraries(in: home.tree)
        #expect(holders.contains(try #require(home.tree.index(ofPath: home.path("home/Movies/Old Projects")))))
        #expect(!holders.contains(try #require(home.tree.index(ofPath: home.path("home/Downloads")))))
    }

    @Test("What a rule says rebuilds itself does, and the more careful rule wins")
    func rules() async throws {
        let home = try await SafetyHome()
        defer { home.fixture.remove() }
        let classifier = home.classifier()
        let rebuilds = ItemSafety(band: .rebuildsAutomatically, mayStage: true)
        let review = ItemSafety(band: .review, mayStage: true)
        #expect(try home.safety("home/Library/Caches/com.example.App", classifier) == rebuilds)
        #expect(try home.safety("home/Library/Caches/com.example.App/data.bin", classifier) == rebuilds)
        #expect(try home.safety("home/.cache/pip", classifier) == rebuilds)
        // macOS's own caches are for review, though every app's cache folder rebuilds.
        #expect(try home.safety("home/Library/Caches/com.apple.Safari", classifier) == review)
        // Browsers Playwright downloaded are for review, and so is the cache folder holding them.
        #expect(try home.safety("home/Library/Caches/ms-playwright/chromium", classifier) == review)
        #expect(try home.safety("home/Library/Caches/ms-playwright", classifier) == review)
        // The hidden-cache rule leaves Hugging Face out: its models are for review.
        #expect(try home.safety("home/.cache/huggingface", classifier) == review)
        #expect(try home.safety("home/.cache/huggingface/hub/model.bin", classifier) == review)
        // Crash reports count only once they're 30 days old.
        #expect(try home.safety("home/Library/Logs/DiagnosticReports/crash.ips", classifier) == review)
        let later = home.classifier(now: Date().addingTimeInterval(31 * 86_400))
        #expect(try home.safety("home/Library/Logs/DiagnosticReports/crash.ips", later) == rebuilds)
        // The folder a rule empties stays itself.
        #expect(try home.safety("home/Library/Logs/DiagnosticReports", later) == review)
        // The person's own files are theirs to review.
        #expect(try home.safety("home/Downloads/clip.mp4", classifier) == review)
    }

    @Test("Protected, excluded, locked, synced and unreadable items never go in the Tray")
    func refusals() async throws {
        let home = try await SafetyHome()
        defer { home.fixture.remove() }
        let classifier = home.classifier(
            cloud: Cloud(synced: [home.path("home/Documents/notes.txt")], unknown: [home.path("home/Documents/odd.bin")]),
            exclusions: [home.path("home/Downloads/keep.zip")],
            locked: [home.path("home/Library/Caches/com.example.Locked/kept")])
        let protected = ItemSafety(band: .protected, mayStage: false)
        #expect(try home.safety("home/Library/Keychains/login.keychain-db", classifier) == protected)
        #expect(try home.safety("home/Library/Caches", classifier) == protected)
        #expect(try home.safety("home/Downloads", classifier) == protected)
        #expect(try home.safety("home/Downloads/keep.zip", classifier) == protected)
        #expect(try home.safety("home/Library/Caches/com.example.Locked/kept", classifier) == protected)
        // A cache folder holding what the person locked can't go either: it would take it along.
        #expect(try home.safety("home/Library/Caches/com.example.Locked", classifier) == protected)
        // The safety policy itself tells: Space Lens, the Tray and cleaning all ask it.
        let policy = home.policy(exclusions: [home.path("home/Downloads/keep.zip")],
                                 locked: [home.path("home/Library/Caches/com.example.Locked/kept")])
        #expect(policy.keptItem(inside: home.path("home/Library/Caches"))?.isLockedOriginal == true)
        #expect(policy.keptItem(inside: home.path("home/Library/Caches/com.example.Locked/kept")) == nil)
        #expect(policy.keptItem(inside: home.path("home/Library/Caches/com.example.App")) == nil)
        #expect(try home.safety("home/Documents/notes.txt", classifier) == ItemSafety(band: .synced, mayStage: false))
        #expect(try home.safety("home/Documents/odd.bin", classifier) == protected)
        // A symlink is listed, but never staged: removing it would never free the space it shows.
        #expect(try home.safety("home/Downloads/link", classifier) == ItemSafety(band: .review, mayStage: false))
    }
}
