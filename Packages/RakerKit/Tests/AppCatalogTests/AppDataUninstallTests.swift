import Foundation
import RakerModel
import RuleEngine
import SafetyPolicy
import Testing
@testable import AppCatalog

private struct NoApps: AppDirectory {
    func installedApp(bundleID: String) -> InstalledApp? { nil }
    func isRunning(bundleID: String) -> Bool { false }
}

/// Trice with its library in its sandbox, and Gosmos with its learning progress, in a fake home.
private struct AppDataFixture {
    let fixture: Fixture
    let environment: PathEnvironment
    let managed: [ManagedLocation]

    init() throws {
        fixture = try Fixture()
        environment = PathEnvironment(home: fixture.path + "/home", userRoot: fixture.path, userDirectory: fixture.path + "/0",
                                      userTemporary: fixture.path + "/T", userCache: fixture.path + "/C")
        managed = try RulePackLoader.baseline().managedData(in: environment)
        for item in [
            "home/Library/Containers/com.jobloom.trice/Data/Library/Application Support/Trice/Media",
            "home/Library/Containers/com.jobloom.trice/Data/Library/Caches",
            "home/Library/Caches/com.jobloom.trice",
            "home/Library/Preferences/com.jobloom.trice.plist",
        ] {
            try fixture.item(item)
        }
        let gosmos = fixture.path + "/home/Library/Application Support/Gosmos"
        try FileManager.default.createDirectory(atPath: gosmos, withIntermediateDirectories: true)
        try Data(repeating: 3, count: 4_096).write(to: URL(fileURLWithPath: gosmos + "/learner.sqlite"))
    }

    func path(_ relative: String) -> String { fixture.path + "/" + relative }
}

@Suite("Data apps manage, when uninstalling")
struct AppDataUninstallTests {
    @Test("Uninstalling lists the app's library apart and never chooses it")
    func uninstall() throws {
        let home = try AppDataFixture()
        defer { home.fixture.remove() }
        try home.fixture.app("Applications/Trice.app", bundleID: "com.jobloom.trice", name: "Trice")
        try home.fixture.app("Applications/Gosmos.app", bundleID: "app.gosmos.Gosmos", name: "Gosmos")
        let trice = try #require(AppInventory.info(at: home.path("Applications/Trice.app")))
        let gosmos = try #require(AppInventory.info(at: home.path("Applications/Gosmos.app")))
        let finder = AssociatedFileFinder(environment: home.environment, otherApps: [trice, gosmos], managedData: home.managed,
                                          systemFolders: home.fixture.systemFolders)

        let files = finder.files(for: trice, identity: AppIdentity(bundleID: trice.bundleID, names: trice.names))
        let byPath = Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0) })
        let container = try #require(byPath[home.path("home/Library/Containers/com.jobloom.trice")])
        #expect(container.confidence == .high)
        #expect(container.managedBy?.id == "trice.library")
        #expect(container.managedBy?.title == "Trice's library")
        #expect(!container.isPreselected)
        // What uninstalling chooses: the app and its caches and settings, never its library.
        #expect(Set(files.filter(\.isPreselected).map(\.path)) == [
            trice.path, home.path("home/Library/Caches/com.jobloom.trice"), home.path("home/Library/Preferences/com.jobloom.trice.plist"),
        ])
        // Checking it anyway makes a finding that says so, so staging it asks first.
        let finding = try #require(container.finding(for: trice, size: nil))
        #expect(finding.managingApp?.name == "Trice")
        #expect(finding.constraints.contains(.managedByApp(name: "Trice", bundleIDs: ["com.jobloom.trice"])))
        #expect(finding.constraints.contains(.requiresQuit(bundleID: "com.jobloom.trice")))
        #expect(finding.explanation.hasPrefix("Trice's library."))

        let gosmosFiles = finder.files(for: gosmos, identity: AppIdentity(bundleID: gosmos.bundleID, names: gosmos.names))
        let progress = try #require(gosmosFiles.first { $0.path == home.path("home/Library/Application Support/Gosmos") })
        #expect(progress.managedBy?.id == "gosmos.progress")
        #expect(!progress.isPreselected)
    }

    @Test("A removed app's library is listed as its data, never chosen, and staging it asks first")
    func leftovers() throws {
        let home = try AppDataFixture()
        defer { home.fixture.remove() }
        let leftovers = LeftoverFinder(environment: home.environment, apps: NoApps(), installed: [], managedData: home.managed)
            .leftovers()

        let trice = try #require(leftovers.first { $0.bundleID == "com.jobloom.trice" })
        let library = home.path("home/Library/")
        #expect(Set(trice.files.map { $0.path.replacingOccurrences(of: library, with: "") }) == [
            "Caches/com.jobloom.trice", "Preferences/com.jobloom.trice.plist", "Containers/com.jobloom.trice",
        ])
        // The sandbox holds Trice's library: named after it, with the sentence, and never chosen.
        let sandbox = try #require(trice.files.first { $0.kind == .container })
        #expect(sandbox.managedBy?.id == "trice.library")
        #expect(sandbox.removedAppData?.title == "Trice's data (app removed)")
        #expect(sandbox.removedAppData?.note == "Your library and settings for Trice. Keep them if you might install it again.")
        #expect(!sandbox.isPreselected)
        let finding = try #require(sandbox.finding(leftBy: trice.bundleID, size: nil))
        #expect(finding.constraints.contains(.managedByApp(name: "Trice", bundleIDs: ["com.jobloom.trice"])))
        #expect(finding.explanation == "Trice's data (app removed). Your library and settings for Trice. Keep them if you might install it again.")
        // What it didn't manage is still chosen for you.
        #expect(trice.files.filter { $0.managedBy == nil }.allSatisfy { $0.isPreselected })

        // Gosmos isn't installed either: the pack's entry finds its progress, listed the same way.
        let gosmos = try #require(leftovers.first { $0.bundleID == "app.gosmos.Gosmos" })
        #expect(gosmos.files.map(\.path) == [home.path("home/Library/Application Support/Gosmos/learner.sqlite")])
        #expect(gosmos.files.allSatisfy { !$0.isPreselected && $0.managedBy?.id == "gosmos.progress" })
        #expect(gosmos.files.first?.removedAppData?.title == "Gosmos's data (app removed)")
    }

    @Test("An installed app's library is never a leftover")
    func installedLibrary() throws {
        let home = try AppDataFixture()
        defer { home.fixture.remove() }
        let installed = [AppIdentity(bundleID: "com.jobloom.trice", names: ["Trice"]),
                         AppIdentity(bundleID: "app.gosmos.Gosmos", names: ["Gosmos"])]
        let leftovers = LeftoverFinder(environment: home.environment, apps: NoApps(), installed: installed, managedData: home.managed)
            .leftovers()
        #expect(leftovers.isEmpty)
    }
}
