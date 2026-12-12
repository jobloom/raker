import AppCatalog
import CleanEngine
import Darwin
import FileSystemKit
import Foundation
import Persistence
import RakerModel
import Synchronization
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

/// Settings kept in memory, never in the Mac's preferences.
private final class MemoryPreferences: PreferenceStore {
    private var values: [String: Any] = [:]
    func object(forKey defaultName: String) -> Any? { values[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
}

private struct NoApps: AppDirectory {
    func installedApp(bundleID: String) -> InstalledApp? { nil }
    func isRunning(bundleID: String) -> Bool { false }
}

private struct LocalFiles: CloudFileChecking {
    func status(of path: String) -> CloudStatus { .local }
}

/// Moves items into a folder that stands in for the Trash: nothing here reaches the real one.
private struct FolderTrash: TrashService {
    let folder: String

    func moveToTrash(_ path: String) throws -> String {
        let destination = folder + "/" + (path as NSString).lastPathComponent
        try FileManager.default.moveItem(atPath: path, toPath: destination)
        return destination
    }
}

/// launchd as the tests set it up: the jobs loaded in the person's session and the system domain,
/// each with the property list it was loaded from. It answers `print` and records `bootout`, which
/// unloads the job here; it never runs anything.
private final class StandInLaunchd: ProcessRunning, Sendable {
    private let state = Mutex<(jobs: [String: [String: String]], commands: [[String]])>(([:], []))

    func load(_ label: String, in domain: String, from plist: String) {
        state.withLock { $0.jobs[domain, default: [:]][label] = plist }
    }

    var commands: [[String]] { state.withLock { $0.commands } }
    var bootouts: [[String]] { commands.filter { $0.first == "bootout" } }

    func run(_ command: ProcessRunner.Command) throws(ProcessRunner.Failure) -> ProcessRunner.Output {
        let text: String? = state.withLock { state in
            state.commands.append(command.arguments)
            guard command.arguments.count == 2 else { return nil }
            let target = command.arguments[1]
            if target == "system" || (target.hasPrefix("gui/") && target.split(separator: "/").count == 2) {
                let lines = (state.jobs[target] ?? [:]).keys.sorted().map { "\t\t0\t-\t\($0)" }
                return ([target + " = {", "\tservices = {"] + lines + ["\t}", "}"]).joined(separator: "\n")
            }
            guard let slash = target.lastIndex(of: "/") else { return nil }
            let domain = String(target[..<slash]), label = String(target[target.index(after: slash)...])
            guard let plist = state.jobs[domain]?[label] else { return nil }
            switch command.arguments[0] {
            case "print": return "\(target) = {\n\tpath = \(plist)\n\tstate = waiting\n}\n"
            case "bootout":
                state.jobs[domain]?[label] = nil
                return ""
            default: return nil
            }
        }
        return ProcessRunner.Output(termination: .exited(text == nil ? 113 : 0), standardOutput: Data((text ?? "").utf8))
    }
}

/// The administrator's prompt, standing in: it records each command and answers as told.
private final class StandInAdministrator: RootCommandRunning, Sendable {
    let executable = "/Applications/Raker.app/Contents/Helpers/raker"
    private let state: Mutex<(answer: AdministratorRun, runs: [[String]])>

    init(answer: AdministratorRun) { state = Mutex((answer, [])) }

    var runs: [[String]] { state.withLock { $0.runs } }

    func runCommand(_ arguments: [String], prompt: String) -> (run: AdministratorRun, output: String) {
        state.withLock { state in
            state.runs.append(arguments)
            return (state.answer, "Boot out com.example.helper: done (loaded from /Library/LaunchDaemons/com.example.helper.plist).")
        }
    }
}

/// A Mac's launchd folders in a temporary folder, with Startup Items pointed at them.
@MainActor
private struct StartupMac {
    let root: String
    let app: AppModel
    let model: StartupItemsModel
    let launchd = StandInLaunchd()
    let database: AppDatabase

    var agents: String { root + "/home/Library/LaunchAgents" }
    var daemons: String { root + "/Library/LaunchDaemons" }
    var trash: String { root + "/Trash" }
    var agent: String { agents + "/com.example.updater.plist" }
    var daemon: String { daemons + "/com.example.helper.plist" }
    var apple: String { daemons + "/com.apple.thing.plist" }

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-startup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try FileStatus.resolvedPath(base.path)
        for folder in [root + "/home/Library/LaunchAgents", root + "/Library/LaunchAgents", root + "/Library/LaunchDaemons",
                       root + "/Trash"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        database = try AppDatabase.inMemory()
        app = AppModel(database: database, cloudFiles: LocalFiles(), preferences: MemoryPreferences())
        model = app.startupItems
        model.folders = LaunchItemFinder.Folders(userAgents: root + "/home/Library/LaunchAgents",
                                                 allUsersAgents: root + "/Library/LaunchAgents", daemons: root + "/Library/LaunchDaemons")
        model.runner = launchd
        model.userID = 501
        model.signatures = NoSignatures()
        model.administrator = nil
        try write(agent, ["Label": "com.example.updater", "Program": "/opt/aaa/tool", "RunAtLoad": true])
        try write(daemon, ["Label": "com.example.helper", "Program": "/Library/PrivilegedHelperTools/com.example.helper"])
        try write(apple, ["Label": "com.apple.thing", "Program": "/usr/bin/true"])
        launchd.load("com.example.updater", in: "gui/501", from: agent)
        launchd.load("com.example.helper", in: "system", from: daemon)
    }

    func write(_ path: String, _ job: [String: Any]) throws {
        try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0).write(to: URL(fileURLWithPath: path))
    }

    func item(_ path: String) throws -> LaunchItem {
        try #require(model.report?.items.first { $0.path == path })
    }

    func executor() -> CleanupExecutor {
        CleanupExecutor(homeDirectory: root + "/home", trash: FolderTrash(folder: trash), apps: NoApps(), journal: database.journal,
                        volumePath: root, cloudFiles: LocalFiles(), witnesses: Sidebar.witnesses)
    }

    func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    func remove() { try? FileManager.default.removeItem(atPath: root) }
}

private struct NoSignatures: CodeSignatureReading {
    func signature(of path: String) -> LaunchItem.Signature { .notChecked }
}

@Suite("Startup Items in the app", .serialized)
@MainActor
struct StartupItemsModelTests {
    @Test("Listing chooses nothing; checking an item stages its property list; Apple's can't be staged")
    func staging() async throws {
        let mac = try StartupMac()
        defer { mac.remove() }
        await mac.app.refreshStartupItems()
        #expect(mac.app.tray.isEmpty)
        let agent = try mac.item(mac.agent)
        #expect(agent.state == .loaded && agent.canStage && agent.canStop)

        mac.app.startupItemsSelection.insert(LaunchItem.findingID(mac.agent))
        let staged = try #require(mac.app.tray.items.first)
        #expect(staged.source == .startupItems && staged.finding.path == mac.agent)
        #expect(!staged.finding.preselected && staged.finding.safety == .review)
        #expect(staged.finding.witnessKinds == [LaunchItem.witnessEvidence])

        // Apple's daemon has no finding, so checking it stages nothing.
        #expect(try mac.item(mac.apple).isApple)
        mac.app.startupItemsSelection.insert(LaunchItem.findingID(mac.apple))
        #expect(mac.app.tray.count == 1)
        mac.app.startupItemsSelection.remove(LaunchItem.findingID(mac.agent))
        #expect(mac.app.tray.isEmpty)
        // Only launchctl print was asked.
        #expect(mac.launchd.bootouts.isEmpty)
    }

    @Test("Looking again keeps a staged item only while it's listed as it was staged; one that changed leaves the Tray")
    func lookingAgain() async throws {
        let mac = try StartupMac()
        defer { mac.remove() }
        await mac.app.refreshStartupItems()
        mac.app.startupItemsSelection.insert(LaunchItem.findingID(mac.agent))
        mac.app.startupItemsSelection.insert(LaunchItem.findingID(mac.daemon))
        #expect(mac.app.tray.count == 2)

        await mac.app.refreshStartupItems()
        #expect(mac.app.tray.count == 2)

        // Rewritten to start something else: it leaves the Tray instead of following the change.
        try mac.write(mac.agent, ["Label": "com.example.updater", "Program": "/opt/bbb/tool", "RunAtLoad": true])
        await mac.app.refreshStartupItems()
        #expect(mac.app.tray.items.map(\.finding.path) == [mac.daemon])
        // Gone: it leaves too.
        try FileManager.default.removeItem(atPath: mac.daemon)
        await mac.app.refreshStartupItems()
        #expect(mac.app.tray.isEmpty)
    }

    @Test("A staged leftover launch job that now names something else leaves the Tray instead of following")
    func leftoverJobs() throws {
        let mac = try StartupMac()
        defer { mac.remove() }
        let status = try FileStatus.of(mac.agent)
        func finding(program: String, identity: FileIdentity = status.identity) -> Finding {
            Finding(id: "leftovers:" + mac.agent, subject: .file(FileRef(path: mac.agent, identity: identity)), category: "apps.launchAgent",
                    safety: .review, size: SizeEstimate(logical: 1, allocated: 1, reclaimable: nil),
                    evidence: [.custom(kind: LaunchItem.witnessEvidence, values: ["com.example.updater", program])],
                    explanation: "Left behind")
        }
        mac.app.updateTray { $0.stage(TrayItem(finding: finding(program: "/opt/aaa/tool"), source: .leftovers)) }
        mac.app.unstageChangedLaunchJobs(from: .leftovers, listedNow: [finding(program: "/opt/aaa/tool")])
        #expect(mac.app.tray.count == 1)
        mac.app.unstageChangedLaunchJobs(from: .leftovers, listedNow: [])
        #expect(mac.app.tray.count == 1)
        mac.app.unstageChangedLaunchJobs(from: .leftovers, listedNow: [finding(program: "/opt/bbb/tool")])
        #expect(mac.app.tray.isEmpty)
    }

    @Test("Stop asks first; Cancel stops nothing; Stop boots out only the job loaded from that property list, once")
    func stopsAfterAsking() async throws {
        let mac = try StartupMac()
        defer { mac.remove() }
        await mac.app.refreshStartupItems()
        let agent = try mac.item(mac.agent)

        mac.model.askToStop(agent)
        let first = try #require(mac.model.stopQuestion)
        #expect(first.title == "Stop com.example.updater?")
        #expect(first.message.contains("starts again when you next log in"))
        mac.model.cancelStop()
        await mac.model.confirmStop(first)
        #expect(mac.launchd.bootouts.isEmpty)

        mac.model.askToStop(agent)
        let second = try #require(mac.model.stopQuestion)
        await mac.model.confirmStop(second)
        #expect(mac.launchd.bootouts == [["bootout", "gui/501/com.example.updater"]])
        #expect(mac.model.notice?.hasPrefix("Stopped com.example.updater") == true)
        #expect(try mac.item(mac.agent).state == .notLoaded)
        await mac.model.confirmStop(second)
        #expect(mac.launchd.bootouts.count == 1)

        // A job with its label loaded from another property list is never stopped from here.
        mac.launchd.load("com.example.updater", in: "gui/501", from: mac.root + "/elsewhere/com.example.updater.plist")
        await mac.app.refreshStartupItems()
        let twin = try mac.item(mac.agent)
        #expect(!twin.canStop)
        mac.model.askToStop(twin)
        #expect(mac.model.stopQuestion == nil)
    }

    @Test("A daemon is stopped through the administrator prompt, only from its own property list; without one, nothing runs")
    func stopsDaemonAsAdministrator() async throws {
        let mac = try StartupMac()
        defer { mac.remove() }
        await mac.app.refreshStartupItems()
        let daemon = try mac.item(mac.daemon)
        #expect(daemon.needsAdministrator && daemon.canStop)

        // No way to ask: the command to run in Terminal is given instead, and nothing runs.
        mac.model.askToStop(daemon)
        await mac.model.confirmStop(try #require(mac.model.stopQuestion))
        #expect(mac.model.notice?.contains("sudo raker root bootout --user 501 --plist \(mac.daemon) -- com.example.helper") == true)
        #expect(mac.launchd.bootouts.isEmpty)

        let cancelled = StandInAdministrator(answer: .cancelled)
        mac.model.administrator = cancelled
        mac.model.askToStop(daemon)
        await mac.model.confirmStop(try #require(mac.model.stopQuestion))
        #expect(cancelled.runs == [["root", "bootout", "--yes", "--user", "501", "--plist", mac.daemon, "--", "com.example.helper"]])
        #expect(mac.model.notice == "Cancelled: com.example.helper wasn't stopped.")

        let administrator = StandInAdministrator(answer: .ran(succeeded: true, message: ""))
        mac.model.administrator = administrator
        mac.model.askToStop(daemon)
        await mac.model.confirmStop(try #require(mac.model.stopQuestion))
        #expect(administrator.runs.count == 1)
        #expect(mac.model.notice?.hasPrefix("Stopped com.example.helper.") == true)
        // The app itself never ran launchctl bootout for root's job.
        #expect(mac.launchd.bootouts.isEmpty)
    }

    @Test("After a cleanup, the person's agents it moved to the Trash are stopped, each only from where it was")
    func afterCleanup() async throws {
        let mac = try StartupMac()
        defer { mac.remove() }
        await mac.app.refreshStartupItems()
        mac.app.startupItemsSelection.insert(LaunchItem.findingID(mac.agent))

        // Nothing is cleaned for real: the executor runs on the stand-in Trash, as cleaning the Tray would.
        let receipt = await mac.executor().execute(mac.app.trayPlan(permanentDeletionConfirmed: false))
        guard case .movedToTrash(let trashed) = receipt.items.first?.outcome else {
            Issue.record("\(String(describing: receipt.items.first?.outcome))")
            return
        }
        #expect(trashed == mac.trash + "/com.example.updater.plist")
        mac.app.lastReceipt = receipt
        SidebarArea.apps.cleaned(mac.app, CleanedItems(receipt, stagedFrom: [.startupItems]))
        let launchd = mac.launchd
        try await waitUntil { !launchd.bootouts.isEmpty }
        #expect(launchd.bootouts == [["bootout", "gui/501/com.example.updater"]])
        let model = mac.model
        try await waitUntil { model.report?.items.contains { $0.path == mac.agent } == false }
        #expect(model.notice == "Stopped com.example.updater as its property list went to the Trash.")
    }

    @Test("A staged property list rewritten to start something else, at the same size and date, stays where it is")
    func witnessAtCleaning() async throws {
        let mac = try StartupMac()
        defer { mac.remove() }
        await mac.app.refreshStartupItems()
        mac.app.startupItemsSelection.insert(LaunchItem.findingID(mac.agent))
        var before = stat()
        #expect(lstat(mac.agent, &before) == 0)
        // Same length, same place on disk, its date put back: only what it names changed.
        try mac.write(mac.agent, ["Label": "com.example.updater", "Program": "/opt/bbb/tool", "RunAtLoad": true])
        var times = [before.st_atimespec, before.st_mtimespec]
        #expect(utimensat(AT_FDCWD, mac.agent, &times, AT_SYMLINK_NOFOLLOW) == 0)
        var after = stat()
        #expect(lstat(mac.agent, &after) == 0)
        #expect(after.st_ino == before.st_ino && after.st_size == before.st_size)

        let receipt = await mac.executor().execute(mac.app.trayPlan(permanentDeletionConfirmed: false))
        #expect(receipt.items.map(\.outcome) == [.skipped(.changedSinceScan)])
        #expect(mac.exists(mac.agent))
        #expect(try FileManager.default.contentsOfDirectory(atPath: mac.trash).isEmpty)
    }
}
