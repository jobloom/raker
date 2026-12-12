import AppCatalog
import AppKit
import CleanEngine
import Darwin
import FileSystemKit
import Foundation
import Observation
import RakerModel

/// Apps › Startup Items: what launchd starts at login, at startup or when something asks for it
/// (`LaunchItemFinder`), with whether each is running, the app it belongs to, its program and who
/// signed it.
///
/// Listing only reads. Nothing is ever chosen for the person. A property list goes in the Tray only
/// when they check it, and cleaning moves it to the Trash and stops its job: their own agents as
/// them, agents for every user and daemons through root operations, after an administrator's
/// password. Stopping a job without removing it asks first and stops only the job launchd loaded
/// from the property list shown: the person's own with `launchctl bootout`, the others with
/// `raker root bootout` through macOS's administrator prompt. What apps registered with
/// ServiceManagement is turned on and off in System Settings, which the screen opens.
@MainActor
@Observable
public final class StartupItemsModel {
    /// The question asked before a job is stopped.
    public struct StopQuestion: Identifiable, Equatable {
        /// Each question is answered once, yes or no.
        public let id = UUID()
        public let item: LaunchItem

        public var title: String { "Stop \(item.title)?" }

        public var message: String {
            let until = item.place == .daemons ? "the Mac restarts" : "you next log in"
            let what = item.program.map { " It runs \($0)." } ?? ""
            let how = item.needsAdministrator
                ? " It's stopped through macOS's administrator prompt, which asks for a password."
                : ""
            return "launchd stops it now.\(what) It starts again when \(until), unless you remove it or it's switched off."
                + how
        }
    }

    /// The last listing; kept while listing again.
    public private(set) var report: LaunchItemsReport?
    public private(set) var isListing = false
    /// The job the person asked to stop, waiting for their answer.
    public private(set) var stopQuestion: StopQuestion?
    public private(set) var isStopping = false
    /// What the last stop or cleanup did, when it needs saying.
    public var notice: String?

    // What it talks to, replaced in tests.
    @ObservationIgnored var folders: LaunchItemFinder.Folders = .standard(home: NSHomeDirectory())
    @ObservationIgnored var runner: any ProcessRunning = ProcessRunner()
    @ObservationIgnored var userID: uid_t = getuid()
    @ObservationIgnored var signatures: any CodeSignatureReading = CodeSignatures()
    /// Runs `raker root bootout` through macOS's administrator prompt; nil when this copy of Raker
    /// can't ask for one, as when it's run from the build folder.
    @ObservationIgnored var administrator: (any RootCommandRunning)? = AdministratorPrompt.forThisApp()

    /// Ignores a listing since replaced.
    @ObservationIgnored private var generation = 0
    /// Questions already answered, yes or no: none is acted on twice.
    @ObservationIgnored private var answered: Set<UUID> = []

    public init() {}

    /// The person's agents in their session.
    var agents: LaunchAgents { LaunchAgents(runner: runner, userID: userID) }

    /// Lists the items again. Reads only.
    /// - Parameter apps: The installed apps, to tell which each item belongs to; read from the
    ///   Applications folders, without asking Spotlight, when not given.
    public func refresh(apps: [AppBundleInfo]? = nil) async {
        generation += 1
        let current = generation
        isListing = true
        let (folders, runner, userID, signatures) = (folders, runner, userID, signatures)
        let found = await Task.detached(priority: .userInitiated) {
            LaunchItemFinder(folders: folders, runner: runner, userID: userID, apps: apps ?? AppInventory(search: nil).apps(),
                             signatures: signatures).find()
        }.value
        guard generation == current else { return }
        isListing = false
        report = found
    }

    /// The items that can be staged, as findings: never chosen for anyone.
    var findings: [Finding] {
        report?.items.compactMap { $0.finding() } ?? []
    }

    // MARK: Stopping a job

    /// Asks before the job is stopped.
    public func askToStop(_ item: LaunchItem) {
        guard item.canStop else { return }
        notice = nil
        stopQuestion = StopQuestion(item: item)
    }

    /// Whether the question is showing, as a binding for a dialog. Closing only hides it: the
    /// dialog's own buttons answer.
    public var isAskingToStop: Bool {
        get { stopQuestion != nil }
        set { if !newValue { stopQuestion = nil } }
    }

    /// Answers no: nothing is stopped, and the question can't be answered yes afterwards.
    public func cancelStop() {
        if let stopQuestion { answered.insert(stopQuestion.id) }
        stopQuestion = nil
    }

    /// The person said Stop to `question`, once: the job launchd loaded from the property list shown
    /// is stopped, theirs with launchctl, the others through root operations; then the list is read
    /// again. A question answered before does nothing.
    public func confirmStop(_ question: StopQuestion) async {
        if stopQuestion?.id == question.id { stopQuestion = nil }
        guard answered.insert(question.id).inserted, !isStopping else { return }
        let item = question.item
        guard item.canStop, let label = item.label, let plist = item.path else { return }
        isStopping = true
        defer { isStopping = false }
        switch item.place {
        case .userAgents:
            let agents = agents
            let result = await Task.detached(priority: .userInitiated) { agents.unload(label, loadedFrom: plist) }.value
            notice = switch result {
            case .unloaded: "Stopped \(label). It starts again at your next login unless you remove it."
            case .notLoaded: "\(label) wasn't running, so nothing was stopped."
            case .failed(let why): "\(label) wasn't stopped: \(why)."
            }
        case .allUsersAgents, .daemons:
            guard let administrator else {
                notice = "This copy of Raker can't ask for an administrator's password, so \(label) wasn't stopped. In Terminal: "
                    + RootJob.commandLine(["sudo", "raker"] + Self.bootoutArguments(label: label, plist: plist, userID: userID)
                        .filter { $0 != "--yes" })
                return
            }
            let arguments = Self.bootoutArguments(label: label, plist: plist, userID: userID)
            let prompt = "Raker needs an administrator’s password to stop \(label)."
            let (run, output) = await Task.detached(priority: .userInitiated) { administrator.runCommand(arguments, prompt: prompt) }.value
            notice = switch run {
            case .ran(succeeded: true, _): "Stopped \(label)." + (output.isEmpty ? "" : " " + Self.lastLine(output))
            case .ran(succeeded: false, let message): "\(label) wasn't stopped: " + Self.lastLine(output.isEmpty ? message : output)
            case .cancelled: "Cancelled: \(label) wasn't stopped."
            case .unavailable(let why): "\(label) wasn't stopped: \(why)"
            }
        case .registeredByApps, .elsewhere:
            return
        }
        await refresh()
    }

    /// `raker root bootout`'s arguments, one each: only the job launchd loaded from `plist`.
    nonisolated static func bootoutArguments(label: String, plist: String, userID: uid_t) -> [String] {
        ["root", "bootout", "--yes", "--user", String(userID), "--plist", plist, "--", label]
    }

    private nonisolated static func lastLine(_ text: String) -> String {
        text.split(separator: "\n").last.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? text
    }

    // MARK: After a cleanup

    /// Stops the person's agents whose property lists the cleanup moved to the Trash from Startup
    /// Items, each only if launchd loaded it from where the file was, then lists again. Daemons and
    /// agents for every user were stopped by root operations as they went.
    func cleaned(_ receipt: CleanupReceipt) async {
        let folder = folders.userAgents + "/"
        let moved = receipt.items.compactMap { item -> (original: String, trashed: String)? in
            guard item.findingID.hasPrefix(LaunchItem.findingID("")), item.path.hasPrefix(folder),
                  case .movedToTrash(let trashed) = item.outcome
            else { return nil }
            return (item.path, trashed)
        }
        if !moved.isEmpty {
            let agents = agents
            let stopped = await Task.detached(priority: .userInitiated) {
                moved.compactMap { plist -> String? in
                    guard let label = LaunchAgents.label(ofAgentAt: plist.trashed) else { return nil }
                    return agents.unload(label, loadedFrom: plist.original) == .unloaded ? label : nil
                }
            }.value
            if !stopped.isEmpty {
                notice = "Stopped \(stopped.formatted(.list(type: .and))) as \(stopped.count == 1 ? "its property list" : "their property lists") went to the Trash."
            }
        }
        await refresh()
    }

    // MARK: System Settings

    /// Opens System Settings › General › Login Items, where what apps registered is turned on and off.
    public func openLoginItemsSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }
}
