import CleanEngine
import FileSystemKit
import Foundation
import Observation
import Persistence
import RakerFoundation
import RakerModel

/// Clean › Trash, the receipt's Empty Trash and the menu bar's Trash row: every Trash on this
/// Mac with its size, emptying one for good once the person confirms, and Mail's Trash as
/// information.
///
/// Emptying can't be undone, so every way to it asks first. `ask` lists the Trash again and
/// holds that listing as the question (`request`), which names the count and the size and says
/// the deletion is permanent. Only `start`, given the question the person said yes to, deletes
/// anything, and only what that listing holds (`TrashEmptier`): anything put in the Trash after
/// it stays. Each question can be answered once. Nothing here ever empties on its own, and
/// Mail's Trash is only measured.
@MainActor
@Observable
public final class TrashModel {
    /// One Trash, as last listed.
    public struct Row: Identifiable, Sendable {
        public let location: TrashLocation
        /// What it held; nil when it couldn't be listed.
        public let listing: TrashListing?
        /// Why it couldn't be listed.
        public let problem: TrashListingError?

        public var id: String { location.id }
        /// Items at the top of the Trash.
        public var itemCount: Int { listing?.items.count ?? 0 }
        public var bytes: UInt64 { listing?.size.allocated ?? 0 }
    }

    /// Where the person asked to empty a Trash, so the question and its answer show there.
    public enum Origin: Hashable, Sendable {
        case trashScreen
        case menuBar
        /// The receipt of this cleanup.
        case receipt(UUID)
    }

    /// The question asked before emptying, with what the Trashes held when they were listed
    /// again for it. Only that is deleted.
    public struct Request: Identifiable, Sendable {
        public let id = UUID()
        public let origin: Origin
        /// The Trashes to empty, each with something in it.
        public let listings: [TrashListing]
        /// Trashes that were meant to be emptied too but couldn't be listed: they stay as they are.
        public let unreadable: [TrashLocation]
        /// Said after the count, such as how much of it a receipt's cleanup put there.
        public let context: String?

        public var itemCount: Int { listings.reduce(0) { $0 + $1.items.count } }
        public var bytes: UInt64 { listings.reduce(0) { $0 &+ $1.size.allocated } }

        public var title: String {
            guard listings.count == 1, let location = listings.first?.location else {
                return "Empty the Trash on \(listings.count) disks permanently?"
            }
            return location.kind == .home ? "Empty the Trash permanently?" : "Empty the Trash on “\(location.volumeName)” permanently?"
        }

        public var message: String {
            var lines = ["\(TrashText.items(itemCount)), \(ByteCount(bytes).formatted), will be deleted permanently. "
                + "They can't be put back, from Raker or from Finder."]
            if listings.count > 1 {
                lines.append("That's the Trash on " + TrashText.list(listings.map(\.location.volumeName)) + ".")
            }
            if let context { lines.append(context) }
            lines.append("Anything moved to the Trash after this was counted stays.")
            if !unreadable.isEmpty {
                lines.append("Raker can't read the Trash on " + TrashText.list(unreadable.map(\.volumeName))
                    + ", so it stays as it is.")
            }
            return lines.joined(separator: " ")
        }

        /// The confirming button: destructive, and the only way to it.
        public var confirmTitle: String { "Empty Trash" }
    }

    /// Something to tell the person where they asked: the Trash is empty, or couldn't be read,
    /// or emptying was refused.
    public struct Notice: Sendable, Equatable {
        public let origin: Origin
        public let text: String
    }

    /// What the last emptying did: one report per Trash, in order.
    public struct Outcome: Sendable {
        public let origin: Origin
        public let reports: [TrashEmptyingReport]
        public let finishedAt: Date

        public var deletedCount: Int { reports.reduce(0) { $0 + $1.deletedCount } }
        public var freedBytes: UInt64 { reports.reduce(0) { $0 &+ $1.freedBytes } }
    }

    /// Mail's Trash: measured, or why not.
    public enum MailState: Sendable, Equatable {
        case unknown
        /// Mail was never set up on this Mac, so it keeps no Trash.
        case notSetUp
        case measured(MailTrash.Summary)
        /// Raker needs Full Disk Access to measure Mail's data.
        case accessDenied
        case failed(String)
    }

    /// The emptying under way.
    public struct Progress: Sendable, Hashable {
        /// The Trash being emptied, and its disk's name.
        public var trashPath: String
        public var volumeName: String
        public var completed: Int
        public var total: Int
    }

    /// Every Trash, the home folder's first, as last listed.
    public private(set) var rows: [Row] = []
    public private(set) var mail: MailState = .unknown
    public private(set) var isListing = false
    /// When every Trash was last listed; nil before the first time.
    public private(set) var listedAt: Date?
    /// The question waiting for the person's answer. Clearing it is answering no.
    public var request: Request?
    public private(set) var notice: Notice?
    public private(set) var isEmptying = false
    /// Where the emptying under way was asked for.
    public private(set) var emptyingOrigin: Origin?
    public private(set) var progress: Progress?
    public private(set) var lastOutcome: Outcome?

    private let journal: (any TrashJournaling)?
    private let locations: @Sendable () -> [TrashLocation]
    /// The home folder whose Mail data is measured; nil measures none.
    private let mailHome: String?
    private let readSpace: @Sendable (String) -> VolumeSpace?
    /// Asked to list again while a listing was under way, which may have started before a change.
    @ObservationIgnored private var listsAgain = false
    /// Ignores progress from an emptying that has since finished.
    @ObservationIgnored private var emptyingGeneration = 0
    /// Questions already answered, yes or no: none is acted on twice.
    @ObservationIgnored private var answered: Set<UUID> = []

    /// - Parameters:
    ///   - journal: Where emptying is recorded, and what tells whether a cleanup is running.
    ///     Without one, emptying is refused.
    ///   - locations: The Trash folders: every one on this Mac in the app. Tests pass folders
    ///     that play them, so nothing ever reads or changes the real Trash.
    ///   - mailHome: The home folder whose Mail data is measured for Mail's Trash.
    ///   - readSpace: Reads the free space of the volume that holds a path.
    public init(
        journal: (any TrashJournaling)?,
        locations: @escaping @Sendable () -> [TrashLocation] = { TrashLocations.current() },
        mailHome: String? = NSHomeDirectory(),
        readSpace: @escaping @Sendable (String) -> VolumeSpace? = { try? VolumeInfo.space(containing: $0) }
    ) {
        self.journal = journal
        self.locations = locations
        self.mailHome = mailHome
        self.readSpace = readSpace
    }

    /// Every Trash's items and size.
    public var totalItemCount: Int { rows.reduce(0) { $0 + $1.itemCount } }
    public var totalBytes: UInt64 { rows.reduce(0) { $0 &+ $1.bytes } }
    /// Whether some Trash couldn't be read, so the totals leave it out.
    public var hasUnreadableTrash: Bool { rows.contains { $0.problem != nil } }

    /// Lists every Trash again, off the main thread, and measures Mail's Trash with it unless
    /// asked not to. Asked while a listing is under way, that listing goes again once it ends,
    /// since it may have begun before what changed.
    public func refresh(includingMail: Bool = true) async {
        guard !isListing else {
            listsAgain = true
            return
        }
        isListing = true
        defer { isListing = false }
        let locations = locations
        let home = includingMail ? mailHome : nil
        repeat {
            listsAgain = false
            let (rows, mail) = await Task.detached(priority: .userInitiated) {
                (TrashModel.list(locations()), home.map(TrashModel.measureMail(home:)))
            }.value
            self.rows = rows
            if let mail { self.mail = mail }
            listedAt = Date()
        } while listsAgain
    }

    /// Asks before emptying the Trashes `selecting` picks among every one on this Mac. They're
    /// listed again first, so the question names what they hold now, and only that is ever
    /// deleted. Nothing is deleted here: the person answers `request`.
    /// - Parameter context: Said in the question after the count.
    public func ask(
        from origin: Origin, context: (@Sendable ([TrashListing]) -> String?)? = nil,
        selecting: @escaping @Sendable (TrashLocation) -> Bool = { _ in true }
    ) async {
        guard !isEmptying else { return }
        // One question at a time: a newer one answers the one before no.
        cancel()
        notice = nil
        if lastOutcome?.origin == origin { lastOutcome = nil }
        let locations = locations
        let listed = await Task.detached(priority: .userInitiated) { TrashModel.list(locations().filter(selecting)) }.value
        merge(listed)
        let listings = listed.compactMap(\.listing).filter { !$0.items.isEmpty }
        let unreadable = listed.filter { $0.problem != nil }
        guard !listings.isEmpty else {
            if let row = unreadable.first, let problem = row.problem {
                notice = Notice(origin: origin, text: TrashText.describe(problem, volumeName: row.location.volumeName))
            } else {
                notice = Notice(origin: origin, text: listed.isEmpty ? "There's no such Trash on this Mac now." : "The Trash is empty.")
            }
            return
        }
        request = Request(origin: origin, listings: listings, unreadable: unreadable.map(\.location), context: context?(listings))
    }

    /// Asks before emptying the Trashes that hold these items, each at its path in a Trash.
    public func ask(toEmptyHolding trashPaths: [String], from origin: Origin, context: (@Sendable ([TrashListing]) -> String?)? = nil) async {
        let paths = trashPaths
        await ask(from: origin, context: context, selecting: { location in
            let folder = location.path.hasSuffix("/") ? location.path : location.path + "/"
            return paths.contains { $0.hasPrefix(folder) }
        })
    }

    /// Answers no: nothing is deleted, and the question can't be answered yes afterwards.
    public func cancel() {
        if let request { answered.insert(request.id) }
        request = nil
    }

    /// Stops showing the question without answering it, as a dialog does when it closes: only
    /// its buttons answer.
    func hideQuestion(from origin: Origin) {
        if request?.origin == origin { request = nil }
    }

    /// Starts emptying what the person just said yes to, at once, in the action of the button
    /// they clicked: one Trash after another, then every Trash is listed again. Refused while a
    /// cleanup runs, whose items may still be on their way to the Trash; the engine refuses too,
    /// for a cleanup in another Raker process.
    /// - Parameters:
    ///   - request: The question as the person saw it. Only what its listings hold is deleted.
    ///   - isCleaning: Whether a cleanup is running in this app now.
    /// - Returns: The emptying, which gives what happened to each Trash; nil when nothing
    ///   starts: the question was answered already, or an emptying or a cleanup is under way.
    @discardableResult
    public func start(_ request: Request, whileCleaning isCleaning: Bool = false) -> Task<[TrashEmptyingReport], Never>? {
        guard !isEmptying, answered.insert(request.id).inserted else { return nil }
        hideQuestion(from: request.origin)
        guard !isCleaning else {
            notice = Notice(origin: request.origin, text: TrashText.describe(.cleanupRunning) + " Nothing was deleted.")
            return nil
        }
        isEmptying = true
        emptyingOrigin = request.origin
        emptyingGeneration += 1
        let generation = emptyingGeneration
        progress = request.listings.first.map {
            Progress(trashPath: $0.location.path, volumeName: $0.location.volumeName, completed: 0, total: $0.items.count)
        }
        return Task { await self.empty(request, generation: generation) }
    }

    private func empty(_ request: Request, generation: Int) async -> [TrashEmptyingReport] {
        let emptier = TrashEmptier(journal: journal, readSpace: readSpace)
        var reports: [TrashEmptyingReport] = []
        for listing in request.listings {
            let path = listing.location.path
            let name = listing.location.volumeName
            progress = Progress(trashPath: path, volumeName: name, completed: 0, total: listing.items.count)
            let report = await emptier.empty(listing) { step in
                // Held only until this emptying ends.
                Task { @MainActor in
                    guard self.emptyingGeneration == generation, self.isEmptying else { return }
                    self.progress = Progress(trashPath: path, volumeName: name, completed: step.completed, total: step.total)
                }
            }
            reports.append(report)
            // Nothing can be recorded, or a cleanup started: the next Trash would be refused too.
            if report.stoppedBecauseJournalFailed || report.refusal == .journalUnavailable || report.refusal == .cleanupRunning {
                break
            }
        }
        lastOutcome = Outcome(origin: request.origin, reports: reports, finishedAt: Date())
        isEmptying = false
        emptyingOrigin = nil
        progress = nil
        await refresh(includingMail: false)
        return reports
    }

    /// Forgets what was shown where the person asked, as when the menu bar's panel closes: a
    /// question left open there is answered no.
    public func dismissMessages(for origin: Origin) {
        if notice?.origin == origin { notice = nil }
        if lastOutcome?.origin == origin { lastOutcome = nil }
        if request?.origin == origin { cancel() }
    }

    /// Puts freshly listed Trashes in place of their rows, keeping the others.
    private func merge(_ listed: [Row]) {
        guard !rows.isEmpty else { return }
        rows = rows.map { row in listed.first { $0.location == row.location } ?? row }
    }

    nonisolated static func list(_ locations: [TrashLocation]) -> [Row] {
        locations.map { location in
            do throws(TrashListingError) {
                return Row(location: location, listing: try location.list(), problem: nil)
            } catch {
                return Row(location: location, listing: nil, problem: error)
            }
        }
    }

    nonisolated static func measureMail(home: String) -> MailState {
        do throws(MailTrash.Failure) {
            guard let summary = try MailTrash.measure(homeDirectory: home) else { return .notSetUp }
            return .measured(summary)
        } catch {
            switch error {
            case .accessDenied: return .accessDenied
            case .ioError(let code): return .failed("Raker couldn't read Mail's data (\(String(cString: strerror(code)))).")
            }
        }
    }
}

/// How the app words the Trash: counts, problems and what emptying did.
enum TrashText {
    static func items(_ count: Int) -> String {
        "\(count.formatted()) item\(count == 1 ? "" : "s")"
    }

    /// "Macintosh HD", "Macintosh HD and Backup", "A, B and C".
    static func list(_ names: [String]) -> String {
        guard let last = names.last else { return "" }
        guard names.count > 1 else { return last }
        return names.dropLast().joined(separator: ", ") + " and " + last
    }

    /// Why a Trash couldn't be listed.
    static func describe(_ problem: TrashListingError, volumeName: String) -> String {
        switch problem {
        case .accessDenied:
            "Raker needs Full Disk Access to see what's in the Trash on \(volumeName). Nothing in it was changed."
        case .notAFolder:
            "The Trash on \(volumeName) isn't a real folder, or the way to it goes through a link, so Raker leaves it alone."
        case .ioError(let code):
            "Raker couldn't read the Trash on \(volumeName) (\(String(cString: strerror(code))))."
        }
    }

    /// Why emptying didn't start.
    static func describe(_ refusal: TrashEmptyingReport.Refusal) -> String {
        switch refusal {
        case .cleanupRunning: "A cleanup is running, and its items may still be on their way to the Trash: empty it when the cleanup finishes."
        case .journalUnavailable: "Raker couldn't open its history, so it couldn't record what it deleted."
        case .trashBusy: "Raker is already emptying this Trash, or putting something back from it."
        case .trashChanged: "The Trash changed since it was counted. Look again, then empty it."
        case .accessDenied: "Raker needs Full Disk Access to empty the Trash."
        case .ioError(let code): "The Trash couldn't be opened (\(String(cString: strerror(code))))."
        }
    }

    static func describe(_ failure: TrashEmptyingReport.Failure) -> String {
        switch failure {
        case .permissionDenied: "no permission"
        case .locked: "locked, and Raker never unlocks anything"
        case .crossesVolume: "part of it is on another disk"
        case .changedWhileDeleting: "it changed, or left the Trash, while it was being deleted"
        case .ioError(let code): "disk error \(code)"
        }
    }

    /// What emptying one Trash did, in a sentence or two.
    static func summary(of report: TrashEmptyingReport) -> String {
        let disk = report.location.volumeName
        if let refusal = report.refusal {
            return "The Trash on \(disk) wasn't emptied. " + describe(refusal) + " Nothing was deleted."
        }
        var text = "Emptied the Trash on \(disk): \(items(report.deletedCount)) deleted permanently, "
            + "\(ByteCount(report.freedBytes).formatted) released."
        if report.stoppedBecauseJournalFailed {
            text += " Raker stopped partway because its history couldn't be saved; the rest is still in the Trash."
        }
        return text
    }

    /// The items that stayed, grouped by why, such as "2 items changed since they were counted, so they stayed".
    static func leftovers(of report: TrashEmptyingReport) -> [String] {
        var counts: [String: Int] = [:]
        for item in report.items {
            switch item.outcome {
            case .deleted: continue
            case .alreadyGone: counts["already gone from the Trash", default: 0] += 1
            case .changedSinceListing: counts["changed since it was counted, so it stayed", default: 0] += 1
            case .failed(let failure): counts["not deleted completely: \(describe(failure))", default: 0] += 1
            case .notReached: counts["not reached, so it stayed", default: 0] += 1
            }
        }
        return counts.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map { "\(items($0.value)): \($0.key)" }
    }

    /// What emptying did, in one line for the menu bar.
    static func briefly(_ outcome: TrashModel.Outcome) -> String {
        if outcome.deletedCount == 0, let refusal = outcome.reports.lazy.compactMap(\.refusal).first {
            return describe(refusal) + " Nothing was deleted."
        }
        var text = "Emptied: \(items(outcome.deletedCount)) deleted permanently, \(ByteCount(outcome.freedBytes).formatted) released."
        let stayed = outcome.reports.reduce(0) { $0 + $1.items.filter { $0.outcome != .deleted }.count }
        if stayed > 0 { text += " \(items(stayed)) stayed in the Trash, changed or gone since it was counted, or not deletable." }
        return text
    }

    /// The observed change in free space on the Trash's disk.
    static func observed(_ report: TrashEmptyingReport) -> String? {
        guard let before = report.spaceBefore, let after = report.spaceAfter, let change = report.observedChange else { return nil }
        return "Free space on \(report.location.volumeName): \(ByteCount(before.free).formatted) → \(ByteCount(after.free).formatted) "
            + "(\(change >= 0 ? "+" : "−")\(ByteCount(change.magnitude).formatted) observed)"
    }
}
