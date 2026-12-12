import Foundation
import RakerModel
import RuleEngine
import SafetyPolicy
import Testing
@testable import AppCatalog

/// A Caskroom and a home folder in a temporary folder. The receipts are shaped like the ones
/// Homebrew writes (`.metadata/INSTALL_RECEIPT.json`), trimmed to what Raker reads.
private struct CaskFixture {
    let fixture: Fixture
    let environment: PathEnvironment

    var caskroom: String { fixture.path + "/Caskroom" }
    var applications: String { fixture.path + "/Applications" }
    var home: String { environment.home }

    init() throws {
        fixture = try Fixture()
        environment = PathEnvironment(home: fixture.path + "/home", userRoot: fixture.path, userDirectory: fixture.path + "/0",
                                      userTemporary: fixture.path + "/T", userCache: fixture.path + "/C")
        try receipt("visual-studio-code", version: "1.142.0", artifacts: [
            ["uninstall": [["launchctl": "com.microsoft.VSCode.ShipIt", "quit": "com.microsoft.VSCode"]]],
            ["app": ["Visual Studio Code.app"]],
            ["binary": ["\(applications)/Visual Studio Code.app/Contents/Resources/app/bin/code"]],
            ["zap": [["trash": [
                "~/.vscode",
                "~/Library/Application Support/Code",
                "~/Library/Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments/com.microsoft.vscode.sfl*",
                "~/Library/Caches/com.microsoft.VSCode",
                "~/Library/Caches/com.microsoft.VSCode.ShipIt",
                "~/Library/Preferences/com.microsoft.VSCode.plist",
                "~/Library/Saved Application State/com.microsoft.VSCode.savedState",
                // A cask can name anything: the safety policy still decides.
                "~/Library/Keychains/vscode.keychain-db",
                "~/Documents",
            ]]]],
        ])
        try receipt("docker-desktop", version: "4.96.0,243774", artifacts: [
            ["uninstall": [[
                "launchctl": ["com.docker.helper", "com.docker.vmnetd"],
                "quit": ["com.docker.docker", "com.electron.dockerdesktop"],
                "delete": [fixture.path + "/Library/PrivilegedHelperTools/com.docker.vmnetd"],
                "rmdir": "~/.docker/bin",
                "pkgutil": "com\\.docker\\..*",
            ]]],
            ["app": ["Docker.app"]],
            ["zap": [["trash": ["~/Library/Preferences/com.electron.dockerdesktop.plist", "~/Library/Containers/com.docker.docker"],
                      "rmdir": "~/.docker"]]],
        ])
        // Installed under another name, and a cask Raker can't read: an older Homebrew's, without a receipt.
        try receipt("renamed", version: "2.0", artifacts: [["app": ["Original.app", ["target": "Renamed.app"]]]])
        try FileManager.default.createDirectory(atPath: caskroom + "/ruby-only/.metadata/1.0/20200101/Casks", withIntermediateDirectories: true)
        try Data("cask \"ruby-only\" do end".utf8).write(to: URL(fileURLWithPath: caskroom + "/ruby-only/.metadata/1.0/20200101/Casks/ruby-only.rb"))

        for item in [
            "home/.vscode/extensions", "home/Library/Application Support/Code",
            "home/Library/Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments/com.microsoft.vscode.sfl4",
            "home/Library/Caches/com.microsoft.VSCode", "home/Library/Preferences/com.microsoft.VSCode.plist",
            "home/Library/Keychains/vscode.keychain-db", "home/Documents/report",
            "home/Library/Preferences/com.electron.dockerdesktop.plist", "home/Library/Containers/com.docker.docker",
            "home/Library/LaunchAgents/com.docker.helper.plist", "home/.docker/config", "Library/PrivilegedHelperTools/com.docker.vmnetd",
        ] {
            try fixture.item(item)
        }
        // `rmdir` folders go only while empty: this one is, ~/.docker isn't.
        try FileManager.default.createDirectory(atPath: home + "/.docker/bin", withIntermediateDirectories: true)
        try fixture.app("Applications/Visual Studio Code.app", bundleID: "com.microsoft.VSCode", name: "Code")
        try fixture.app("Applications/Docker.app", bundleID: "com.docker.docker", name: "Docker")
        try fixture.app("Applications/Notes.app", bundleID: "com.example.Notes", name: "Notes")
    }

    private func receipt(_ token: String, version: String, artifacts: [[String: Any]]) throws {
        let metadata = caskroom + "/" + token + "/.metadata"
        try FileManager.default.createDirectory(atPath: metadata, withIntermediateDirectories: true)
        let receipt: [String: Any] = ["homebrew_version": "7.0.10", "loaded_from_api": true, "installed_on_request": true,
                                      "source": ["tap": "homebrew/cask", "version": version], "uninstall_artifacts": artifacts]
        try JSONSerialization.data(withJSONObject: receipt).write(to: URL(fileURLWithPath: metadata + "/INSTALL_RECEIPT.json"))
        let config: [String: Any] = ["default": ["appdir": applications], "env": [:] as [String: Any], "explicit": [:] as [String: Any]]
        try JSONSerialization.data(withJSONObject: config).write(to: URL(fileURLWithPath: metadata + "/config.json"))
    }

    var casks: HomebrewCasks { HomebrewCasks.installed(caskrooms: [caskroom, fixture.path + "/no-such-caskroom"]) }

    func app(_ name: String) throws -> AppBundleInfo {
        try #require(AppInventory.info(at: applications + "/" + name + ".app"))
    }

    func path(_ relative: String) -> String { fixture.path + "/" + relative }
}

@Suite("Homebrew casks, read offline")
struct HomebrewCasksTests {
    @Test("Reads each installed cask's receipt: its apps, what it quits and unloads, and what it removes")
    func receipts() throws {
        let home = try CaskFixture()
        defer { home.fixture.remove() }

        let casks = home.casks.casks
        #expect(casks.map(\.token) == ["docker-desktop", "renamed", "visual-studio-code"])
        let code = try #require(casks.first { $0.token == "visual-studio-code" })
        #expect(code.version == "1.142.0")
        #expect(code.apps == [home.applications + "/Visual Studio Code.app"])
        #expect(code.appsToQuit == ["com.microsoft.VSCode"])
        #expect(code.launchdLabels == ["com.microsoft.VSCode.ShipIt"])
        #expect(code.zap.paths.first == "~/.vscode")
        #expect(code.uninstall.paths.isEmpty)
        let docker = try #require(casks.first { $0.token == "docker-desktop" })
        #expect(docker.appsToQuit == ["com.docker.docker", "com.electron.dockerdesktop"])
        #expect(docker.uninstall.emptyFolders == ["~/.docker/bin"])
        #expect(docker.zap.emptyFolders == ["~/.docker"])
        #expect(casks.first { $0.token == "renamed" }?.apps == [home.applications + "/Renamed.app"])
        // The receipts its uninstall forgets, as patterns.
        #expect(docker.uninstall.pkgutil == ["com\\.docker\\..*"])
        // Nothing at all without Homebrew.
        #expect(HomebrewCasks.installed(caskrooms: [home.path("nowhere")]).casks.isEmpty)
    }

    @Test("An app belongs to the cask that put it in place, or that quits it")
    func matching() throws {
        let home = try CaskFixture()
        defer { home.fixture.remove() }
        let casks = home.casks

        #expect(casks.cask(forAppAt: home.applications + "/Visual Studio Code.app", bundleID: "x")?.token == "visual-studio-code")
        #expect(casks.cask(forAppAt: home.applications + "/VISUAL STUDIO CODE.app", bundleID: "x")?.token == "visual-studio-code")
        // Moved somewhere else, it's still the cask's by its bundle ID.
        #expect(casks.cask(forAppAt: home.path("Downloads/Docker.app"), bundleID: "COM.DOCKER.DOCKER")?.token == "docker-desktop")
        #expect(casks.cask(forAppAt: home.applications + "/Notes.app", bundleID: "com.example.Notes") == nil)

        // The inventory says where such an app came from.
        let apps = AppInventory(folders: [home.applications], systemFolders: [], search: nil, systemRoots: [home.path("System")],
                                volumesFolder: home.path("Volumes"), casks: casks).apps()
        #expect(Dictionary(uniqueKeysWithValues: apps.map { ($0.name, $0.source) }) == ["Code": .homebrew, "Docker": .homebrew, "Notes": .direct])
    }

    @Test("What a cask names exactly is chosen for you; what it matches with a wildcard isn't; the policy still decides")
    func evidence() throws {
        let home = try CaskFixture()
        defer { home.fixture.remove() }
        let code = try home.app("Visual Studio Code")
        let finder = AssociatedFileFinder(environment: home.environment, otherApps: [code], casks: home.casks,
                                          systemFolders: home.fixture.systemFolders)

        let files = Dictionary(uniqueKeysWithValues: finder.files(for: code, identity: AppIdentity(bundleID: code.bundleID, names: code.names))
            .map { ($0.path, $0) })
        for exact in ["home/.vscode", "home/Library/Application Support/Code", "home/Library/Caches/com.microsoft.VSCode",
                      "home/Library/Preferences/com.microsoft.VSCode.plist"] {
            let file = try #require(files[home.path(exact)], "\(exact)")
            #expect(file.cask == "visual-studio-code")
            #expect(file.confidence == .high && file.isPreselected, "\(exact)")
        }
        #expect(files[home.path("home/.vscode")]?.reason == .homebrew(cask: "visual-studio-code"))
        #expect(files[home.path("home/Library/Preferences/com.microsoft.VSCode.plist")]?.kind == .preferences)
        // Found by its bundle ID too: it keeps that reason, and gets the cask's mark.
        #expect(files[home.path("home/Library/Caches/com.microsoft.VSCode")]?.reason == .bundleID)
        let wildcard = try #require(files.values.first { $0.path.hasSuffix("com.microsoft.vscode.sfl4") })
        #expect(wildcard.confidence == .medium && !wildcard.isPreselected)
        // Sign-ins and the Documents folder are never the app's, whatever the cask says.
        #expect(files[home.path("home/Library/Keychains/vscode.keychain-db")] == nil)
        #expect(files[home.path("home/Documents")] == nil)

        // The finding says so, and quits what the cask quits.
        let finding = try #require(files[home.path("home/.vscode")]?.finding(for: code, size: nil, alsoQuitting: ["com.microsoft.VSCode"]))
        #expect(finding.evidence.contains(.custom(kind: AppFile.homebrewEvidenceKind, values: ["visual-studio-code"])))
        #expect(finding.constraints.filter { if case .requiresQuit = $0 { true } else { false } } == [.requiresQuit(bundleID: "com.microsoft.VSCode")])
    }

    @Test("Empty folders, launch agents, sandboxes, and what's outside the home folder")
    func docker() throws {
        let home = try CaskFixture()
        defer { home.fixture.remove() }
        let docker = try home.app("Docker")
        let cask = try #require(home.casks.cask(forAppAt: docker.path, bundleID: docker.bundleID))
        let system = SystemComponentFolders(launchDaemons: home.path("Library/LaunchDaemons"), launchAgents: home.path("Library/LaunchAgents"),
                                            privilegedHelperTools: home.path("Library/PrivilegedHelperTools"))
        let finder = AssociatedFileFinder(environment: home.environment, otherApps: [docker], casks: home.casks, systemFolders: system)

        let files = Dictionary(uniqueKeysWithValues: finder.files(for: docker, identity: AppIdentity(bundleID: docker.bundleID, names: docker.names))
            .map { ($0.path, $0) })
        // `rmdir` folders only while empty.
        #expect(files[home.path("home/.docker/bin")]?.isPreselected == true)
        #expect(files[home.path("home/.docker")] == nil)
        // A launchd job it unloads that's the person's own agent.
        let agent = try #require(files[home.path("home/Library/LaunchAgents/com.docker.helper.plist")])
        #expect(agent.kind == .launchAgent && agent.cask == "docker-desktop")
        // Its sandbox is still the app's data: listed apart, never chosen.
        let container = try #require(files[home.path("home/Library/Containers/com.docker.docker")])
        #expect(container.managedBy != nil && !container.isPreselected)
        // The privileged helper its cask deletes is the app's, installed for every user: listed with
        // the cask's mark, never chosen; nothing else outside the home folder is listed.
        let helper = try #require(files[home.path("Library/PrivilegedHelperTools/com.docker.vmnetd")])
        #expect(helper.kind == .privilegedHelper && helper.isForAllUsers && helper.cask == "docker-desktop")
        #expect(helper.confidence == .high && !helper.isPreselected)
        #expect(!files.keys.contains { !$0.hasPrefix(home.home + "/") && $0 != docker.path && $0 != helper.path })
        #expect(cask.outsideHome(in: home.environment, launchdFolders: [home.path("Library/LaunchDaemons")])
            == [home.path("Library/PrivilegedHelperTools/com.docker.vmnetd")])
    }

    @Test("What the person keeps, and what another app's name says it's shared with, are never chosen")
    func keptAndShared() throws {
        let home = try CaskFixture()
        defer { home.fixture.remove() }
        let code = try home.app("Visual Studio Code")
        // Another installed app named after something the cask lists.
        var other = try home.app("Notes")
        other.bundleID = "com.microsoft.VSCode.ShipIt"
        try home.fixture.item("home/Library/Caches/com.microsoft.VSCode.ShipIt")
        let finder = AssociatedFileFinder(environment: home.environment, otherApps: [code, other],
                                          exclusions: [home.path("home/.vscode/extensions")], casks: home.casks,
                                          systemFolders: home.fixture.systemFolders)

        let files = Dictionary(uniqueKeysWithValues: finder.files(for: code, identity: AppIdentity(bundleID: code.bundleID, names: code.names))
            .map { ($0.path, $0) })
        let extensions = try #require(files[home.path("home/.vscode")])
        #expect(extensions.kept?.path == home.path("home/.vscode/extensions"))
        #expect(!extensions.isPreselected)
        let shipIt = try #require(files[home.path("home/Library/Caches/com.microsoft.VSCode.ShipIt")])
        #expect(shipIt.isShared && !shipIt.isPreselected)
        #expect(files[home.path("home/Library/Application Support/Code")]?.isPreselected == true)
    }
}
