import Foundation
import RakerModel
import Testing
@testable import AppCatalog

/// Spotlight's answer, given in advance.
private struct FakeSearch: AppBundleSearch {
    let paths: [String]?

    func appBundlePaths() -> [String]? { paths }
}

/// A Mac in a folder: macOS's apps on a system volume, both Applications folders, a home
/// with Downloads, a Library and projects, and another volume.
private struct Mac {
    let fixture: Fixture

    init() throws {
        fixture = try Fixture()
        // Part of macOS.
        try fixture.app("System/Applications/Music.app", bundleID: "com.apple.Music")
        try fixture.app("System/Applications/Utilities/Terminal.app", bundleID: "com.apple.Terminal")
        try fixture.app("System/Library/CoreServices/Applications/Keychain Access.app", bundleID: "com.apple.keychainaccess")
        try fixture.app("System/Library/CoreServices/Dock.app", bundleID: "com.apple.dock")
        try fixture.app("System/Cryptexes/App/System/Applications/Safari.app", bundleID: "com.apple.Safari")
        try fixture.link("Applications/Safari.app", to: "../System/Cryptexes/App/System/Applications/Safari.app")
        // The Applications folders.
        try fixture.app("Applications/Example.app", bundleID: "com.example.App", name: "Example", version: "2.1",
                        executable: universalHeader)
        try fixture.link("Applications/Alias.app", to: fixture.path + "/Applications/Example.app")
        try fixture.app("Applications/Store.app", bundleID: "com.store.App", executable: armHeader, receipt: true)
        try fixture.app("Applications/Xcode.app", bundleID: "com.apple.dt.Xcode")
        try fixture.app("Applications/Vendor/Suite/Tool.app", bundleID: "com.vendor.Tool", executable: intelHeader)
        try fixture.app("Applications/Vendor/Suite/Tool.app/Contents/Helpers/Helper.app", bundleID: "com.vendor.Tool.Helper")
        try fixture.iPhoneApp("Applications/Game.app", bundleID: "com.example.game", name: "Game")
        try FileManager.default.createDirectory(atPath: fixture.path + "/Applications/Broken.app", withIntermediateDirectories: true)
        try fixture.app("home/Applications/Personal.app", bundleID: "com.example.Personal")
        // Elsewhere: only Spotlight knows these.
        try fixture.app("home/Downloads/Downloaded.app", bundleID: "com.example.Downloaded")
        try fixture.link("home/Desktop/Shortcut.app", to: fixture.path + "/Applications/Example.app")
        try fixture.app("home/Library/Application Support/Vendor/Updater.app", bundleID: "com.vendor.Updater")
        try fixture.app("home/Projects/App/build/Release/Built.app", bundleID: "com.example.Built")
        try fixture.app("home/Projects/Package/.build/debug/Swifty.app", bundleID: "com.example.Swifty")
        try fixture.app("home/.Trash/Old.app", bundleID: "com.example.Old")
        try fixture.app("home/.cache/tool/Hidden.app", bundleID: "com.example.Hidden")
        try FileManager.default.createDirectory(atPath: fixture.path + "/home/Downloads/NotAnApp.app", withIntermediateDirectories: true)
        try fixture.app("Volumes/External/Apps/Portable.app", bundleID: "com.example.Portable")
        try fixture.app("Volumes/External/Applications/Big.app", bundleID: "com.example.Big")
    }

    /// What Spotlight returns: apps the folders hold, under their own paths and others,
    /// apps only Spotlight knows, and bundles that aren't apps people use.
    var spotlight: [String] {
        [
            "Applications/Safari.app", "Applications/Example.app", "Applications/Game.app/Wrapper/Game.app",
            "Applications/Vendor/Suite/Tool.app/Contents/Helpers/Helper.app", "System/Applications/Music.app",
            "System/Library/CoreServices/Dock.app", "home/Downloads/Downloaded.app", "home/Desktop/Shortcut.app",
            "home/Library/Application Support/Vendor/Updater.app", "home/Projects/App/build/Release/Built.app",
            "home/Projects/Package/.build/debug/Swifty.app", "home/.Trash/Old.app", "home/.cache/tool/Hidden.app",
            "Volumes/External/Apps/Portable.app", "Volumes/External/Applications/Big.app",
            "home/Downloads/NotAnApp.app", "home/Downloads/Gone.app", "home/Downloads/Downloaded.app",
        ].map { fixture.path + "/" + $0 }
    }

    func inventory(spotlight answer: [String]?) -> AppInventory {
        AppInventory(folders: [fixture.path + "/Applications", fixture.path + "/home/Applications"],
                     systemFolders: [fixture.path + "/System/Applications",
                                     fixture.path + "/System/Library/CoreServices/Applications"],
                     search: FakeSearch(paths: answer), systemRoots: [fixture.path + "/System"],
                     volumesFolder: fixture.path + "/Volumes")
    }

    func remove() {
        fixture.remove()
    }
}

@Suite("AppInventory")
struct AppInventoryTests {
    @Test("Finds every app once: macOS's, the Applications folders' at any depth, and Spotlight's from elsewhere")
    func everyAppOnce() throws {
        let mac = try Mac()
        defer { mac.remove() }
        let report = mac.inventory(spotlight: mac.spotlight).find()
        let fixture = mac.fixture
        let byPath = Dictionary(uniqueKeysWithValues: report.apps.map { ($0.path, $0) })

        let partOfMacOS = [
            "System/Applications/Music.app", "System/Applications/Utilities/Terminal.app",
            "System/Library/CoreServices/Applications/Keychain Access.app",
            // Through the link in Applications, once.
            "System/Cryptexes/App/System/Applications/Safari.app",
        ].map(fixture.resolved)
        let removable = [
            "Applications/Example.app", "Applications/Store.app", "Applications/Xcode.app",
            "Applications/Vendor/Suite/Tool.app", "Applications/Game.app", "home/Applications/Personal.app",
            "home/Downloads/Downloaded.app", "Volumes/External/Apps/Portable.app", "Volumes/External/Applications/Big.app",
        ].map(fixture.resolved)
        #expect(Set(byPath.keys) == Set(partOfMacOS + removable))
        #expect(report.apps.count == partOfMacOS.count + removable.count)
        #expect(Set(report.apps.map(\.bundleID)).count == report.apps.count)
        #expect(report.apps.map(\.name) == report.apps.map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending })

        for path in partOfMacOS {
            let app = try #require(byPath[path])
            #expect(app.isPartOfMacOS && !app.isRemovable && app.source == .apple && app.location == .system, "\(path)")
        }
        for path in removable {
            let app = try #require(byPath[path])
            #expect(app.isRemovable && !app.isPartOfMacOS && app.source != .apple, "\(path)")
        }

        // An Apple app in Applications isn't part of macOS: Xcode can be removed.
        #expect(byPath[fixture.resolved("Applications/Xcode.app")]?.source == .direct)
        let game = try #require(byPath[fixture.resolved("Applications/Game.app")])
        #expect(game.platform == .iPhoneOrIPad)
        #expect(game.name == "Game" && game.bundleID == "com.example.game" && game.version == "3.0")
        #expect(game.source == .appStore && game.architecture == .appleSilicon && game.location == .applications)
        let downloaded = try #require(byPath[fixture.resolved("home/Downloads/Downloaded.app")])
        #expect(downloaded.location == .elsewhere && downloaded.isOutsideApplications && downloaded.volume == nil)
        let portable = try #require(byPath[fixture.resolved("Volumes/External/Apps/Portable.app")])
        #expect(portable.volume == "External" && portable.isOutsideApplications)
        let big = try #require(byPath[fixture.resolved("Volumes/External/Applications/Big.app")])
        #expect(big.volume == "External" && big.location == .applications && !big.isOutsideApplications)
        #expect(byPath[fixture.resolved("Applications/Vendor/Suite/Tool.app")]?.location == .applications)
        #expect(byPath[fixture.resolved("home/Applications/Personal.app")]?.location == .applications)

        #expect(report.systemFolders == [fixture.path + "/System/Applications", fixture.path + "/System/Library/CoreServices/Applications"])
        #expect(report.folders == [fixture.path + "/Applications", fixture.path + "/home/Applications"])
        guard case .answered(let results) = report.spotlight else {
            Issue.record("Spotlight's answer wasn't used")
            return
        }
        #expect(results.total == 18 && results.alreadyFound == 6 && results.added == 3)
        #expect(results.skipped == [.insideBundle: 1, .library: 2, .buildOutput: 2, .trash: 1, .hidden: 1, .unreadable: 2])
        #expect(results.skippedPaths[.library] == [
            "System/Library/CoreServices/Dock.app", "home/Library/Application Support/Vendor/Updater.app",
        ].map { fixture.path + "/" + $0 })
    }

    @Test("The list shows every removable app by default, and none that's part of macOS")
    func defaultListIsTheRemovableSet() throws {
        let mac = try Mac()
        defer { mac.remove() }
        let apps = mac.inventory(spotlight: mac.spotlight).apps()
        let fixture = mac.fixture

        let shown = apps.filter(AppFilter.default.includes)
        #expect(AppFilter.default == .removable)
        #expect(shown == apps.filter(\.isRemovable))
        #expect(Set(shown.map(\.path)) == Set([
            "Applications/Example.app", "Applications/Store.app", "Applications/Xcode.app",
            "Applications/Vendor/Suite/Tool.app", "Applications/Game.app", "home/Applications/Personal.app",
            "home/Downloads/Downloaded.app", "Volumes/External/Apps/Portable.app", "Volumes/External/Applications/Big.app",
        ].map(fixture.resolved)))
        #expect(!shown.contains { $0.isPartOfMacOS })

        let system = apps.filter(AppFilter.partOfMacOS.includes)
        #expect(Set(system.map(\.name)) == ["Music", "Terminal", "Keychain Access", "Safari"])
        #expect(Set(shown).isDisjoint(with: system) && shown.count + system.count == apps.count)
        #expect(apps.filter(AppFilter.outsideApplications.includes).map(\.name) == ["Downloaded", "Portable"])
    }

    @Test("Without Spotlight's answer, the folders still give their apps")
    func withoutSpotlight() throws {
        let mac = try Mac()
        defer { mac.remove() }
        let report = mac.inventory(spotlight: nil).find()
        #expect(report.spotlight == .noAnswer)
        #expect(Set(report.apps.map(\.name)) == [
            "Music", "Terminal", "Keychain Access", "Safari", "Example", "Store", "Xcode", "Tool", "Game", "Personal",
        ])
        let unasked = AppInventory(folders: [mac.fixture.path + "/Applications"], systemFolders: [], search: nil,
                                   systemRoots: [mac.fixture.path + "/System"]).find()
        #expect(unasked.spotlight == .notAsked)
        #expect(unasked.apps.count == 6)
    }

    @Test("Looks five folders deep and no deeper, and never inside a bundle")
    func depth() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.app("Applications/1/2/3/4/5/Five.app", bundleID: "com.example.Five")
        try fixture.app("Applications/1/2/3/4/5/6/Six.app", bundleID: "com.example.Six")
        try fixture.app("Applications/Kit.framework/Versions/A/Inside.app", bundleID: "com.example.Inside")
        let folders = [fixture.path + "/Applications"]

        let byFolders = AppInventory(folders: folders, systemFolders: [], search: nil).apps()
        #expect(byFolders.map(\.name) == ["Five"])
        // Spotlight finds the deeper one, still in Applications; the one in a framework stays out.
        let six = fixture.path + "/Applications/1/2/3/4/5/6/Six.app"
        let report = AppInventory(folders: folders, systemFolders: [],
                                  search: FakeSearch(paths: [six, fixture.path + "/Applications/Kit.framework/Versions/A/Inside.app"]))
            .find()
        #expect(report.apps.map(\.name) == ["Five", "Six"])
        #expect(report.apps.last?.location == .applications)
        #expect(report.spotlight == .answered(.init(total: 2, alreadyFound: 0, added: 1,
                                                    skippedPaths: [.insideBundle: [fixture.path + "/Applications/Kit.framework/Versions/A/Inside.app"]])))
    }

    @Test("Reads where an app came from and what it runs on")
    func details() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.app("Applications/Example.app", bundleID: "com.example.App", name: "Example", version: "2.1",
                        executable: universalHeader)
        try fixture.app("Applications/Store.app", bundleID: "com.store.App", executable: armHeader, receipt: true)
        try fixture.app("Applications/Vendor/Tool.app", bundleID: "com.vendor.Tool", executable: intelHeader)

        let apps = AppInventory(folders: [fixture.path + "/Applications"], systemFolders: [], search: nil).apps()

        #expect(apps.map(\.name) == ["Example", "Store", "Tool"])
        let byID = Dictionary(uniqueKeysWithValues: apps.map { ($0.bundleID, $0) })
        #expect(byID["com.example.App"]?.version == "2.1")
        #expect(byID["com.example.App"]?.architecture == .universal)
        #expect(byID["com.example.App"]?.source == .direct)
        #expect(byID["com.example.App"]?.platform == .mac)
        #expect(byID["com.store.App"]?.source == .appStore)
        #expect(byID["com.store.App"]?.architecture == .appleSilicon)
        #expect(byID["com.vendor.Tool"]?.architecture == .intel)
    }

    @Test("An app on the system volume is part of macOS wherever it's read from")
    func systemVolume() throws {
        #expect(AppInventory.info(at: "/System/Applications/Calculator.app")?.isRemovable == false)
        #expect(AppInventory.info(at: "/System/Applications/Calculator.app")?.source == .apple)
    }

    @Test("Tells which Spotlight results aren't apps people use")
    func reasonsToSkip() {
        #expect(AppInventory.reasonToSkip("/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app") == .insideBundle)
        #expect(AppInventory.reasonToSkip("/Library/Application Support/Script Editor/Templates/Applet.app") == .library)
        #expect(AppInventory.reasonToSkip("/System/Library/CoreServices/Finder.app") == .library)
        #expect(AppInventory.reasonToSkip("/Users/me/Library/Developer/Xcode/DerivedData/App/Build/Products/Debug/App.app") == .library)
        #expect(AppInventory.reasonToSkip("/Users/me/src/app/node_modules/electron/dist/Electron.app") == .buildOutput)
        #expect(AppInventory.reasonToSkip("/Users/me/src/raker/build/Raker.app") == .buildOutput)
        #expect(AppInventory.reasonToSkip("/Volumes/Backup/Backups.backupdb/Mac/Latest/Applications/Old.app") == .backup)
        #expect(AppInventory.reasonToSkip("/Users/me/.Trash/Old.app") == .trash)
        #expect(AppInventory.reasonToSkip("/Users/me/.local/share/Tool.app") == .hidden)
        #expect(AppInventory.reasonToSkip("/opt/homebrew/Cellar/qt/6.8.0/libexec/Designer.app") == .managed)
        #expect(AppInventory.reasonToSkip("/Users/me/Downloads/Installer/App.app") == nil)
        #expect(AppInventory.reasonToSkip("/Volumes/Work/Tools/App.app") == nil)
    }

    @Test("Reads processor types from Mach-O headers")
    func machO() {
        #expect(MachO.cpuTypes(in: Data(universalHeader)) == [0x0100_0007, 0x0100_000C])
        #expect(MachO.cpuTypes(in: Data(armHeader)) == [0x0100_000C])
        #expect(MachO.cpuTypes(in: Data("#!/bin/sh\n".utf8)).isEmpty)
    }
}
