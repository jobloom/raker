import AppCatalog
import CleanEngine
import FileSystemKit
import Foundation
import Persistence
import RakerModel
import RuleEngine
import Synchronization
import SystemKit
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

/// A folder event stream the test drives, standing in for FSEvents.
private final class FakeFolderEvents: FolderEventSource, @unchecked Sendable {
    private let lock = NSLock()
    private var deliver: (@Sendable ([FolderEvent]) -> Void)?
    private(set) var watched: String?

    func start(watching folder: String, deliver: @escaping @Sendable ([FolderEvent]) -> Void) -> Bool {
        lock.withLock {
            watched = folder
            self.deliver = deliver
        }
        return true
    }

    func stop() {
        lock.withLock { deliver = nil }
    }

    func send(_ events: [FolderEvent]) {
        let deliver = lock.withLock { self.deliver }
        deliver?(events)
    }
}

private struct NoApps: AppDirectory {
    func installedApp(bundleID: String) -> InstalledApp? { nil }
    func isRunning(bundleID: String) -> Bool { false }
}

/// Apps that run until they're asked to quit, unless they ignore it; forcing always works.
@MainActor
private final class FakeRunningApps: RunningAppControlling {
    var running: Set<String>
    var ignoresQuit: Set<String>
    private(set) var asked: [String] = []
    private(set) var forced: [String] = []

    init(running: Set<String>, ignoresQuit: Set<String> = []) {
        self.running = running
        self.ignoresQuit = ignoresQuit
    }

    func isRunning(bundleID: String) -> Bool { running.contains(bundleID) }

    func askToQuit(bundleID: String) -> Bool {
        asked.append(bundleID)
        if !ignoresQuit.contains(bundleID) { running.remove(bundleID) }
        return true
    }

    func forceQuit(bundleID: String) -> Bool {
        forced.append(bundleID)
        running.remove(bundleID)
        return true
    }
}

/// Keeps the notifications it's asked to show.
private final class FakeNotifier: AppTrashNotifying, Sendable {
    private let shown = Mutex<[(name: String, route: NotificationRoute)]>([])
    var notifications: [(name: String, route: NotificationRoute)] { shown.withLock { $0 } }

    func requestPermission() async throws -> Bool { true }

    func showAppMovedToTrash(appName: String, route: NotificationRoute) async throws {
        shown.withLock { $0.append((appName, route)) }
    }
}

/// Answers launchctl from the loaded labels and the property list each was loaded from, and keeps
/// what it was asked. Nothing is run.
private final class FakeLaunchctl: ProcessRunning, Sendable {
    private let state: Mutex<(loaded: [String: String], commands: [[String]])>

    /// - Parameter loaded: Each loaded label, with the property list launchd loaded it from.
    init(loaded: [String: String]) { state = Mutex((loaded, [])) }

    var commands: [[String]] { state.withLock { $0.commands } }

    func run(_ command: ProcessRunner.Command) throws(ProcessRunner.Failure) -> ProcessRunner.Output {
        let target = String(command.arguments.last?.split(separator: "/").last ?? "")
        let printed = state.withLock { state -> String? in
            state.commands.append(command.arguments)
            guard let plist = state.loaded[target] else { return nil }
            if command.arguments.first == "bootout" { state.loaded[target] = nil }
            return "\(command.arguments.last ?? "") = {\n\tpath = \(plist)\n\tstate = running\n}\n"
        }
        return ProcessRunner.Output(termination: .exited(printed == nil ? 113 : 0), standardOutput: Data((printed ?? "").utf8),
                                    standardError: Data(), timedOut: false, truncated: false)
    }
}

/// pkgutil standing in: answers its file info and package list as told, by exact arguments, and
/// keeps every command. Nothing is run.
private final class StandInPkgutil: ProcessRunning, Sendable {
    private let state = Mutex<(answers: [[String]: String], commands: [[String]])>(([:], []))

    func answer(_ arguments: [String], _ text: String) {
        state.withLock { $0.answers[arguments] = text }
    }

    var commands: [[String]] { state.withLock { $0.commands } }

    func run(_ command: ProcessRunner.Command) throws(ProcessRunner.Failure) -> ProcessRunner.Output {
        let answer = state.withLock { state -> String? in
            state.commands.append([command.executable] + command.arguments)
            return state.answers[command.arguments]
        }
        return ProcessRunner.Output(termination: .exited(answer == nil ? 1 : 0), standardOutput: Data((answer ?? "").utf8))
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
            return (state.answer, "Forget receipt com.example.raker-test.resetter.pkg: done (the receipt of version 1.0).")
        }
    }
}

/// A Mac in a folder: an app, Resetter, with a file of each kind in a fake home folder, a Trash
/// folder, and nothing of the real home folder, the real Trash or a real app. Nothing is ever
/// cleaned here: what's staged is checked, and the cleanup's part is given as a receipt.
@MainActor
private struct AppsMac {
    static let bundleID = "com.example.raker-test.resetter"

    let root: String
    let model: AppModel
    let running: FakeRunningApps
    let notifier = FakeNotifier()
    let launchctl: FakeLaunchctl
    let pkgutil = StandInPkgutil()

    var home: String { root + "/home" }
    var app: String { root + "/Applications/Resetter.app" }
    var trash: String { root + "/Trash" }
    /// Folders standing in for /Library/LaunchDaemons, /Library/LaunchAgents and /Library/PrivilegedHelperTools.
    var system: SystemComponentFolders {
        SystemComponentFolders(launchDaemons: root + "/Library/LaunchDaemons", launchAgents: root + "/Library/LaunchAgents",
                               privilegedHelperTools: root + "/Library/PrivilegedHelperTools")
    }

    init(running bundleIDs: Set<String> = [], ignoresQuit: Set<String> = []) async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-staging-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try FileStatus.resolvedPath(base.path)
        let id = Self.bundleID
        launchctl = FakeLaunchctl(loaded: [id: root + "/home/Library/LaunchAgents/\(id).plist"])
        for folder in ["Library/LaunchDaemons", "Library/LaunchAgents", "Library/PrivilegedHelperTools"] {
            try FileManager.default.createDirectory(atPath: root + "/" + folder, withIntermediateDirectories: true)
        }
        for folder in [
            "Applications/Resetter.app/Contents/MacOS", "Trash",
            "home/Library/Caches/\(id)", "home/Library/Saved Application State/\(id).savedState",
            "home/Library/HTTPStorages/\(id)", "home/Library/WebKit/\(id)", "home/Library/Logs/\(id)",
            "home/Library/Application Support/\(id)", "home/Library/Containers/\(id)/Data/Documents",
            "home/Library/Application Scripts/\(id)", "T/\(id)", "C/\(id)",
        ] {
            try FileManager.default.createDirectory(atPath: root + "/" + folder, withIntermediateDirectories: true)
            try Data(repeating: 9, count: 2_000).write(to: URL(fileURLWithPath: root + "/" + folder + "/data"))
        }
        for plist in ["home/Library/Preferences/\(id).plist", "home/Library/Cookies/\(id).binarycookies",
                      "home/Library/LaunchAgents/\(id).plist"] {
            try FileManager.default.createDirectory(atPath: (root + "/" + plist as NSString).deletingLastPathComponent,
                                                    withIntermediateDirectories: true)
            try Data([1, 2, 3]).write(to: URL(fileURLWithPath: root + "/" + plist))
        }
        // The app's launch agent, as launchd reads it: what it names is checked again before it goes.
        try PropertyListSerialization.data(fromPropertyList: ["Label": id, "Program": root + "/Applications/Resetter.app/Contents/MacOS/agent"],
                                           format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: root + "/home/Library/LaunchAgents/\(id).plist"))
        try Self.writeApp(at: root + "/Applications/Resetter.app", bundleID: id, name: "Resetter")

        running = FakeRunningApps(running: bundleIDs, ignoresQuit: ignoresQuit)
        model = AppModel(database: try AppDatabase.inMemory())
        let removal = model.appRemoval
        removal.preferences = MemoryPreferences()
        removal.makeEventSource = { FakeFolderEvents() }
        removal.environment = PathEnvironment(home: root + "/home", userRoot: root, userDirectory: root + "/0",
                                              userTemporary: root + "/T", userCache: root + "/C")
        removal.caskrooms = []
        removal.runningApps = running
        removal.notifier = notifier
        removal.launchAgents = LaunchAgents(runner: launchctl, userID: 501)
        removal.systemFolders = system
        removal.receiptRunner = pkgutil
        removal.administrator = nil
        removal.userID = 501
        // Startup Items, which a cleanup tells, looks only here too.
        let startup = model.startupItems
        startup.folders = LaunchItemFinder.Folders(userAgents: root + "/home/Library/LaunchAgents",
                                                   allUsersAgents: system.launchAgents, daemons: system.launchDaemons)
        startup.runner = launchctl
        startup.userID = 501
        startup.administrator = nil
        removal.appDirectory = { NoApps() }
        removal.trashFolder = root + "/Trash"
        removal.quitTimeout = .milliseconds(300)
        removal.forceQuitTimeout = .milliseconds(300)
        model.loadApps(using: AppInventory(folders: [root + "/Applications"], systemFolders: [], search: nil,
                                           systemRoots: [root + "/System"], volumesFolder: root + "/Volumes"))
        let model = model
        try await waitUntil { model.appsPhase == .finished }
    }

    static func writeApp(at path: String, bundleID: String, name: String) throws {
        try FileManager.default.createDirectory(atPath: path + "/Contents/MacOS", withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": bundleID, "CFBundleName": name],
                                           format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: path + "/Contents/Info.plist"))
    }

    /// Selects Resetter and waits for its files.
    func selectApp() async throws {
        model.selectedAppPath = app
        let model = model
        try await waitUntil { model.appFilesPhase == .finished && !model.appFiles.isEmpty }
    }

    var staged: Set<String> {
        Set(model.tray.items(from: .apps).map { $0.finding.path.replacingOccurrences(of: root + "/", with: "") })
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: root)
    }
}

@Suite("Resetting and uninstalling an app", .serialized)
@MainActor
struct AppStagingTests {
    @Test("A reset stages only settings, caches, saved windows, website data, logs and temporary files")
    func reset() async throws {
        let mac = try await AppsMac()
        defer { mac.remove() }
        try await mac.selectApp()
        let id = AppsMac.bundleID

        mac.model.resetSelectedApp()

        #expect(mac.staged == [
            "home/Library/Preferences/\(id).plist",
            "home/Library/Caches/\(id)", "C/\(id)",
            "home/Library/Saved Application State/\(id).savedState",
            "home/Library/HTTPStorages/\(id)", "home/Library/WebKit/\(id)", "home/Library/Cookies/\(id).binarycookies",
            "home/Library/Logs/\(id)",
            "T/\(id)",
        ])
        // Never the app, its data, its sandbox, its scripts or what starts it.
        for kept in ["Applications/Resetter.app", "home/Library/Application Support/\(id)", "home/Library/Containers/\(id)",
                     "home/Library/Application Scripts/\(id)", "home/Library/LaunchAgents/\(id).plist"] {
            #expect(!mac.staged.contains(kept), "\(kept)")
        }
        #expect(mac.model.isReviewingTray)
        // Every item is skipped while the app runs.
        #expect(mac.model.tray.items(from: .apps).allSatisfy { $0.finding.constraints.contains(.requiresQuit(bundleID: id)) })
    }

    @Test("Uninstalling stages the app and what's certainly its own, its sandbox apart")
    func uninstall() async throws {
        let mac = try await AppsMac()
        defer { mac.remove() }
        try await mac.selectApp()

        mac.model.uninstallSelectedApp()

        #expect(mac.staged.contains("Applications/Resetter.app"))
        #expect(mac.staged.contains("home/Library/Application Support/\(AppsMac.bundleID)"))
        #expect(mac.staged.contains("home/Library/LaunchAgents/\(AppsMac.bundleID).plist"))
        #expect(!mac.staged.contains("home/Library/Containers/\(AppsMac.bundleID)"))
    }

    @Test("A running app is asked to quit first, and nothing is staged until it has")
    func quitsFirst() async throws {
        let mac = try await AppsMac(running: [AppsMac.bundleID])
        defer { mac.remove() }
        try await mac.selectApp()

        mac.model.uninstallSelectedApp()
        let question = try #require(mac.model.appRemoval.quitQuestion)
        #expect(!question.isForcing && question.bundleIDs == [AppsMac.bundleID])
        #expect(question.title == "Quit Resetter?")
        #expect(mac.model.tray.isEmpty)

        mac.model.confirmQuit()
        let model = mac.model
        try await waitUntil { !model.tray.isEmpty }
        #expect(mac.running.asked == [AppsMac.bundleID])
        #expect(mac.running.forced.isEmpty)
        #expect(mac.staged.contains("Applications/Resetter.app"))
    }

    @Test("An app that won't quit is forced only after asking, and Cancel quits and stages nothing")
    func forceOnlyAfterAsking() async throws {
        let mac = try await AppsMac(running: [AppsMac.bundleID], ignoresQuit: [AppsMac.bundleID])
        defer { mac.remove() }
        try await mac.selectApp()
        let model = mac.model

        model.resetSelectedApp()
        model.confirmQuit()
        try await waitUntil { model.appRemoval.quitQuestion?.isForcing == true }
        #expect(mac.running.forced.isEmpty)
        #expect(model.tray.isEmpty)
        #expect(model.appRemoval.quitQuestion?.message.contains("Anything not saved in Resetter is lost") == true)

        model.cancelQuit()
        #expect(model.tray.isEmpty && mac.running.forced.isEmpty)

        model.resetSelectedApp()
        model.confirmQuit()
        try await waitUntil { model.appRemoval.quitQuestion?.isForcing == true }
        model.confirmQuit()
        try await waitUntil { !model.tray.isEmpty }
        #expect(mac.running.forced == [AppsMac.bundleID])
        #expect(!mac.staged.contains("Applications/Resetter.app"))
    }

    @Test("An app dropped on Applications opens, wherever it is")
    func drop() async throws {
        let mac = try await AppsMac()
        defer { mac.remove() }
        let dropped = mac.root + "/Downloads/Dropped.app"
        try AppsMac.writeApp(at: dropped, bundleID: "com.example.raker-test.dropped", name: "Dropped")
        mac.model.appSearch = "zzz"

        #expect(!mac.model.openDroppedApps([URL(fileURLWithPath: mac.root + "/Trash")]))
        #expect(mac.model.openDroppedApps([URL(fileURLWithPath: dropped)]))

        #expect(mac.model.selection == .applications)
        #expect(mac.model.selectedApp?.bundleID == "com.example.raker-test.dropped")
        #expect(mac.model.visibleApps.contains { $0.path == dropped })
        #expect(mac.model.appSearch.isEmpty)
    }

    @Test("After a cleanup, the agents it removed are unloaded and an App Management refusal is explained")
    func afterCleanup() async throws {
        let mac = try await AppsMac()
        defer { mac.remove() }
        let model = mac.model
        let agent = mac.home + "/Library/LaunchAgents/\(AppsMac.bundleID).plist"
        let trashed = mac.trash + "/\(AppsMac.bundleID).plist"
        try PropertyListSerialization.data(fromPropertyList: ["Label": AppsMac.bundleID], format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: trashed))
        let size = SizeEstimate(logical: 1, allocated: 1, reclaimable: 1)
        model.lastReceipt = CleanupReceipt(id: UUID(), startedAt: .now, finishedAt: .now, items: [
            ExecutedItem(findingID: "apps:" + agent, path: agent, destination: .trash, size: size,
                         outcome: .movedToTrash(trashPath: trashed)),
            ExecutedItem(findingID: "apps:" + mac.app, path: mac.app, destination: .trash, size: size,
                         outcome: .failed(.permissionDenied)),
        ], spaceBefore: nil, spaceAfter: nil)

        SidebarArea.apps.cleaned(model, CleanedItems(model.lastReceipt!, stagedFrom: [.apps]))

        try await waitUntil { !model.appRemoval.unloadedAgents.isEmpty }
        #expect(model.appRemoval.unloadedAgents == [AppsMac.bundleID])
        #expect(mac.launchctl.commands.contains(["bootout", "gui/501/" + AppsMac.bundleID]))
        let refusal = try #require(model.appRemoval.refusal)
        #expect(refusal.kind == .appManagement && refusal.appNames == ["Resetter"])
        #expect(refusal.settingsURL?.absoluteString == "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles")
        model.appRemoval.dismissRefusal()
        #expect(model.appRemoval.refusal == nil)

        // An app in a folder the person can't change needs an administrator instead.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: mac.root + "/Applications")
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mac.root + "/Applications") }
        SidebarArea.apps.cleaned(model, CleanedItems(model.lastReceipt!, stagedFrom: [.apps]))
        #expect(model.appRemoval.refusal?.kind == .needsAdministrator)
        #expect(model.appRemoval.refusal?.settingsURL == nil)
    }

    @Test("An app moved to the Trash offers its leftovers, and the notification opens them")
    func trashWatcher() async throws {
        let mac = try await AppsMac()
        defer { mac.remove() }
        let model = mac.model
        let events = FakeFolderEvents()
        model.appRemoval.makeEventSource = { events }
        SidebarArea.apps.launched(model)
        #expect(events.watched == mac.trash)

        // Moved to the Trash by Finder: its bundle is there, its files are still in the Library.
        let trashed = mac.trash + "/Resetter.app"
        try FileManager.default.moveItem(atPath: mac.app, toPath: trashed)
        events.send([FolderEvent(path: trashed, flags: [.renamed, .isDirectory])])
        try await waitUntil { mac.notifier.notifications.count == 1 }
        let route = try #require(model.appRemoval.offered.first)
        #expect(mac.notifier.notifications.first?.name == "Resetter")
        #expect(route == .leftovers(appName: "Resetter", bundleID: AppsMac.bundleID, trashedPath: trashed))
        #expect(NotificationRoute(userInfo: route.userInfo) == route)

        model.open(route)
        #expect(model.selection == .leftovers)
        try await waitUntil { model.leftovers.contains { $0.bundleID == AppsMac.bundleID } }
        let group = try #require(model.leftovers.first)
        #expect(group.bundleID == AppsMac.bundleID && group.appName == "Resetter")
        let paths = Set(group.files.map(\.path))
        #expect(paths.contains(mac.home + "/Library/Caches/\(AppsMac.bundleID)"))
        #expect(!paths.contains { $0.hasPrefix(mac.trash) })
        // The leftovers Raker is certain of can be staged at once, to the Trash.
        model.stageCertainLeftovers()
        #expect(model.tray.items(from: .leftovers).contains { $0.finding.path == mac.home + "/Library/Caches/\(AppsMac.bundleID)" })
    }

    @Test("What the app installed for every user is listed but never chosen; checking it stages it for the administrator")
    func forAllUsers() async throws {
        let mac = try await AppsMac()
        defer { mac.remove() }
        let id = AppsMac.bundleID
        let daemon = mac.system.launchDaemons + "/\(id).plist"
        try PropertyListSerialization.data(fromPropertyList: ["Label": id, "Program": mac.system.privilegedHelperTools + "/\(id)"],
                                           format: .xml, options: 0).write(to: URL(fileURLWithPath: daemon))
        let helper = mac.system.privilegedHelperTools + "/\(id)"
        try Data([0xCF, 0xFA, 0xED, 0xFE]).write(to: URL(fileURLWithPath: helper))
        try await mac.selectApp()
        let listed = mac.model.appFiles.filter(\.isForAllUsers)
        #expect(Set(listed.map(\.path)) == [daemon, helper])
        #expect(listed.allSatisfy { !$0.isPreselected })

        mac.model.uninstallSelectedApp()
        #expect(!mac.staged.contains { $0.hasPrefix("Library/") })
        // The person checks the daemon: it goes in the Tray, with what it names to check again.
        mac.model.appsSelection.insert("apps:" + daemon)
        let staged = try #require(mac.model.tray.items(from: .apps).first { $0.finding.path == daemon })
        #expect(staged.finding.witnessValues(LaunchItem.witnessEvidence) == [id, helper])
    }

    @Test("Package receipts are listed unchecked and forgotten only after asking, exactly the ones asked about, once")
    func receipts() async throws {
        let mac = try await AppsMac()
        defer { mac.remove() }
        mac.pkgutil.answer(["--file-info", mac.app], "volume: /\npath: \(mac.app)\n\npkgid: com.example.raker-test.resetter.pkg\npkg-version: 1.0\n")
        mac.pkgutil.answer(["--pkgs"], "com.apple.pkg.Core\ncom.example.raker-test.resetter.pkg\ncom.example.raker-test.resetter.extras\n")
        try await mac.selectApp()
        let removal = mac.model.appRemoval
        try await waitUntil { removal.receipts.count == 2 }
        #expect(removal.receipts.map(\.id) == ["com.example.raker-test.resetter.pkg", "com.example.raker-test.resetter.extras"])
        #expect(removal.chosenReceipts.isEmpty)
        // Uninstalling chooses none of them.
        mac.model.uninstallSelectedApp()
        #expect(removal.chosenReceipts.isEmpty)

        // Nothing checked: nothing to ask about.
        removal.askToForgetReceipts(of: "Resetter")
        #expect(removal.receiptQuestion == nil)

        removal.chosenReceipts = ["com.example.raker-test.resetter.pkg"]
        removal.askToForgetReceipts(of: "Resetter")
        let first = try #require(removal.receiptQuestion)
        #expect(first.packageIDs == ["com.example.raker-test.resetter.pkg"])
        #expect(first.title == "Forget the package receipt of Resetter?")
        removal.cancelForgettingReceipts()
        #expect(await removal.forgetReceipts(first) == false)

        // Without a way to ask for a password, the command is given instead and nothing runs.
        removal.askToForgetReceipts(of: "Resetter")
        #expect(await removal.forgetReceipts(try #require(removal.receiptQuestion)) == false)
        #expect(removal.receiptNotice?.contains("sudo raker root forget-receipt --user 501 -- com.example.raker-test.resetter.pkg") == true)

        let administrator = StandInAdministrator(answer: .ran(succeeded: true, message: ""))
        removal.administrator = administrator
        removal.askToForgetReceipts(of: "Resetter")
        let question = try #require(removal.receiptQuestion)
        #expect(await removal.forgetReceipts(question))
        #expect(administrator.runs == [["root", "forget-receipt", "--yes", "--user", "501", "--", "com.example.raker-test.resetter.pkg"]])
        #expect(removal.chosenReceipts.isEmpty)
        #expect(await removal.forgetReceipts(question) == false)
        #expect(administrator.runs.count == 1)
        // pkgutil was only asked to read.
        #expect(mac.pkgutil.commands.allSatisfy { !$0.contains("--forget") })
    }

    @Test("An app Raker's own cleanup moved to the Trash offers nothing")
    func ownCleanup() async throws {
        let mac = try await AppsMac()
        defer { mac.remove() }
        let model = mac.model
        let trashed = mac.trash + "/Resetter.app"
        try FileManager.default.moveItem(atPath: mac.app, toPath: trashed)
        model.lastReceipt = CleanupReceipt(id: UUID(), startedAt: .now, finishedAt: .now, items: [
            ExecutedItem(findingID: "apps:" + mac.app, path: mac.app, destination: .trash,
                         size: SizeEstimate(logical: 1, allocated: 1, reclaimable: 1), outcome: .movedToTrash(trashPath: trashed)),
        ], spaceBefore: nil, spaceAfter: nil)

        model.appTrashed(TrashWatcher.TrashedApp(path: trashed, bundleID: AppsMac.bundleID, name: "Resetter"))
        model.appRemoval.watchesTrash = false
        model.appTrashed(TrashWatcher.TrashedApp(path: mac.trash + "/Other.app", bundleID: "com.example.other", name: "Other"))

        try await Task.sleep(for: .milliseconds(200))
        #expect(model.appRemoval.offered.isEmpty)
        #expect(mac.notifier.notifications.isEmpty)
    }
}
