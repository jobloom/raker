import CleanEngine
import Darwin
import FileSystemKit
import Foundation
import Observation
import Persistence
import RakerFoundation
import RakerModel
import SafetyPolicy

/// Putting back what a cleanup moved to the Trash, from its receipt or from History.
///
/// Each item goes back where it was. When something else has taken its place, the person is
/// asked, one item at a time, for another name in that folder or for another folder (`question`),
/// and can leave it in the Trash instead. Nothing is ever put back over anything: `Restorer`
/// moves an item with one rename that fails rather than replace what's there, so a name that's
/// taken too just asks again.
///
/// What a root removal moved out of the system's folders stays root's in the Trash, and its folder
/// may not let the person in either, so those items go back through `raker root restore`, after
/// one administrator password prompt for all of them, and only to where they were.
@MainActor
@Observable
public final class PutBackModel {
    /// Where to put back an item whose place is taken.
    public struct Question: Identifiable, Sendable, Equatable {
        /// New for each question, also when the same item is asked about again.
        public let id = UUID()
        public let item: ExecutedItem
        /// The folder it would go to: the one it was in, or one the person chose.
        public let folder: String
        public let isOriginalFolder: Bool
        /// Why the last answer didn't work, such as a name that's taken there too.
        public let problem: String?
        /// Items still to ask about after this one.
        public let remaining: Int

        /// The item's own name, where it was.
        public var originalName: String { Paths.lastComponent(item.path) }
    }

    /// What putting back a cleanup did, once every question is answered.
    public struct Summary: Sendable, Equatable {
        public var restored = 0
        /// Of those, put back under another name or in another folder.
        public var restoredElsewhere = 0
        /// Left in the Trash because the person chose to.
        public var leftInTrash = 0
        public var cleanupRunning = 0
        public var notInTrash = 0
        public var trashBusy = 0
        public var failed = 0
        /// Left in the Trash: they go back into system folders, which takes an administrator's
        /// password, and the prompt was cancelled.
        public var administratorCancelled = 0
        /// Left in the Trash: they go back into system folders, and this copy of Raker can't ask
        /// for an administrator's password.
        public var administratorUnavailable = 0
        /// Left in the Trash: something else is where they were in a system folder. Root puts an
        /// item back only where it was, never over anything.
        public var systemPlaceTaken = 0
        /// Root ran, but didn't put them back.
        public var systemFailed = 0

        /// What the person reads afterwards.
        public var message: String {
            var parts = ["\(restored.formatted()) item\(restored == 1 ? "" : "s") put back"
                + (restoredElsewhere > 0 ? ", \(restoredElsewhere.formatted()) of them under another name or in another folder." : ".")]
            if leftInTrash > 0 { parts.append("\(leftInTrash.formatted()) left in the Trash, as you chose.") }
            if cleanupRunning > 0 { parts.append("\(cleanupRunning.formatted()) left in the Trash because the cleanup is still running.") }
            if notInTrash > 0 { parts.append("\(notInTrash.formatted()) no longer in the Trash.") }
            if trashBusy > 0 { parts.append("\(trashBusy.formatted()) left in the Trash while Raker empties it.") }
            if failed > 0 { parts.append("\(failed.formatted()) couldn’t be restored. Check access in Settings.") }
            if administratorCancelled > 0 {
                parts.append("\(administratorCancelled.formatted()) left in the Trash: putting them back into system folders "
                    + "takes an administrator’s password, and the prompt was cancelled.")
            }
            if administratorUnavailable > 0 {
                parts.append("\(administratorUnavailable.formatted()) left in the Trash: they go back into system folders, which "
                    + "this copy of Raker can’t ask an administrator for. `sudo raker root restore` puts them back.")
            }
            if systemPlaceTaken > 0 {
                parts.append("\(systemPlaceTaken.formatted()) left in the Trash: something else is where "
                    + "\(systemPlaceTaken == 1 ? "it was" : "they were") in a system folder, and Raker never replaces anything.")
            }
            if systemFailed > 0 {
                parts.append("\(systemFailed.formatted()) couldn’t be put back into system folders; "
                    + "`sudo raker root restore` says why.")
            }
            return parts.joined(separator: " ")
        }

        mutating func count(_ outcome: Restorer.Outcome) {
            switch outcome {
            case .restored: restored += 1
            case .cleanupRunning: cleanupRunning += 1
            case .notInTrash, .notRestorable: notInTrash += 1
            case .trashBusy: trashBusy += 1
            case .failed, .originalLocationTaken, .destinationTaken, .destinationUnavailable, .otherVolume, .invalidName: failed += 1
            }
        }
    }

    /// The question waiting for an answer, or nil.
    public private(set) var question: Question?
    /// The name the item goes back under: the question starts it as a free one.
    public var name = ""
    /// Putting back a cleanup, from the first move until the last question is answered.
    public private(set) var isRunning = false
    /// Moving an item now: the question's buttons wait.
    public private(set) var isWorking = false
    /// What the last cleanup's putting back did.
    public private(set) var lastSummary: Summary?
    /// How many of a receipt's items go back into system folders through an administrator, by the
    /// receipt's ID, as last worked out (`countItemsForAdministrator(in:)`).
    public private(set) var administratorItems: [UUID: Int] = [:]

    /// Called with what was done once every question is answered.
    @ObservationIgnored var onFinish: (@MainActor (Summary) -> Void)?
    private let restorer: Restorer
    @ObservationIgnored private let journal: JournalStore?
    @ObservationIgnored private let administrator: (any RootCommandRunning)?
    @ObservationIgnored private let personUID: uid_t
    @ObservationIgnored private let rootFileSystem: RootFileSystem
    @ObservationIgnored private var receipt: CleanupReceipt?
    @ObservationIgnored private var queue: [ExecutedItem] = []
    @ObservationIgnored private var summary = Summary()

    /// - Parameters:
    ///   - administrator: Runs `raker root restore` as root after macOS asks for a password; nil
    ///     when the app has no CLI inside, as when it runs from the build folder.
    ///   - rootFileSystem: The disk root operations act on; tests lay one out in a folder.
    public init(journal: JournalStore?, administrator: (any RootCommandRunning)? = AdministratorPrompt.forThisApp(),
                personUID: uid_t = getuid(), rootFileSystem: RootFileSystem = .system) {
        restorer = Restorer(journal: journal)
        self.journal = journal
        self.administrator = administrator
        self.personUID = personUID
        self.rootFileSystem = rootFileSystem
    }

    /// Puts back every item of a cleanup that's still in the Trash, to where it was, then asks
    /// about each one whose place is taken. Nothing goes back while the cleanup is running. Items
    /// a root removal moved out of system folders go back through an administrator, after the
    /// person's own, in one job.
    public func start(_ receipt: CleanupReceipt) async {
        guard !isRunning else { return }
        isRunning = true
        self.receipt = receipt
        summary = Summary()
        queue = []
        let restorer = restorer
        let personUID = personUID
        let fileSystem = rootFileSystem
        let (outcomes, forAdministrator) = await Task.detached(priority: .userInitiated) {
            () -> ([UUID: Restorer.Outcome], [ExecutedItem]) in
            var outcomes: [UUID: Restorer.Outcome] = [:]
            var forAdministrator: [ExecutedItem] = []
            for item in receipt.items where item.isRestorable {
                if receipt.state != .running, Self.goesBackThroughAdministrator(item, personUID: personUID, fileSystem: fileSystem) {
                    forAdministrator.append(item)
                } else {
                    outcomes[item.id] = restorer.restore(item, of: receipt)
                }
            }
            return (outcomes, forAdministrator)
        }.value
        for item in receipt.items {
            guard let outcome = outcomes[item.id] else { continue }
            if outcome == .originalLocationTaken {
                queue.append(item)
            } else {
                summary.count(outcome)
            }
        }
        if !forAdministrator.isEmpty {
            await putBackThroughAdministrator(forAdministrator, of: receipt)
        }
        await askNext()
    }

    // MARK: Through an administrator

    /// Whether only root can put the item back: a root removal moved it out of a folder root
    /// operations take from, and it stays root's in the Trash, or that folder doesn't let the person
    /// in. An item that isn't in the Trash any more is for the person's put back to report.
    nonisolated static func goesBackThroughAdministrator(_ item: ExecutedItem, personUID: uid_t, fileSystem: RootFileSystem) -> Bool {
        guard item.isRestorable, case .movedToTrash(let trashPath) = item.outcome,
              let rootPath = fileSystem.rootPath(item.path),
              case .success = SafetyPolicy.rootTarget(rootPath, inAny: SafetyPolicy.RootScope.removal)
        else { return false }
        var inTrash = stat()
        guard lstat(trashPath, &inTrash) == 0 else { return false }
        if inTrash.st_uid != personUID { return true }
        var folder = stat()
        guard lstat((item.path as NSString).deletingLastPathComponent, &folder) == 0 else { return false }
        return folder.st_uid != personUID && folder.st_mode & S_IWOTH == 0
    }

    /// The arguments after `raker` for putting a cleanup's items back as root.
    nonisolated static func rootRestoreArguments(personUID: uid_t, cleanupID: UUID) -> [String] {
        ["root", "restore", "--yes", "--user", String(personUID), cleanupID.uuidString]
    }

    /// Works out how many of the receipt's items go back through an administrator, for the receipt
    /// to say so before Put Back asks.
    public func countItemsForAdministrator(in receipt: CleanupReceipt) async {
        let personUID = personUID
        let fileSystem = rootFileSystem
        let count = await Task.detached(priority: .utility) {
            receipt.items.filter { Self.goesBackThroughAdministrator($0, personUID: personUID, fileSystem: fileSystem) }.count
        }.value
        administratorItems[receipt.id] = count
    }

    /// Puts items back into system folders with one `raker root restore`, through macOS's
    /// administrator prompt, then reads from the journal what it put back. Root puts an item back
    /// only where it was: one whose place is taken stays in the Trash, and no prompt is shown when
    /// none could go.
    private func putBackThroughAdministrator(_ items: [ExecutedItem], of receipt: CleanupReceipt) async {
        let ready = await Task.detached(priority: .userInitiated) {
            items.filter { item in
                var info = stat()
                return lstat(item.path, &info) != 0 && errno == ENOENT
            }
        }.value
        summary.systemPlaceTaken += items.count - ready.count
        guard !ready.isEmpty else { return }
        guard let administrator else {
            summary.administratorUnavailable += ready.count
            return
        }
        let arguments = Self.rootRestoreArguments(personUID: personUID, cleanupID: receipt.id)
        let count = ready.count
        let prompt = "Raker needs an administrator’s password to put back \(count) item\(count == 1 ? "" : "s") into system folders."
        let (run, _) = await Task.detached(priority: .userInitiated) { administrator.runCommand(arguments, prompt: prompt) }.value
        switch run {
        case .cancelled:
            summary.administratorCancelled += count
        case .unavailable:
            summary.administratorUnavailable += count
        case .ran:
            // What root put back, it recorded in the journal.
            let saved = (try? journal?.receipt(id: receipt.id)) ?? nil
            for item in ready {
                if saved?.items.first(where: { $0.id == item.id })?.restoredAt != nil {
                    summary.restored += 1
                } else {
                    summary.systemFailed += 1
                }
            }
        }
    }

    /// Puts the item asked about back under `name`, in the question's folder. A name that's
    /// taken there, or isn't one a file can have, asks again.
    public func putBack() async {
        guard let question, let receipt, !isWorking else { return }
        let chosen = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let destination: Restorer.Destination = question.isOriginalFolder
            ? .originalFolder(name: chosen) : .folder(question.folder, name: chosen)
        isWorking = true
        let restorer = restorer
        let item = question.item
        let outcome = await Task.detached(priority: .userInitiated) {
            restorer.restore(item, of: receipt, to: destination)
        }.value
        isWorking = false
        switch outcome {
        case .restored:
            summary.restored += 1
            if chosen != question.originalName || !question.isOriginalFolder { summary.restoredElsewhere += 1 }
            await askNext()
        case .destinationTaken, .originalLocationTaken:
            await ask(item, in: question.folder, isOriginalFolder: question.isOriginalFolder,
                      problem: "Something already has the name “\(chosen)” there, and Raker never replaces anything. Try another name.")
        case .invalidName:
            await ask(item, in: question.folder, isOriginalFolder: question.isOriginalFolder, keepingName: chosen,
                      problem: "A file can't have that name. Names can't be empty or contain a slash.")
        case .destinationUnavailable:
            await ask(item, in: question.folder, isOriginalFolder: question.isOriginalFolder, keepingName: chosen,
                      problem: question.isOriginalFolder
                          ? "The folder it was in can't be reached any more, or the way to it goes through a link. Choose another folder."
                          : "That folder isn't there any more, or the way to it goes through a link. Choose another folder.")
        case .otherVolume:
            await ask(item, in: question.folder, isOriginalFolder: question.isOriginalFolder, keepingName: chosen,
                      problem: "That folder is on another disk than the Trash holding the item: items are moved back, never copied. Choose a folder on the same disk.")
        case .notInTrash, .notRestorable, .trashBusy, .cleanupRunning, .failed:
            summary.count(outcome)
            await askNext()
        }
    }

    /// Asks about the item again with another folder, which the person chose: the name starts as
    /// the first free one there. Nothing moves until they put it back.
    public func choose(folder: String) async {
        guard let question, !isWorking else { return }
        let resolved = (try? FileStatus.resolvedPath(folder)) ?? folder
        await ask(question.item, in: resolved, isOriginalFolder: false, problem: nil)
    }

    /// Leaves the item asked about in the Trash.
    public func leave() async {
        guard question != nil, !isWorking else { return }
        summary.leftInTrash += 1
        await askNext()
    }

    /// Leaves the item asked about, and every one still to ask about, in the Trash.
    public func leaveAll() {
        guard question != nil, !isWorking else { return }
        summary.leftInTrash += 1 + queue.count
        queue = []
        finish()
    }

    private func askNext() async {
        guard !queue.isEmpty else {
            finish()
            return
        }
        let item = queue.removeFirst()
        await ask(item, in: (item.path as NSString).deletingLastPathComponent, isOriginalFolder: true, problem: nil)
    }

    /// Shows the question for `item` in `folder`, starting the name as the first free one
    /// there, or as `keepingName`.
    private func ask(_ item: ExecutedItem, in folder: String, isOriginalFolder: Bool, keepingName: String? = nil, problem: String?) async {
        let suggestion: String?
        if let keepingName {
            suggestion = keepingName
        } else {
            let target = isOriginalFolder ? nil : folder
            suggestion = await Task.detached(priority: .userInitiated) { Restorer.suggestedName(for: item, inFolder: target) }.value
        }
        name = suggestion ?? Paths.lastComponent(item.path)
        question = Question(item: item, folder: folder, isOriginalFolder: isOriginalFolder, problem: problem, remaining: queue.count)
    }

    private func finish() {
        question = nil
        receipt = nil
        isRunning = false
        lastSummary = summary
        onFinish?(summary)
    }
}
