import AppCatalog
import FileSystemKit
import Foundation
import Persistence
import RakerModel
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

/// Spotlight's answer, given in advance.
private struct FakeSearch: AppBundleSearch {
    let paths: [String]?

    func appBundlePaths() -> [String]? { paths }
}

/// A Mac in a folder: two apps that are part of macOS, one of them through a link in
/// Applications as Safari is, two apps in Applications, and one only Spotlight finds, in
/// Downloads. The names are unusual, so nothing of the person's own Library matches them.
private struct AppsFolder {
    let path: String

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-apps-model-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        path = try FileStatus.resolvedPath(base.path)
        try FileManager.default.createDirectory(atPath: path + "/Applications", withIntermediateDirectories: true)
        try app("System/Applications/Zebranote.app", bundleID: "com.example.raker-test.zebranote")
        try app("System/Cryptexes/App/System/Applications/Zebrabrowse.app", bundleID: "com.example.raker-test.zebrabrowse")
        try FileManager.default.createSymbolicLink(atPath: path + "/Applications/Zebrabrowse.app",
                                                   withDestinationPath: "../System/Cryptexes/App/System/Applications/Zebrabrowse.app")
        try app("Applications/Zebraedit.app", bundleID: "com.example.raker-test.zebraedit")
        try app("Applications/Tools/Zebraview.app", bundleID: "com.example.raker-test.zebraview")
        try app("home/Downloads/Zebrasetup.app", bundleID: "com.example.raker-test.zebrasetup")
    }

    private func app(_ relative: String, bundleID: String) throws {
        let contents = path + "/" + relative + "/Contents"
        try FileManager.default.createDirectory(atPath: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": bundleID], format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: contents + "/Info.plist"))
    }

    var inventory: AppInventory {
        AppInventory(folders: [path + "/Applications"], systemFolders: [path + "/System/Applications"],
                     search: FakeSearch(paths: [path + "/home/Downloads/Zebrasetup.app", path + "/Applications/Zebrabrowse.app"]),
                     systemRoots: [path + "/System"], volumesFolder: path + "/Volumes")
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: path)
    }
}

@Suite("Apps in the app model", .serialized)
@MainActor
struct AppsModelTests {
    @Test("The list shows exactly the apps that can be removed, until another filter is picked")
    func defaultListIsTheRemovableSet() async throws {
        let folder = try AppsFolder()
        defer { folder.remove() }
        let model = AppModel(database: try AppDatabase.inMemory())
        model.loadApps(using: folder.inventory)
        try await waitUntil { model.appsPhase == .finished }

        #expect(model.installedApps.count == 5)
        #expect(model.appFilter == .removable)
        let removable = model.installedApps.filter(\.isRemovable)
        #expect(model.visibleApps.count == removable.count)
        #expect(Set(model.visibleApps.map(\.path)) == Set(removable.map(\.path)))
        #expect(Set(model.visibleApps.map(\.name)) == ["Zebraedit", "Zebraview", "Zebrasetup"])
        #expect(!model.visibleApps.contains { $0.isPartOfMacOS })
        #expect(model.appsHeadline == "3 apps you can remove")
        #expect(model.appsDetail.hasPrefix("1 is outside the Applications folders. 2 more are part of macOS. Raker looked in "))
        #expect(model.appsDetail.hasSuffix("and asked Spotlight for apps anywhere else, such as in Downloads or on another drive."))

        model.appFilter = .partOfMacOS
        #expect(Set(model.visibleApps.map(\.name)) == ["Zebranote", "Zebrabrowse"])
        model.appFilter = .outsideApplications
        #expect(model.visibleApps.map(\.name) == ["Zebrasetup"])
        model.appSearch = "edit"
        #expect(model.visibleApps.isEmpty)
        model.appFilter = .removable
        #expect(model.visibleApps.map(\.name) == ["Zebraedit"])
    }

    @Test("Nothing of an app that's part of macOS goes in the Tray; a removable app's bundle does")
    func partOfMacOSNeverStaged() async throws {
        let folder = try AppsFolder()
        defer { folder.remove() }
        let model = AppModel(database: try AppDatabase.inMemory())
        model.loadApps(using: folder.inventory)
        try await waitUntil { model.appsPhase == .finished }

        let system = try #require(model.installedApps.first { $0.name == "Zebrabrowse" })
        #expect(system.isPartOfMacOS && !system.isRemovable)
        model.appFilter = .partOfMacOS
        model.selectedAppPath = system.path
        try await waitUntil { model.appFilesPhase == .finished }
        #expect(model.appFiles.contains { $0.kind == .application && $0.path == system.path })
        model.appsSelection = Set(model.appFiles.map { "apps:\($0.path)" })
        model.stageUninstall()
        model.stageReset()
        #expect(model.tray.items(from: .apps).isEmpty)

        // Picking a filter that hides the selected app lets go of it.
        model.appFilter = .removable
        #expect(model.selectedAppPath == nil)
        let editor = try #require(model.installedApps.first { $0.name == "Zebraedit" })
        model.selectedAppPath = editor.path
        try await waitUntil { model.appFilesPhase == .finished }
        model.stageUninstall()
        #expect(model.tray.items(from: .apps).map(\.finding.path) == [editor.path])
    }
}
