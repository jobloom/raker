import Darwin
import FileSystemKit
import Foundation
import RakerModel
import Synchronization
import Testing
@testable import AppCatalog

/// Answers `launchctl print` from canned domains and services, and keeps every command it's given.
/// It never runs anything, and answers anything but `print` with a failure.
final class FakeLaunchd: ProcessRunning, Sendable {
    struct Job: Sendable {
        var pid: Int32?
        /// What `print <domain>/<label>` says, its own block's lines.
        var lines: [String]
    }

    private let state: Mutex<(domains: [String: [String: Job]], disabled: [String: [String: Bool]], commands: [[String]])>
    private let answers: Bool

    /// - Parameter answers: Whether launchctl answers at all.
    init(answers: Bool = true) {
        state = Mutex(([:], [:], []))
        self.answers = answers
    }

    func load(_ label: String, in domain: String, pid: Int32? = nil, lines: [String]) {
        state.withLock { $0.domains[domain, default: [:]][label] = Job(pid: pid, lines: lines) }
    }

    func setDisabled(_ label: String, in domain: String, _ disabled: Bool) {
        state.withLock { $0.disabled[domain, default: [:]][label] = disabled }
    }

    var commands: [[String]] { state.withLock { $0.commands } }

    func run(_ command: ProcessRunner.Command) throws(ProcessRunner.Failure) -> ProcessRunner.Output {
        let (domains, disabled) = state.withLock { state in
            state.commands.append([command.executable] + command.arguments)
            return (state.domains, state.disabled)
        }
        func output(_ text: String?) -> ProcessRunner.Output {
            guard let text, answers else {
                return ProcessRunner.Output(termination: .exited(113), standardError: Data("Could not find service".utf8))
            }
            return ProcessRunner.Output(termination: .exited(0), standardOutput: Data(text.utf8))
        }
        guard command.executable == "/bin/launchctl", command.arguments.count == 2, command.arguments[0] == "print" else {
            return output(nil)
        }
        let target = command.arguments[1]
        // A whole domain: "gui/501" or "system".
        let isDomain = target == "system" || (target.hasPrefix("gui/") && target.split(separator: "/").count == 2)
        if isDomain {
            let jobs = domains[target] ?? [:]
            var lines = ["\(target) = {", "\ttype = login", "", "\tservices = {"]
            for (label, job) in jobs.sorted(by: { $0.key < $1.key }) {
                lines.append("\t\t\(job.pid.map(String.init) ?? "0")\t-\t\(label)")
            }
            lines += ["\t}", "", "\tdisabled services = {"]
            for (label, off) in (disabled[target] ?? [:]).sorted(by: { $0.key < $1.key }) {
                lines.append("\t\t\"\(label)\" => \(off ? "disabled" : "enabled")")
            }
            lines += ["\t}", "}"]
            return output(lines.joined(separator: "\n"))
        }
        // One service: "gui/501/com.example.x".
        guard let slash = target.lastIndex(of: "/") else { return output(nil) }
        let domain = String(target[..<slash])
        let label = String(target[target.index(after: slash)...])
        guard let job = domains[domain]?[label] else { return output(nil) }
        return output(([target + " = {"] + job.lines.map { "\t" + $0 } + (job.pid.map { ["\tpid = \($0)"] } ?? []) + ["}"])
            .joined(separator: "\n"))
    }
}

/// Signatures given per program, and one for the rest.
struct FakeSignatures: CodeSignatureReading {
    var byPath: [String: LaunchItem.Signature] = [:]
    var otherwise: LaunchItem.Signature = .developer(team: "TEAM123456")
    func signature(of path: String) -> LaunchItem.Signature { byPath[path] ?? otherwise }
}

/// A Mac's launchd folders in a temporary folder: the person's LaunchAgents, and the system's
/// LaunchAgents and LaunchDaemons, with an app whose helper the jobs run.
struct LaunchFixture {
    let fixture: Fixture
    var root: String { fixture.path }
    var home: String { root + "/home" }
    var folders: LaunchItemFinder.Folders {
        LaunchItemFinder.Folders(userAgents: home + "/Library/LaunchAgents", allUsersAgents: root + "/Library/LaunchAgents",
                                 daemons: root + "/Library/LaunchDaemons")
    }
    var app: String { root + "/Applications/Example.app" }
    var helper: String { app + "/Contents/MacOS/helper" }

    init() throws {
        fixture = try Fixture()
        for folder in [home + "/Library/LaunchAgents", root + "/Library/LaunchAgents", root + "/Library/LaunchDaemons"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try fixture.app("Applications/Example.app", bundleID: "com.example.app", name: "Example", executable: armHeader)
        try Data(armHeader).write(to: URL(fileURLWithPath: helper))
    }

    var exampleApp: AppBundleInfo {
        AppBundleInfo(path: app, bundleID: "com.example.app", name: "Example", version: "1.0", source: .direct,
                      architecture: .appleSilicon, names: ["Example"])
    }

    /// Writes a launchd property list; nil for `job` writes an empty one.
    @discardableResult
    func plist(_ path: String, _ job: [String: Any]?) throws -> String {
        try PropertyListSerialization.data(fromPropertyList: job ?? [String: Any](), format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: path))
        return path
    }

    func finder(_ launchd: FakeLaunchd, signatures: FakeSignatures = FakeSignatures()) -> LaunchItemFinder {
        LaunchItemFinder(folders: folders, runner: launchd, userID: 501, apps: [exampleApp], signatures: signatures)
    }

    func remove() { fixture.remove() }
}

@Suite("Startup and background items")
struct LaunchItemsTests {
    @Test("Each folder's property lists, with what launchd has loaded, the app each belongs to, its program and signature; nothing chosen, only print asked")
    func listsEverything() throws {
        let mac = try LaunchFixture()
        defer { mac.remove() }
        let agents = mac.folders.userAgents
        let updater = try mac.plist(agents + "/com.example.updater.plist",
                                    ["Label": "com.example.updater", "Program": mac.helper, "RunAtLoad": true, "KeepAlive": true])
        let gone = try mac.plist(agents + "/com.example.gone.plist",
                                 ["Label": "com.example.gone", "ProgramArguments": [mac.root + "/Old.app/Contents/MacOS/tool", "--x"]])
        let empty = try mac.plist(agents + "/com.example.empty.plist", nil)
        let renamed = try mac.plist(agents + "/com.example.renamed.plist", ["Label": "com.example.twin", "Program": "/usr/bin/true"])
        let off = try mac.plist(agents + "/com.example.off.plist", ["Label": "com.example.off", "Program": mac.helper])
        try FileManager.default.createSymbolicLink(atPath: agents + "/com.example.link.plist", withDestinationPath: updater)
        let shared = try mac.plist(mac.folders.allUsersAgents + "/com.vendor.agent.plist",
                                   ["Label": "com.vendor.agent", "ProgramArguments": ["/usr/local/bin/agent"],
                                    "AssociatedBundleIdentifiers": ["com.example.app"]])
        let daemon = try mac.plist(mac.folders.daemons + "/com.example.app.helper.plist",
                                   ["Label": "com.example.app.helper", "Program": mac.root + "/PrivilegedHelperTools/com.example.app.helper"])
        let apple = try mac.plist(mac.folders.daemons + "/com.apple.thing.plist", ["Label": "com.apple.thing", "Program": "/usr/bin/true"])

        let launchd = FakeLaunchd()
        launchd.load("com.example.updater", in: "gui/501", pid: 4242, lines: ["path = \(updater)", "state = running"])
        launchd.load("com.example.twin", in: "gui/501", lines: ["path = /opt/example/com.example.twin.plist"])
        launchd.load("com.example.registered", in: "gui/501", lines: [
            "path = (submitted by smd.337)", "managed_by = com.apple.xpc.ServiceManagement",
            "program identifier = com.example.registered (mode: 1)", "parent bundle identifier = com.example.app",
        ])
        launchd.load("com.example.vanished", in: "gui/501", lines: ["path = \(agents)/com.example.vanished.plist"])
        launchd.load("com.example.manual", in: "gui/501", lines: ["path = /opt/example/manual.plist", "program = /opt/example/tool"])
        launchd.load("com.apple.Finder", in: "gui/501", pid: 300, lines: ["path = /System/Library/LaunchAgents/com.apple.Finder.plist"])
        launchd.load("com.openssh.ssh-agent", in: "gui/501", lines: ["path = /System/Library/LaunchAgents/com.openssh.ssh-agent.plist"])
        launchd.load("application.com.example.app.123.456", in: "gui/501", pid: 900, lines: ["type = Application"])
        launchd.load("com.example.app.helper", in: "system", lines: ["path = \(daemon)"])
        launchd.setDisabled("com.example.off", in: "gui/501", true)

        let report = mac.finder(launchd, signatures: FakeSignatures(byPath: [mac.helper: .developer(team: "EXAMPLE123")])).find()
        #expect(report.sessionAnswered && report.systemAnswered && report.unreadableFolders.isEmpty)
        let byID = Dictionary(uniqueKeysWithValues: report.items.map { ($0.id, $0) })

        let running = try #require(byID[updater])
        #expect(running.place == .userAgents && running.label == "com.example.updater")
        #expect(running.state == .running(pid: 4242))
        #expect(running.runsAtLoad && running.keepsAlive && !running.isDisabled)
        #expect(running.program == mac.helper && running.programState == .present)
        #expect(running.owner == LaunchItem.Owner(name: "Example", bundleID: "com.example.app", appPath: mac.app, evidence: .programInsideApp))
        #expect(running.signature == .developer(team: "EXAMPLE123"))
        #expect(running.canStage && running.canStop && !running.needsAdministrator)

        let missing = try #require(byID[gone])
        #expect(missing.state == .notLoaded && missing.programState == .missing && missing.signature == .notChecked)
        // The app it ran from isn't there: named after its bundle, not installed.
        #expect(missing.owner?.name == "Old" && missing.owner?.isInstalled == false)
        #expect(missing.canStage && !missing.canStop)

        let labelless = try #require(byID[empty])
        #expect(labelless.problem == .noLabel && labelless.label == nil && labelless.state == .notLoaded && labelless.canStage)

        #expect(byID[renamed]?.state == .loadedFromElsewhere("/opt/example/com.example.twin.plist"))
        #expect(byID[renamed]?.canStop == false)
        #expect(byID[off]?.isDisabled == true)
        let link = try #require(byID[agents + "/com.example.link.plist"])
        #expect(link.problem == .link && !link.canStage)

        let forEveryone = try #require(byID[shared])
        #expect(forEveryone.place == .allUsersAgents && forEveryone.needsAdministrator && forEveryone.canStage)
        #expect(forEveryone.owner?.evidence == .declared && forEveryone.owner?.name == "Example")
        #expect(forEveryone.state == .notLoaded)

        let root = try #require(byID[daemon])
        #expect(root.place == .daemons && root.state == .loaded && root.programState == .missing && root.canStop)
        #expect(root.owner?.evidence == .label)
        let macOS = try #require(byID[apple])
        #expect(macOS.isApple && !macOS.canStage && !macOS.canStop && macOS.finding() == nil)

        let registered = try #require(report.items.first { $0.label == "com.example.registered" })
        #expect(registered.place == .registeredByApps && registered.path == nil && !registered.canStage && !registered.canStop)
        #expect(registered.owner == LaunchItem.Owner(name: "Example", bundleID: "com.example.app", appPath: mac.app, evidence: .registered))
        let vanished = try #require(report.items.first { $0.label == "com.example.vanished" })
        #expect(vanished.place == .userAgents && vanished.problem == .propertyListGone && vanished.canStop && !vanished.canStage)
        let manual = try #require(report.items.first { $0.label == "com.example.manual" })
        #expect(manual.place == .elsewhere && !manual.canStage && !manual.canStop)
        // macOS's own, and the processes launchd keeps for running apps, aren't listed.
        #expect(!report.items.contains { ["com.apple.Finder", "com.openssh.ssh-agent"].contains($0.label ?? "") })
        #expect(!report.items.contains { $0.label?.hasPrefix("application.") == true })
        // The person's agents first, then for every user, daemons, registered, elsewhere.
        #expect(report.items.map(\.place) == report.items.map(\.place).sorted {
            LaunchItem.Place.allCases.firstIndex(of: $0)! < LaunchItem.Place.allCases.firstIndex(of: $1)!
        })

        // Nothing is ever chosen; launchctl was only asked to print.
        let findings = report.items.compactMap { $0.finding() }
        #expect(findings.count == 7)
        #expect(findings.allSatisfy { !$0.preselected && $0.safety == .review })
        #expect(launchd.commands.allSatisfy { $0.count == 3 && $0[0] == "/bin/launchctl" && $0[1] == "print" })
    }

    @Test("Without launchctl's answer, an item's state is unknown, never “not loaded”")
    func launchctlSilent() throws {
        let mac = try LaunchFixture()
        defer { mac.remove() }
        let agent = try mac.plist(mac.folders.userAgents + "/com.example.updater.plist", ["Label": "com.example.updater"])
        let report = mac.finder(FakeLaunchd(answers: false)).find()
        #expect(!report.sessionAnswered && !report.systemAnswered)
        #expect(report.items.map(\.id) == [agent])
        #expect(report.items.first?.state == .unknown)
        #expect(report.items.first?.canStop == false)
    }

    @Test("A folder that isn't there holds nothing; one that can't be read is named")
    func folders() throws {
        let mac = try LaunchFixture()
        defer {
            chmod(mac.folders.daemons, 0o755)
            mac.remove()
        }
        try FileManager.default.removeItem(atPath: mac.folders.allUsersAgents)
        chmod(mac.folders.daemons, 0)
        let report = mac.finder(FakeLaunchd()).find()
        #expect(report.unreadableFolders == [mac.folders.daemons])
        #expect(report.items.isEmpty)
    }

    @Test("Staging records the label and program as a witness, which holds until the property list names something else")
    func witness() throws {
        let mac = try LaunchFixture()
        defer { mac.remove() }
        let path = try mac.plist(mac.folders.userAgents + "/com.example.updater.plist",
                                 ["Label": "com.example.updater", "Program": mac.helper])
        let item = try #require(mac.finder(FakeLaunchd()).find().items.first)
        let finding = try #require(item.finding())
        #expect(finding.id == LaunchItem.findingID(path))
        #expect(finding.witnessKinds == [LaunchItem.witnessEvidence])
        #expect(finding.witnessValues(LaunchItem.witnessEvidence) == ["com.example.updater", mac.helper])
        #expect(LaunchItem.witness.check(finding) == .holds)

        // Rewritten to start something else.
        try mac.plist(path, ["Label": "com.example.updater", "Program": "/usr/bin/true"])
        #expect(LaunchItem.witness.check(finding) == .changed)
        // Swapped for a link.
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: mac.helper)
        #expect(LaunchItem.witness.check(finding) == .changed)
        try FileManager.default.removeItem(atPath: path)
        #expect(LaunchItem.witness.check(finding) == .gone)

        // One that can't be read now can't be told to hold.
        try mac.plist(path, ["Label": "com.example.updater", "Program": mac.helper])
        #expect(LaunchItem.witness.check(finding) == .holds)
        chmod(path, 0)
        #expect(LaunchItem.witness.check(finding) == .changed)
        chmod(path, 0o644)

        // A finding without the witness's two values never holds.
        var broken = finding
        broken.evidence = [.custom(kind: LaunchItem.witnessEvidence, values: ["only one"])]
        #expect(LaunchItem.witness.check(broken) == .changed)
    }

    @Test("A property list that can't be read is listed, never stageable, and its state is unknown")
    func unreadable() throws {
        let mac = try LaunchFixture()
        defer { mac.remove() }
        let path = try mac.plist(mac.folders.userAgents + "/com.example.locked.plist", ["Label": "com.example.locked"])
        chmod(path, 0)
        defer { chmod(path, 0o644) }
        try FileManager.default.createDirectory(atPath: mac.folders.userAgents + "/com.example.folder.plist", withIntermediateDirectories: true)
        let report = mac.finder(FakeLaunchd()).find()
        let locked = try #require(report.items.first { $0.path == path })
        #expect(locked.problem == .unreadable && locked.state == .unknown && !locked.canStage && locked.finding() == nil)
        let folder = try #require(report.items.first { $0.path?.hasSuffix("com.example.folder.plist") == true })
        #expect(!folder.canStage && folder.finding() == nil)
    }

    @Test("A label that starts with an installed app's bundle ID is likely that app's; a bare vendor prefix isn't")
    func ownerByLabel() throws {
        let mac = try LaunchFixture()
        defer { mac.remove() }
        let finder = mac.finder(FakeLaunchd())
        #expect(finder.owner(declared: [], program: nil, label: "com.example.app.updater")?.evidence == .label)
        #expect(finder.owner(declared: [], program: nil, label: "com.example.app")?.name == "Example")
        #expect(finder.owner(declared: [], program: nil, label: "com.example.other") == nil)
        #expect(finder.owner(declared: [], program: nil, label: "com.example.appendix") == nil)
        // An app the property list names but that isn't installed is named by its ID.
        #expect(finder.owner(declared: ["com.gone.app"], program: nil, label: nil)
            == LaunchItem.Owner(name: "com.gone.app", bundleID: "com.gone.app", appPath: nil, evidence: .declared))
    }
}
