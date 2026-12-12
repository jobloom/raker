import Darwin
import FileSystemKit
import Foundation
import RakerModel
import RuleEngine
import Synchronization
import Testing
@testable import AppCatalog

/// Answers pkgutil from canned output, by its exact arguments, and keeps every command it's given.
/// It never runs anything; anything it wasn't told about fails, as pkgutil does for an unknown package.
final class FakePkgutil: ProcessRunning, Sendable {
    private let state: Mutex<(answers: [[String]: String], commands: [[String]])>

    init(_ answers: [[String]: String] = [:]) {
        state = Mutex((answers, []))
    }

    var commands: [[String]] { state.withLock { $0.commands } }

    func run(_ command: ProcessRunner.Command) throws(ProcessRunner.Failure) -> ProcessRunner.Output {
        let answer: String? = state.withLock { state in
            state.commands.append([command.executable] + command.arguments)
            return command.executable == "/usr/sbin/pkgutil" ? state.answers[command.arguments] : nil
        }
        guard let answer else {
            return ProcessRunner.Output(termination: .exited(1), standardError: Data("No receipt found.".utf8))
        }
        return ProcessRunner.Output(termination: .exited(0), standardOutput: Data(answer.utf8))
    }
}

/// An app with a privileged helper, and folders standing in for /Library/LaunchDaemons,
/// /Library/LaunchAgents and /Library/PrivilegedHelperTools.
private struct HelperMac {
    let fixture: Fixture
    var root: String { fixture.path }
    var app: String { root + "/Applications/Example.app" }
    var system: SystemComponentFolders {
        SystemComponentFolders(launchDaemons: root + "/Library/LaunchDaemons", launchAgents: root + "/Library/LaunchAgents",
                               privilegedHelperTools: root + "/Library/PrivilegedHelperTools")
    }
    var environment: PathEnvironment {
        PathEnvironment(home: root + "/home", userRoot: root, userDirectory: root + "/0", userTemporary: root + "/T", userCache: root + "/C")
    }

    init() throws {
        fixture = try Fixture()
        for folder in ["Library/LaunchDaemons", "Library/LaunchAgents", "Library/PrivilegedHelperTools", "home/Library"] {
            try FileManager.default.createDirectory(atPath: root + "/" + folder, withIntermediateDirectories: true)
        }
        try fixture.app("Applications/Example.app", bundleID: "com.example.App", name: "Example")
        // The helper the app declares for every user, as SMJobBless apps do.
        let info: [String: Any] = ["CFBundleIdentifier": "com.example.App", "CFBundleName": "Example", "CFBundleExecutable": "main",
                                   "SMPrivilegedExecutables": ["com.example.App.helper": "anchor apple generic"]]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: app + "/Contents/Info.plist"))
    }

    var bundle: AppBundleInfo {
        get throws { try #require(AppInventory.info(at: app)) }
    }

    @discardableResult
    func plist(_ relative: String, _ job: [String: Any]) throws -> String {
        let path = root + "/" + relative
        try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0).write(to: URL(fileURLWithPath: path))
        return path
    }

    @discardableResult
    func tool(_ relative: String) throws -> String {
        let path = root + "/" + relative
        try Data([0xCF, 0xFA, 0xED, 0xFE]).write(to: URL(fileURLWithPath: path))
        return path
    }

    func remove() { fixture.remove() }
}

@Suite("What an app installs for every user, and its package receipts")
struct ForAllUsersTests {
    @Test("Its daemons, agents for every user and privileged helpers are listed when they're certainly its own, never chosen")
    func listed() throws {
        let mac = try HelperMac()
        defer { mac.remove() }
        let tools = mac.system.privilegedHelperTools
        let daemon = try mac.plist("Library/LaunchDaemons/com.example.App.helper.plist",
                                   ["Label": "com.example.App.helper", "Program": tools + "/com.example.App.helper"])
        let helper = try mac.tool("Library/PrivilegedHelperTools/com.example.App.helper")
        let declared = try mac.plist("Library/LaunchAgents/com.vendor.agent.plist",
                                     ["Label": "com.vendor.agent", "AssociatedBundleIdentifiers": ["com.example.App"]])
        let runsApp = try mac.plist("Library/LaunchDaemons/com.vendor.runner.plist",
                                    ["Label": "com.vendor.runner", "ProgramArguments": [mac.app + "/Contents/MacOS/runner", "--daemon"]])
        let service = try mac.plist("Library/LaunchDaemons/com.vendor.service.plist",
                                    ["Label": "com.vendor.service", "AssociatedBundleIdentifiers": "com.example.App",
                                     "Program": tools + "/com.vendor.service"])
        let serviceTool = try mac.tool("Library/PrivilegedHelperTools/com.vendor.service")
        let named = try mac.plist("Library/LaunchDaemons/com.example.App.updater.plist", ["Label": "com.other.updater"])
        // Not the app's: another vendor's tool, Apple's daemon even when it names the app, and a link.
        let other = try mac.plist("Library/LaunchDaemons/com.vendor.tool.plist", ["Label": "com.vendor.tool", "Program": tools + "/com.vendor.tool"])
        let otherTool = try mac.tool("Library/PrivilegedHelperTools/com.vendor.tool")
        let apple = try mac.plist("Library/LaunchDaemons/com.apple.example.plist",
                                  ["Label": "com.apple.example", "AssociatedBundleIdentifiers": ["com.example.App"]])
        try FileManager.default.createSymbolicLink(atPath: tools + "/com.example.App", withDestinationPath: "/usr/bin/true")

        let app = try mac.bundle
        let identity = AppIdentity.of(app)
        #expect(identity.privilegedExecutables == ["com.example.App.helper"])
        let files = AssociatedFileFinder(environment: mac.environment, otherApps: [app], systemFolders: mac.system)
            .files(for: app, identity: identity)
        let byPath = Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0) })

        let expected: [(String, AppFile.Kind, AppFile.Confidence)] = [
            (daemon, .launchDaemon, .high), (helper, .privilegedHelper, .high), (declared, .launchAgent, .high),
            (runsApp, .launchDaemon, .high), (service, .launchDaemon, .high), (serviceTool, .privilegedHelper, .high),
            (named, .launchDaemon, .medium),
        ]
        for (path, kind, confidence) in expected {
            let file = try #require(byPath[path], "\(path)")
            #expect(file.kind == kind && file.confidence == confidence, "\(path)")
            #expect(file.isForAllUsers && !file.isPreselected, "\(path)")
        }
        #expect(byPath[daemon]?.reason == .helperID("com.example.App.helper"))
        #expect(byPath[declared]?.reason == .launchdJob && byPath[serviceTool]?.reason == .launchdJob)
        #expect(byPath[named]?.reason == .bundleIDPrefix)
        for path in [other, otherTool, apple, tools + "/com.example.App"] {
            #expect(byPath[path] == nil, "\(path)")
        }
        // Uninstalling chooses the app and its own files, nothing installed for every user.
        #expect(!files.filter(\.isPreselected).contains { $0.isForAllUsers })

        // A property list's finding carries what it names, which cleaning checks again right before it goes.
        let finding = try #require(byPath[daemon]?.finding(for: app, size: nil))
        #expect(finding.witnessValues(LaunchItem.witnessEvidence) == ["com.example.App.helper", tools + "/com.example.App.helper"])
        #expect(LaunchItem.witness.check(finding) == .holds)
        #expect(try #require(byPath[helper]?.finding(for: app, size: nil)).witnessKinds.isEmpty)
    }

    @Test("A part another installed app also declares, names or runs from is shown as shared; a helper is only as sure as its job")
    func shared() throws {
        let mac = try HelperMac()
        defer { mac.remove() }
        let tools = mac.system.privilegedHelperTools
        // A suite: another app declares the same privileged helper, and a job names both apps.
        try mac.fixture.app("Applications/Sibling.app", bundleID: "com.example.Sibling", name: "Sibling")
        let siblingInfo: [String: Any] = ["CFBundleIdentifier": "com.example.Sibling", "CFBundleName": "Sibling",
                                          "SMPrivilegedExecutables": ["com.example.App.helper": "anchor apple generic"]]
        try PropertyListSerialization.data(fromPropertyList: siblingInfo, format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: mac.root + "/Applications/Sibling.app/Contents/Info.plist"))
        let daemon = try mac.plist("Library/LaunchDaemons/com.example.App.helper.plist",
                                   ["Label": "com.example.App.helper", "Program": tools + "/com.example.App.helper"])
        let helper = try mac.tool("Library/PrivilegedHelperTools/com.example.App.helper")
        let both = try mac.plist("Library/LaunchAgents/com.example.licensing.plist",
                                 ["Label": "com.example.licensing", "AssociatedBundleIdentifiers": ["com.example.App", "com.example.Sibling"]])
        let fromSibling = try mac.plist("Library/LaunchDaemons/com.example.runner.plist",
                                        ["Label": "com.example.runner", "AssociatedBundleIdentifiers": ["com.example.App"],
                                         "Program": mac.root + "/Applications/Sibling.app/Contents/MacOS/runner"])
        // Found only by its name's prefix: the helper its job runs is no surer than the job.
        let likely = try mac.plist("Library/LaunchDaemons/com.example.App.extra.plist",
                                   ["Label": "com.vendor.extra", "Program": tools + "/com.vendor.extra"])
        let likelyTool = try mac.tool("Library/PrivilegedHelperTools/com.vendor.extra")
        let own = try mac.plist("Library/LaunchAgents/com.example.App.plist", ["Label": "com.example.App"])

        let app = try mac.bundle
        let sibling = try #require(AppInventory.info(at: mac.root + "/Applications/Sibling.app"))
        let files = AssociatedFileFinder(environment: mac.environment, otherApps: [app, sibling], systemFolders: mac.system)
            .files(for: app, identity: AppIdentity.of(app))
        let byPath = Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0) })
        for path in [daemon, helper, both, fromSibling] {
            #expect(byPath[path]?.isShared == true, "\(path)")
        }
        #expect(byPath[own]?.isShared == false && byPath[own]?.confidence == .high)
        #expect(byPath[likely]?.confidence == .medium && byPath[likelyTool]?.confidence == .medium)
        #expect(files.filter(\.isForAllUsers).allSatisfy { !$0.isPreselected })
    }

    @Test("However a part for every user is found first, such as by a rule, it's never chosen; one that can't be read can't be staged")
    func foundFirstElsewhere() throws {
        let mac = try HelperMac()
        defer { mac.remove() }
        let daemon = try mac.plist("Library/LaunchDaemons/com.example.App.plist", ["Label": "com.example.App"])
        let unreadable = try mac.plist("Library/LaunchAgents/com.example.App.plist", ["Label": "com.example.App"])
        chmod(unreadable, 0)
        defer { chmod(unreadable, 0o644) }
        let app = try mac.bundle
        let rule = Rule(id: "example.daemon", title: "t", explanation: "e", ifRemoved: "i", category: "support",
                        safety: .regenerable, targets: [RuleTarget(path: daemon, scope: .item)], appBundleIDs: ["com.example.App"])
        let files = AssociatedFileFinder(environment: mac.environment, otherApps: [app], rules: [rule], systemFolders: mac.system)
            .files(for: app, identity: AppIdentity.of(app))
        let byPath = Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0) })
        let found = try #require(byPath[daemon])
        #expect(found.isForAllUsers && !found.isPreselected && found.kind == .launchDaemon)
        #expect(try #require(found.finding(for: app, size: nil)).witnessKinds == [LaunchItem.witnessEvidence])
        // What it names can't be checked again, so it can't go in the Tray.
        let locked = try #require(byPath[unreadable])
        #expect(locked.finding(for: app, size: nil) == nil)
    }

    @Test("What the app's Homebrew cask deletes or unloads there is the app's, with the cask's mark, still never chosen")
    func fromCask() throws {
        let mac = try HelperMac()
        defer { mac.remove() }
        let daemon = try mac.plist("Library/LaunchDaemons/com.cask.daemon.plist", ["Label": "com.cask.daemon"])
        let agent = try mac.plist("Library/LaunchAgents/agent.plist", ["Label": "com.cask.agent"])
        let wildcard = try mac.tool("Library/PrivilegedHelperTools/com.cask.tool-2")
        let app = try mac.bundle
        let cask = HomebrewCask(token: "example", apps: [mac.app], uninstall: HomebrewCask.Stanza(
            paths: [daemon, mac.system.privilegedHelperTools + "/com.cask.tool-*"], launchctl: ["com.cask.agent"]))
        let files = AssociatedFileFinder(environment: mac.environment, otherApps: [app], casks: HomebrewCasks(casks: [cask]),
                                         systemFolders: mac.system).files(for: app, identity: AppIdentity.of(app))
        let byPath = Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0) })
        #expect(byPath[daemon]?.cask == "example" && byPath[daemon]?.confidence == .high)
        #expect(byPath[agent]?.reason == .homebrew(cask: "example") && byPath[agent]?.kind == .launchAgent)
        #expect(byPath[wildcard]?.confidence == .medium)
        #expect([daemon, agent, wildcard].allSatisfy { byPath[$0]?.isForAllUsers == true && byPath[$0]?.isPreselected == false })
    }

    @Test("Receipts: the ones that installed the app, the ones its cask forgets, and likely ones named after it; Apple's never")
    func receipts() throws {
        let mac = try HelperMac()
        defer { mac.remove() }
        let app = try mac.bundle
        let pkgutil = FakePkgutil([
            ["--file-info", mac.app]: """
                volume: /
                path: \(mac.app)

                pkgid: com.example.App.pkg
                pkg-version: 1.2
                install-time: 1764000000
                uid: 0

                pkgid: com.apple.pkg.Shared
                pkg-version: 1.0
                """,
            ["--pkgs"]: """
                com.apple.pkg.CLTools_Executables
                com.example.App.pkg
                com.example.App.helper.pkg
                com.cask.Example.core
                com.unrelated.pkg
                bad;id
                """,
            ["--pkg-info-plist", "com.example.App.helper.pkg"]: """
                <?xml version="1.0" encoding="UTF-8"?>
                <plist version="1.0"><dict><key>pkg-version</key><string>3.0</string>
                <key>install-time</key><integer>1765000000</integer></dict></plist>
                """,
        ])
        let cask = HomebrewCask(token: "example", apps: [mac.app], uninstall: HomebrewCask.Stanza(pkgutil: ["com\\.cask\\..*"]))
        let identity = AppIdentity(bundleID: app.bundleID, names: app.names, helperIDs: ["com.example.App.helper"])
        let receipts = PackageReceipts(runner: pkgutil).receipts(for: app, identity: identity, cask: cask)

        #expect(receipts.map(\.id) == ["com.example.App.pkg", "com.cask.Example.core", "com.example.App.helper.pkg"])
        #expect(receipts[0].evidence == .installedApp && receipts[0].version == "1.2")
        #expect(receipts[0].installedAt == Date(timeIntervalSince1970: 1_764_000_000))
        #expect(receipts[1].evidence == .homebrew(cask: "example") && receipts[1].isCertain)
        #expect(receipts[2].evidence == .bundleIDPrefix && !receipts[2].isCertain && receipts[2].version == "3.0")
        // pkgutil was only asked to read.
        #expect(pkgutil.commands.allSatisfy { $0[0] == "/usr/sbin/pkgutil" && ["--file-info", "--pkgs", "--pkg-info-plist"].contains($0[1]) })

        // Without pkgutil's answers there's nothing to list.
        #expect(PackageReceipts(runner: FakePkgutil()).receipts(for: app, identity: identity, cask: nil).isEmpty)
    }

    @Test("pkgutil's file info is read entry by entry, and a cask's pattern matches whole IDs only")
    func parsing() {
        let entries = PackageReceipts.fileInfo("volume: /\npath: /Applications/X.app\n\npkgid: a.b\npkg-version: 1\ninstall-time: 10\npkgid: c.d\n")
        #expect(entries.map(\.id) == ["a.b", "c.d"])
        #expect(entries[0].version == "1" && entries[0].installedAt == Date(timeIntervalSince1970: 10))
        #expect(entries[1].version == nil)
        #expect(PackageReceipts.matches("com.docker.vmnetd", pattern: "com\\.docker\\..*"))
        #expect(!PackageReceipts.matches("evil.com.docker.vmnetd", pattern: "com\\.docker\\..*"))
        #expect(!PackageReceipts.matches("com.docker", pattern: "(unclosed"))
        #expect(PackageReceipts.isPackageID("com.example.App.pkg") && !PackageReceipts.isPackageID("-rf") && !PackageReceipts.isPackageID("a..b"))
    }
}
