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
    var filePath: String {
        if case .file(let ref) = subject { return ref.path }
        return ""
    }
}

/// A fake home whose caches hold what the person excluded or locked, and a Photos library.
private struct HeldHome {
    let fixture: Fixture
    let environment: PathEnvironment

    static let pack = RulePack(
        version: "test",
        rules: [
            Rule(id: "caches", title: "App caches", explanation: "e", ifRemoved: "i", category: "caches.apps",
                 safety: .regenerable, targets: [RuleTarget(path: "~/Library/Caches/*", scope: .item)]),
        ],
        managedData: [
            ManagedLocation(id: "photos.library", title: "Photos library", app: "Photos", bundleIDs: ["com.apple.Photos"],
                            extensions: ["photoslibrary"], explanation: "Photos."),
        ]
    )

    init() throws {
        fixture = try Fixture()
        environment = PathEnvironment(home: fixture.path + "/home", userRoot: fixture.path, userDirectory: fixture.path + "/0",
                                      userTemporary: fixture.path + "/T", userCache: fixture.path + "/C")
        for relative in [
            "Keep/keep.db", "Keep/a.bin", "Keep/sub/b.bin",
            "Lock/original.bin", "Lock/c.bin",
            "Deep/x/y/z.bin", "Deep/x/other.bin", "Deep/top.bin",
            "Photos/Old.photoslibrary/database/Photos.sqlite", "Photos/thumb.bin",
            "Plain/d.bin",
        ] {
            try fixture.file("home/Library/Caches/com.example." + relative, bytes: 20_000)
        }
    }

    func cache(_ relative: String) -> String { fixture.path + "/home/Library/Caches/com.example." + relative }

    var exclusions: [String] { [cache("Keep/keep.db")] }
    var locked: [String] { [cache("Lock/original.bin"), cache("Deep/x/y/z.bin")] }

    func scan() async -> RuleScanReport {
        await RuleScanner(pack: Self.pack, environment: environment, apps: NoApps(), exclusions: exclusions,
                          lockedOriginals: locked).scan()
    }
}

/// L2, the finding policy: a rule never finds a folder holding what the person keeps, or data an
/// app manages, so nothing preselects one, whichever list shows rule findings.
@Suite("Rule findings around what the person keeps")
struct HeldItemsScanTests {
    @Test("A rule finds the rest of a folder holding an excluded or locked item, never the folder")
    func splitsAroundKeptItems() async throws {
        let home = try HeldHome()
        defer { home.fixture.remove() }

        let report = await home.scan()
        let found = Set(report.findings.map(\.filePath))

        #expect(found == [
            home.cache("Keep/a.bin"), home.cache("Keep/sub"),
            home.cache("Lock/c.bin"),
            home.cache("Deep/top.bin"), home.cache("Deep/x/other.bin"),
            home.cache("Plain"),
        ])
        // Neither the kept items nor any folder around them, however deep.
        for path in [home.cache("Keep"), home.cache("Keep/keep.db"), home.cache("Lock"), home.cache("Lock/original.bin"),
                     home.cache("Deep"), home.cache("Deep/x"), home.cache("Deep/x/y"), home.cache("Deep/x/y/z.bin")] {
            #expect(!found.contains(path), "\(path)")
        }
        // What's found is preselected, as a rule that rebuilds says, and none of it holds anything kept.
        let policy = SafetyPolicy(homeDirectory: home.environment.home, exclusions: home.exclusions, lockedOriginals: home.locked)
        for finding in report.findings {
            #expect(finding.preselected)
            #expect(policy.keptItem(affecting: finding.filePath) == nil, "\(finding.filePath)")
        }
    }

    @Test("A folder holding a Photos library is never a rule's, so it's never preselected")
    func folderHoldingAppData() async throws {
        let home = try HeldHome()
        defer { home.fixture.remove() }

        let found = Set(await home.scan().findings.map(\.filePath))

        #expect(!found.contains(home.cache("Photos")))
        #expect(!found.contains { $0.hasPrefix(home.cache("Photos") + "/") })
        #expect(found.contains(home.cache("Plain")))
    }

    @Test("Without rules, the same folders are found whole")
    func withoutRules() async throws {
        let home = try HeldHome()
        defer { home.fixture.remove() }

        let report = await RuleScanner(pack: HeldHome.pack, environment: home.environment, apps: NoApps()).scan()

        #expect(Set(report.findings.map(\.filePath)) == [home.cache("Keep"), home.cache("Lock"), home.cache("Deep"), home.cache("Plain")])
    }

    @Test("Measuring a folder notes a library package inside it")
    func measuring() throws {
        let home = try HeldHome()
        defer { home.fixture.remove() }
        let names = ExtensionMatcher(["photoslibrary"])

        let holding = try #require(PathMeasurer.measure(home.cache("Photos"), noting: names))
        #expect(holding.heldMatch == home.cache("Photos/Old.photoslibrary"))
        #expect(PathMeasurer.measure(home.cache("Plain"), noting: names)?.heldMatch == nil)
        #expect(PathMeasurer.measure(home.cache("Photos"))?.heldMatch == nil)
    }
}
