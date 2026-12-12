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

/// An app whose support folder holds a file the person excluded, whose caches hold a locked
/// original deep inside, and whose saved state holds a Photos library, in a fake home.
private struct HeldFixture {
    let fixture: Fixture
    let environment: PathEnvironment
    let managed: [ManagedLocation]

    init() throws {
        fixture = try Fixture()
        environment = PathEnvironment(home: fixture.path + "/home", userRoot: fixture.path, userDirectory: fixture.path + "/0",
                                      userTemporary: fixture.path + "/T", userCache: fixture.path + "/C")
        managed = try RulePackLoader.baseline().managedData(in: environment)
        for item in [
            "home/Library/Application Support/com.example.Notes/keep",
            "home/Library/Caches/com.example.Notes/a/b/original",
            "home/Library/Logs/com.example.Notes",
            "home/Library/Saved Application State/com.example.Notes.savedState/Old.photoslibrary",
            "home/Library/Containers/com.example.Notes",
        ] {
            try fixture.item(item)
        }
    }

    func path(_ relative: String) -> String { fixture.path + "/" + relative }

    var excluded: String { path("home/Library/Application Support/com.example.Notes/keep/data") }
    var locked: String { path("home/Library/Caches/com.example.Notes/a/b/original/data") }
}

/// L2 for the uninstaller and Leftovers: a file the person keeps, a folder holding one, and a
/// folder holding app data are listed but never chosen, so uninstalling, resetting and removing
/// leftovers never stage them.
@Suite("App files that hold what the person keeps")
struct HeldItemsAppFilesTests {
    @Test("Uninstalling never chooses a folder holding an excluded or locked item, or a Photos library")
    func uninstall() throws {
        let home = try HeldFixture()
        defer { home.fixture.remove() }
        try home.fixture.app("Applications/Notes.app", bundleID: "com.example.Notes", name: "Notes")
        let app = try #require(AppInventory.info(at: home.path("Applications/Notes.app")))
        let finder = AssociatedFileFinder(environment: home.environment, otherApps: [app], managedData: home.managed,
                                          exclusions: [home.excluded], lockedOriginals: [home.locked],
                                          systemFolders: home.fixture.systemFolders)

        let files = Dictionary(uniqueKeysWithValues: finder.files(for: app, identity: AppIdentity(bundleID: app.bundleID, names: app.names))
            .map { ($0.path, $0) })
        let support = try #require(files[home.path("home/Library/Application Support/com.example.Notes")])
        #expect(support.kept == SafetyPolicy.KeptItem(path: home.excluded, isLockedOriginal: false))
        #expect(!support.isKeptItself)
        #expect(!support.isPreselected)
        // Nested: the original is three folders down.
        let caches = try #require(files[home.path("home/Library/Caches/com.example.Notes")])
        #expect(caches.kept == SafetyPolicy.KeptItem(path: home.locked, isLockedOriginal: true))
        #expect(!caches.isPreselected)
        // Saved windows that hold a Photos library are Photos' data: listed apart, never chosen.
        let state = try #require(files[home.path("home/Library/Saved Application State/com.example.Notes.savedState")])
        #expect(state.managedBy?.id == "photos.library")
        #expect(!state.isPreselected)
        // What holds nothing kept is chosen as before; the app's own sandbox never is.
        #expect(files[home.path("home/Library/Logs/com.example.Notes")]?.isPreselected == true)
        #expect(files[app.path]?.isPreselected == true)
        #expect(files[home.path("home/Library/Containers/com.example.Notes")]?.isPreselected == false)
        // So neither a reset nor an uninstall stages them.
        let chosen = Set(files.values.filter(\.isPreselected).map(\.path))
        #expect(chosen == [app.path, home.path("home/Library/Logs/com.example.Notes")])
    }

    @Test("The app itself is kept when the person excluded it")
    func excludedApp() throws {
        let home = try HeldFixture()
        defer { home.fixture.remove() }
        try home.fixture.app("Applications/Notes.app", bundleID: "com.example.Notes", name: "Notes")
        let app = try #require(AppInventory.info(at: home.path("Applications/Notes.app")))
        let finder = AssociatedFileFinder(environment: home.environment, otherApps: [app], managedData: home.managed,
                                          exclusions: [app.path], systemFolders: home.fixture.systemFolders)

        let bundle = try #require(finder.files(for: app, identity: AppIdentity(bundleID: app.bundleID, names: app.names)).first)
        #expect(bundle.path == app.path)
        #expect(bundle.kept?.path == app.path)
        #expect(bundle.isKeptItself)
        #expect(!bundle.isPreselected)
    }

    @Test("Leftovers never choose a folder holding an excluded or locked item, or a Photos library")
    func leftovers() throws {
        let home = try HeldFixture()
        defer { home.fixture.remove() }

        let found = LeftoverFinder(environment: home.environment, apps: NoApps(), installed: [], managedData: home.managed,
                                   exclusions: [home.excluded], lockedOriginals: [home.locked]).leftovers()

        let notes = try #require(found.first { $0.bundleID == "com.example.Notes" })
        let files = Dictionary(uniqueKeysWithValues: notes.files.map { ($0.path, $0) })
        #expect(files[home.path("home/Library/Application Support/com.example.Notes")]?.kept?.path == home.excluded)
        #expect(files[home.path("home/Library/Caches/com.example.Notes")]?.kept?.isLockedOriginal == true)
        #expect(files[home.path("home/Library/Saved Application State/com.example.Notes.savedState")]?.managedBy?.id == "photos.library")
        #expect(Set(notes.files.filter(\.isPreselected).map(\.path)) == [home.path("home/Library/Logs/com.example.Notes")])
    }
}
