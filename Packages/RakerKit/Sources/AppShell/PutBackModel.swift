import CleanEngine
import FileSystemKit
import Foundation
import Observation
import Persistence
import RakerFoundation
import RakerModel

/// Putting back what a cleanup moved to the Trash, from its receipt or from History.
///
/// Each item goes back where it was. When something else has taken its place, the person is
/// asked, one item at a time, for another name in that folder or for another folder (`question`),
/// and can leave it in the Trash instead. Nothing is ever put back over anything: `Restorer`
/// moves an item with one rename that fails rather than replace what's there, so a name that's
/// taken too just asks again.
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

        /// What the person reads afterwards.
        public var message: String {
            var parts = ["\(restored.formatted()) item\(restored == 1 ? "" : "s") put back"
                + (restoredElsewhere > 0 ? ", \(restoredElsewhere.formatted()) of them under another name or in another folder." : ".")]
            if leftInTrash > 0 { parts.append("\(leftInTrash.formatted()) left in the Trash, as you chose.") }
            if cleanupRunning > 0 { parts.append("\(cleanupRunning.formatted()) left in the Trash because the cleanup is still running.") }
            if notInTrash > 0 { parts.append("\(notInTrash.formatted()) no longer in the Trash.") }
            if trashBusy > 0 { parts.append("\(trashBusy.formatted()) left in the Trash while Raker empties it.") }
            if failed > 0 { parts.append("\(failed.formatted()) couldn’t be restored. Check access in Settings.") }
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

    /// Called with what was done once every question is answered.
    @ObservationIgnored var onFinish: (@MainActor (Summary) -> Void)?
    private let restorer: Restorer
    @ObservationIgnored private var receipt: CleanupReceipt?
    @ObservationIgnored private var queue: [ExecutedItem] = []
    @ObservationIgnored private var summary = Summary()

    public init(journal: JournalStore?) {
        restorer = Restorer(journal: journal)
    }

    /// Puts back every item of a cleanup that's still in the Trash, to where it was, then asks
    /// about each one whose place is taken. Nothing goes back while the cleanup is running.
    public func start(_ receipt: CleanupReceipt) async {
        guard !isRunning else { return }
        isRunning = true
        self.receipt = receipt
        summary = Summary()
        queue = []
        let restorer = restorer
        let outcomes = await Task.detached(priority: .userInitiated) { restorer.restoreAll(in: receipt) }.value
        for item in receipt.items {
            guard let outcome = outcomes[item.id] else { continue }
            if outcome == .originalLocationTaken {
                queue.append(item)
            } else {
                summary.count(outcome)
            }
        }
        await askNext()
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
