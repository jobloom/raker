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

/// A folder of its own under the temporary directory.
private func makeFolder() throws -> String {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-areas-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return try FileStatus.resolvedPath(base.path)
}

@Suite("Sidebar areas")
@MainActor
struct SidebarAreaTests {
    @Test("Each section is declared once, by one area, with its screen")
    func sectionsDeclaredOnce() {
        let declared = Sidebar.areas.flatMap(\.screens).map(\.section)
        #expect(declared.count == Set(declared).count)
        #expect(declared == AppModel.Section.allCases)
        for section in AppModel.Section.allCases {
            #expect(section.screen.section == section)
        }
    }

    @Test("Screens keep their names, the Tray shows where items can be staged, and Largest Items has its own inspector")
    func screens() {
        #expect(AppModel.Section.allCases.map(\.title) == [
            "Overview", "Largest Items", "Downloads & Installers", "Large & Old", "Screenshots & Media", "Duplicates",
            "Caches & Temporary Files", "Trash", "Device Backups", "Applications", "Leftovers", "Startup Items", "System Data",
            "Snapshots", "Monitor", "What Grew", "Receipts",
        ])
        #expect(AppModel.Section.allCases.filter(\.screen.stagesItems)
            == [.largest, .downloads, .largeAndOld, .screenshots, .duplicates, .cleanup, .deviceBackups, .applications,
                .leftovers, .startupItems])
        #expect(AppModel.Section.allCases.filter { $0.screen.inspector != nil } == [.largest])
    }

    @Test("Each Tray source has the name its area gives it, and one area declares it")
    func traySources() {
        let declared = Sidebar.areas.flatMap(\.traySources.keys)
        #expect(declared.count == Set(declared).count)
        let sources: [TrayItem.Source] = [
            .cleanup, .downloads, .largeAndOld, .duplicates, .largest, .apps, .leftovers, .screenshots, .deviceBackups,
            .startupItems,
        ]
        #expect(sources.map(\.title) == [
            "Caches & Temporary Files", "Downloads", "Large & Old", "Duplicate", "Largest Items", "Applications", "Leftovers",
            "Screenshots", "Device Backups", "Startup Items",
        ])
        #expect([TrayItem.Source.screenshots, .deviceBackups, .startupItems].map(\.rawValue)
            == ["screenshots", "deviceBackups", "startupItems"])
        // Each kind of witness an area's lists record is one cleaning checks.
        #expect(Set(Sidebar.witnesses.map(\.kind)) == ["deviceBackup.witness", "launchItem.witness"])
        // A source no area declares, such as one a newer Raker staged from, shows its stored name.
        #expect(TrayItem.Source("trash").title == "trash")
    }

    @Test("Evidence an area adds reads as the area says, and a kind no area knows is left out")
    func evidenceLines() {
        let homebrew = SidebarArea(heading: "Apps", screens: [], evidenceLines: [
            "homebrew.cask": { values in values.first.map { ("Homebrew", "The \($0) cask lists it") } },
        ])
        let other = SidebarArea(heading: "Clean", screens: [], evidenceLines: [
            "homebrew.cask": { _ in ("Other", "Declared second") },
        ])
        let lines = Sidebar.lines(declaredBy: [homebrew, other])
        #expect(lines["homebrew.cask"]?(["slack"])?.value == "The slack cask lists it")
        #expect(Sidebar.evidenceLine(kind: "no.such.kind", values: ["x"]) == nil)
    }

    // Nothing is cleaned below: the areas are told what a cleanup removed, as `cleanTray` tells
    // them, and the files stay where they are.

    @Test("After a cleanup, Large & Old and Duplicates stop listing what it removed, and only that")
    func cleanedLeavesExploreLists() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        for (name, byte) in [("a.zip", UInt8(1)), ("b.zip", 2), ("clip.mov", 3), ("clip copy.mov", 3)] {
            try Data(repeating: byte, count: 200_000).write(to: URL(fileURLWithPath: folder + "/" + name))
        }
        let model = AppModel(database: try AppDatabase.inMemory())
        model.scope = .folder(URL(fileURLWithPath: folder))
        model.largeCriteria = .init(minimumSize: 1)
        model.startScan()
        try await waitUntil { model.phase == .finished }
        try await waitUntil { model.largePhase == .finished && model.largeFindings.count == 4 }
        model.findDuplicates()
        try await waitUntil { model.duplicatesPhase == .finished }
        #expect(model.duplicateSets.count == 1)

        let removed = [folder + "/a.zip", folder + "/clip copy.mov"]
        let cleaned = CleanedItems(ids: Set(removed.map { "large:" + $0 }), paths: Set(removed), sources: [.largeAndOld])
        for area in Sidebar.areas { area.cleaned(model, cleaned) }
        #expect(Set(model.largeFindings.map(\.path)) == [folder + "/b.zip", folder + "/clip.mov"])
        // A set with one copy left isn't a set of duplicates any more.
        #expect(model.duplicateSets.isEmpty)
        #expect(FileManager.default.fileExists(atPath: folder + "/a.zip"))
    }

    @Test("After a cleanup, Applications stops listing a removed app and stops showing it")
    func cleanedLeavesAppsLists() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        for (name, bundleID) in [("Zebrakeep", "com.example.raker-test.zebrakeep"), ("Zebragone", "com.example.raker-test.zebragone")] {
            let contents = folder + "/Applications/\(name).app/Contents"
            try FileManager.default.createDirectory(atPath: contents, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": bundleID], format: .xml, options: 0)
                .write(to: URL(fileURLWithPath: contents + "/Info.plist"))
        }
        let model = AppModel(database: try AppDatabase.inMemory())
        model.loadApps(using: AppInventory(folders: [folder + "/Applications"], systemFolders: [], search: nil,
                                           systemRoots: [folder + "/System"], volumesFolder: folder + "/Volumes"))
        try await waitUntil { model.appsPhase == .finished }
        let gone = try #require(model.installedApps.first { $0.name == "Zebragone" })
        model.selectedAppPath = gone.path
        try await waitUntil { model.appFilesPhase == .finished }

        let cleaned = CleanedItems(ids: ["apps:" + gone.path], paths: [gone.path], sources: [.apps])
        for area in Sidebar.areas { area.cleaned(model, cleaned) }
        #expect(model.installedApps.map(\.name) == ["Zebrakeep"])
        #expect(model.selectedAppPath == nil && model.appFiles.isEmpty)
    }
}
