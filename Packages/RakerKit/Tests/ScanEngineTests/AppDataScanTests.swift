import FileSystemKit
import Foundation
import RakerModel
import RuleEngine
import SafetyPolicy
import Testing
@testable import ScanEngine

private struct NoApps: AppDirectory {
    func installedApp(bundleID: String) -> InstalledApp? { nil }
    func isRunning(bundleID: String) -> Bool { false }
}

private extension Finding {
    var path: String {
        if case .file(let ref) = subject { return ref.path }
        return ""
    }
}

private struct NoMetadata: FileMetadataSource {
    func lastOpened(_ path: String) -> Date? { nil }
    func downloadSource(_ path: String) -> DownloadSource? { nil }
}

/// A fake home with data apps manage: Trice's library in its sandbox, Gosmos's learning
/// progress, a Photos library and a Logic project, beside caches and the person's downloads.
private struct AppDataHome {
    static let trice = "home/Library/Containers/com.jobloom.trice/Data/Library/Application Support/Trice"
    static let protected = [
        trice + "/library.json", trice + "/Media/clip.mp4",
        "home/Library/Application Support/Gosmos/learner.sqlite", "home/Library/Application Support/Gosmos/learner.sqlite-wal",
        "home/Pictures/Photos Library.photoslibrary/database/Photos.sqlite",
        "home/Pictures/Photos Library.photoslibrary/originals/A/IMG_0001.heic",
        "home/Music/Song.logicx/Media/take1.wav",
    ]

    let fixture: Fixture
    let environment: PathEnvironment
    let managed: [ManagedLocation]

    init() throws {
        fixture = try Fixture()
        environment = PathEnvironment(home: fixture.path + "/home", userRoot: fixture.path, userDirectory: fixture.path + "/0",
                                      userTemporary: fixture.path + "/T", userCache: fixture.path + "/C")
        managed = try RulePackLoader.baseline().managedData(in: environment)
        for path in Self.protected {
            try fixture.file(path, bytes: 300_000)
        }
        try fixture.file("home/Library/Containers/com.jobloom.trice/Data/Library/Caches/thumbnails/t1.jpg", bytes: 40_000)
        try fixture.file("home/Library/Containers/com.jobloom.trice/Data/tmp/upload.part", bytes: 30_000)
        try fixture.file("home/Library/Application Support/Gosmos/Logs/today.log", bytes: 10_000)
        try fixture.file("home/Library/Caches/com.example.App/data.bin", bytes: 50_000)
        try fixture.file("home/Downloads/clip.mp4", bytes: 300_000)
        try fixture.file("home/Downloads/Installer.dmg", bytes: 200_000)
    }

    func path(_ relative: String) -> String { fixture.path + "/" + relative }

    /// Whether removing `path` would remove app data: it's protected, or a folder holding some.
    func reachesAppData(_ path: String) -> Bool {
        Self.protected.map(self.path).contains { $0 == path || $0.hasPrefix(path + "/") }
    }
}

@Suite("Data apps manage, in scans")
struct AppDataScanTests {
    @Test("No rule finds app data, however widely it reaches, and nothing selected by default is app data")
    func rules() async throws {
        let home = try AppDataHome()
        defer { home.fixture.remove() }
        let baseline = try RulePackLoader.baseline()
        func rule(_ id: String, _ path: String) -> Rule {
            Rule(id: id, title: id, explanation: "e", ifRemoved: "i", category: "caches", safety: .regenerable,
                 targets: [RuleTarget(path: path, scope: .item)])
        }
        // Wider than any real rule: whole sandboxes, everything in their Library, all of Application Support.
        let wide = RulePack(version: "test", rules: [
            rule("sandboxes", "~/Library/Containers/*"),
            rule("sandbox.caches", "~/Library/Containers/*/Data/Library/Caches/*"),
            rule("sandbox.tmp", "~/Library/Containers/*/Data/tmp/*"),
            rule("sandbox.library", "~/Library/Containers/*/Data/Library/*"),
            rule("gosmos", "~/Library/Application Support/Gosmos/*"),
            rule("support", "~/Library/Application Support/*"),
            rule("pictures", "~/Pictures/*"),
            rule("music", "~/Music/*"),
        ], managedData: baseline.managedData)

        for pack in [baseline, wide] {
            let report = await RuleScanner(pack: pack, environment: home.environment, apps: NoApps()).scan()
            #expect(!report.findings.isEmpty)
            for finding in report.findings {
                #expect(!home.reachesAppData(finding.path), "\(pack.version): \(finding.path)")
            }
            // What the app stages for you, and what `raker clean` cleans by default.
            #expect(!report.findings.filter { $0.preselected }.contains { home.reachesAppData($0.path) })
        }

        // A sandbox's caches and temporary files can still be found, and so can Gosmos's logs.
        let report = await RuleScanner(pack: wide, environment: home.environment, apps: NoApps()).scan()
        let found = Set(report.findings.map(\.path))
        #expect(found.contains(home.path("home/Library/Containers/com.jobloom.trice/Data/Library/Caches/thumbnails")))
        #expect(found.contains(home.path("home/Library/Containers/com.jobloom.trice/Data/tmp/upload.part")))
        #expect(found.contains(home.path("home/Library/Application Support/Gosmos/Logs")))
    }

    @Test("Downloads and Large & Old list app data for what it is, and a library package as one item")
    func personalFiles() async throws {
        let home = try AppDataHome()
        defer { home.fixture.remove() }
        try home.fixture.file("home/Downloads/Demo.logicx/Media/a.wav", bytes: 150_000)
        try home.fixture.file("home/Downloads/Catalog.lrcat", bytes: 150_000)
        let finder = PersonalFileFinder(metadata: NoMetadata(), installedAppNames: ["Catalog", "Demo"],
                                        homeDirectory: home.environment.home, managedData: home.managed,
                                        cloudFiles: CloudFileProbe())

        let downloadsTree = try await ScanEngine().scan(ScanScope(path: home.path("home/Downloads"))).tree
        let downloads = Dictionary(uniqueKeysWithValues: finder.downloads(in: downloadsTree).map {
            (($0.path as NSString).lastPathComponent, $0)
        })
        let logic = try #require(downloads["Demo.logicx"])
        #expect(logic.managingApp?.name == "Logic Pro")
        #expect(logic.constraints.contains(.managedByApp(name: "Logic Pro", bundleIDs: ["com.apple.logic10"])))
        #expect(logic.category == "managed")
        #expect(logic.explanation.hasPrefix("Logic Pro project."))
        let catalog = try #require(downloads["Catalog.lrcat"])
        #expect(catalog.managingApp?.name == "Lightroom Classic")
        // Never an installer or an old download, whatever its name says.
        #expect(!(logic.evidence + catalog.evidence).contains { if case .appInstalled = $0 { true } else { false } })
        #expect(downloads["clip.mp4"]?.managingApp == nil)
        #expect(downloads.values.allSatisfy { !$0.preselected })

        let tree = try await ScanEngine().scan(ScanScope(path: home.environment.home)).tree
        let large = finder.largeFiles(in: tree, criteria: .init(minimumSize: 100_000))
        let paths = Set(large.map(\.path))
        #expect(paths.contains(home.path("home/Pictures/Photos Library.photoslibrary")))
        #expect(paths.contains(home.path("home/Music/Song.logicx")))
        #expect(paths.contains(home.path("home/Downloads/clip.mp4")))
        // Nothing inside a library package, and nothing in ~/Library, is listed on its own.
        #expect(!paths.contains { $0.contains(".photoslibrary/") || $0.contains(".logicx/") || $0.contains("/Library/") })
        let photos = try #require(large.first { $0.path.hasSuffix(".photoslibrary") })
        #expect(photos.managingApp?.name == "Photos")
        #expect(photos.size.allocated >= 600_000)
        #expect(large.allSatisfy { !$0.preselected })
    }

    @Test("Explaining a location names the app that manages it")
    func explainer() throws {
        let home = try AppDataHome()
        defer { home.fixture.remove() }
        let explainer = LocationExplainer(pack: try RulePackLoader.baseline(), environment: home.environment, apps: NoApps())
        let clip = explainer.explain(home.path(AppDataHome.trice + "/Media/clip.mp4"), measuring: false)
        #expect(clip.managedData?.id == "trice.library")
        #expect(clip.verdict == .selectionOnly(.managedByApp))
        let cache = explainer.explain(home.path("home/Library/Containers/com.jobloom.trice/Data/Library/Caches/thumbnails"),
                                      measuring: false)
        #expect(cache.managedData == nil)
        #expect(cache.verdict == .allowed)
    }
}
