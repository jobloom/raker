import ArgumentParser
import CleanEngine
import FileSystemKit
import Foundation
import Persistence
import RakerFoundation
import RakerModel
import ScanEngine
import SystemKit

// MARK: - clean

struct Clean: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Clean caches, temporary files and logs.",
        discussion: """
        Without --execute this only shows what would happen. Everything goes to the Trash, so \
        `raker restore` can put a cleanup back until the Trash is emptied. With \
        --permanently-delete-rebuildable, items a rule marks as rebuilding themselves (caches, \
        temporary files and logs) are deleted permanently instead and can't be restored; nothing \
        else ever is. Items that need review are included only with --include-review and always \
        go to the Trash. Every cleanup is recorded.
        """
    )

    @Flag(help: "Also include items that need review. They always go to the Trash.")
    var includeReview = false

    @Flag(help: """
        Delete caches, temporary files and logs that rebuild themselves permanently instead of \
        moving them to the Trash. They free their space at once but can't be restored. Nothing \
        else is ever deleted permanently.
        """)
    var permanentlyDeleteRebuildable = false

    @Flag(help: "Actually clean. Without it, nothing is changed.")
    var execute = false

    @Flag(help: "Don't ask for confirmation.")
    var yes = false

    func run() async throws {
        let apps = LaunchServicesAppDirectory()
        let rules = StoredRules.load()
        let report = await RuleScanner(pack: try loadPack(), apps: apps, exclusions: rules.exclusions,
                                       lockedOriginals: rules.lockedOriginals).scan()
        let options = CleanCommandOptions(includeReview: includeReview,
                                          permanentlyDeleteRebuildable: permanentlyDeleteRebuildable)
        let plan = options.plan(for: report.findings, spaceBefore: try? VolumeInfo.space(containing: NSHomeDirectory()))
        guard !plan.items.isEmpty else {
            print("Nothing to clean.")
            return
        }

        let database = execute ? try AppDatabase.open() : nil
        // Each item is checked against the rules as they are right before it's removed, so one
        // added while this waits for a yes, in the app or with `raker exclude`, still counts.
        var currentRules: (@Sendable () throws -> [UserRule])?
        if let store = database?.userRules {
            currentRules = { try store.all() }
        }
        let executor = CleanupExecutor(exclusions: rules.exclusions, lockedOriginals: rules.lockedOriginals,
                                       managedData: loadManagedData(), currentRules: currentRules, apps: apps,
                                       journal: database?.journal)
        printPreview(plan: plan, checks: executor.preview(plan), apps: apps)

        guard execute else {
            print("\nNothing was changed. Run again with --execute to clean.")
            return
        }
        if !yes {
            if let notice = PermanentDeletionNotice(plan: plan) {
                print("\n\(notice.title) \(notice.message)")
            }
            print("\nType yes to clean: ", terminator: "")
            guard readLine()?.trimmingCharacters(in: .whitespaces).lowercased() == "yes" else {
                print("Cancelled. Nothing was changed.")
                return
            }
        }
        let receipt = await executor.execute(plan)
        print("")
        Receipts.print(receipt, apps: apps)
    }

    private func printPreview(plan: CleanupPlan, checks: [SkipReason?], apps: LaunchServicesAppDirectory) {
        var delete = CleanupReceipt.Total()
        var trash = CleanupReceipt.Total()
        var skipped: [SkipReason: CleanupReceipt.Total] = [:]
        for (item, check) in zip(plan.items, checks) {
            let size = item.finding.size.allocated
            if let reason = check {
                skipped[reason, default: .init()].count += 1
                skipped[reason, default: .init()].bytes &+= size
            } else if item.destination == .delete {
                delete.count += 1
                delete.bytes &+= size
            } else {
                trash.count += 1
                trash.bytes &+= size
            }
        }
        print("Clean plan")
        print(Output.row("  Move to the Trash, can be put back", size: trash.bytes, detail: Receipts.items(trash.count)))
        if permanentlyDeleteRebuildable {
            print(Output.row("  Delete permanently, can't be restored", size: delete.bytes, detail: Receipts.items(delete.count)))
        }
        for (reason, total) in skipped.sorted(by: { $0.value.bytes > $1.value.bytes }) {
            print(Output.row("  Skip: \(Receipts.describe(reason, apps: apps))", size: total.bytes, detail: Receipts.items(total.count)))
        }
        if !permanentlyDeleteRebuildable {
            print("Everything goes to the Trash, and `raker restore` can put it back until the Trash is emptied.")
        }
    }
}

// MARK: - history

struct History: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "List past cleanups, or show one in full.",
        discussion: """
        With a cleanup's ID, prints its whole receipt as text: the free space each time it was read, \
        and every item with its full path and what became of it. --output saves that text to a file \
        instead; an existing file is never replaced.
        """
    )

    @Argument(help: "A cleanup's ID, or its first few characters, to show in full.")
    var cleanup: String?

    @Option(name: .shortAndLong, help: "How many cleanups to list.")
    var limit = 10

    @Option(name: .shortAndLong, help: ArgumentHelp("Save the receipt to this file instead of printing it.", valueName: "file"))
    var output: String?

    func validate() throws {
        if output != nil, cleanup == nil { throw ValidationError("--output saves one cleanup's receipt: give its ID.") }
    }

    func run() throws {
        let journal = try JournalStore.open()
        let apps = LaunchServicesAppDirectory()
        if let cleanup {
            let receipt = try Receipts.find(cleanup, in: journal)
            let text = receipt.exportedText(appName: { apps.installedApp(bundleID: $0)?.name ?? $0 },
                                            missingFromTrash: Restorer.missingTrashItems(in: [receipt]))
            guard let output else {
                print(text, terminator: "")
                return
            }
            let url = URL(fileURLWithPath: output, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
            do {
                try Data(text.utf8).write(to: url, options: .withoutOverwriting)
            } catch {
                throw ValidationError("Couldn't save the receipt to \(url.path): \(error.localizedDescription)")
            }
            print("Saved the receipt to \(url.path).")
            return
        }
        let receipts = try journal.receipts(limit: limit)
        guard !receipts.isEmpty else {
            print("No cleanups yet.")
            return
        }
        for (index, receipt) in receipts.enumerated() {
            if index > 0 { print("") }
            Receipts.print(receipt, apps: apps)
        }
    }
}

// MARK: - restore

struct Restore: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Put back the items a cleanup moved to the Trash.",
        discussion: """
        Items are restored only while they're still in the Trash, and never over anything: an item \
        whose place is taken stays in the Trash, unless --keep-both gives it a free name such as \
        "report 2.pdf". With --to, the items go into that folder instead of where they were; it must \
        be on the same disk as the Trash holding them. Items deleted permanently, or emptied from the \
        Trash, can't be restored.
        """
    )

    @Argument(help: "The cleanup's ID, or its first few characters, as shown by `raker history`.")
    var cleanup: String

    @Option(name: .customLong("to"), help: ArgumentHelp("Put the items in this folder instead of where they were.",
                                                         valueName: "folder"))
    var folder: String?

    @Flag(help: "When an item's name is taken where it goes, give it a free name such as \"report 2.pdf\".")
    var keepBoth = false

    func run() throws {
        let journal = try JournalStore.open()
        let receipt = try Receipts.find(cleanup, in: journal)
        let target = folder.map { $0.hasPrefix("/") ? $0 : Paths.join(FileManager.default.currentDirectoryPath, $0) }
        let outcomes = Restorer(journal: journal).restoreAll(in: receipt, toFolder: target, keepingBoth: keepBoth)
        let deleted = receipt.deletedPermanently.count
        if deleted > 0 {
            print("\(Receipts.items(deleted)) \(deleted == 1 ? "was" : "were") deleted permanently and can't be restored.")
        }
        let emptied = receipt.emptiedFromTrash.count
        if emptied > 0 {
            print("\(Receipts.items(emptied)) went when Raker emptied the Trash and can't be restored.")
        }
        guard !outcomes.isEmpty else {
            print("Nothing from this cleanup is waiting in the Trash.")
            return
        }
        let restored = outcomes.values.filter { $0 == .restored }.count
        print("Restored \(restored) of \(outcomes.count) item\(outcomes.count == 1 ? "" : "s").")
        let saved = (try? journal.receipt(id: receipt.id)) ?? receipt
        for item in saved.items {
            guard let outcome = outcomes[item.id] else { continue }
            if outcome == .restored {
                if let path = item.restoredPath { print("  \(Text.abbreviated(item.path)) → \(Text.abbreviated(path))") }
            } else {
                print("  \(Text.abbreviated(item.path)): \(Receipts.describe(outcome))")
            }
        }
    }
}

// MARK: - trash

/// `raker trash`: every Trash with its size, Mail's Trash for information, and emptying one,
/// as Clean › Trash does in the app.
struct TrashCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "trash",
        abstract: "Show every Trash with its size, or empty one.",
        subcommands: [TrashList.self, TrashEmpty.self],
        defaultSubcommand: TrashList.self
    )
}

struct TrashList: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "Show the Trash in your home folder and on each other disk, with sizes. Nothing is changed.",
        discussion: """
        Mail's Trash is listed too, for information only: Raker never removes mail. Empty it in Mail, \
        with Mailbox › Erase Deleted Items.
        """
    )

    @Flag(help: "Print JSON instead of text.")
    var json = false

    func run() throws {
        let rows = TrashLocations.current().map { location in
            do {
                return TrashJSON(try location.list())
            } catch {
                return TrashJSON(location, problem: Receipts.describe(listing: error))
            }
        }
        let mail = MailTrashJSON(home: NSHomeDirectory())
        if json {
            try Output.printJSON(TrashListJSON(trashes: rows, mail: mail))
            return
        }
        for row in rows {
            let label = "Trash on \(row.volume)" + (row.kind == "home" ? " (your home folder)" : "")
            if let problem = row.problem {
                print("\(label): \(problem)")
                continue
            }
            let count = row.items ?? 0
            let inside = (row.allItems ?? 0) > count ? ", \(row.allItems?.formatted() ?? "") in all" : ""
            print(Output.row(label, size: row.allocatedBytes ?? 0,
                             detail: Receipts.items(count) + inside + (row.complete == false ? ", partly unreadable" : "")))
        }
        guard let mail else { return }
        let label = "Mail's Trash (information only)"
        if let problem = mail.problem {
            print("\(label): \(problem)")
        } else {
            let mailboxes = mail.mailboxes.count
            print(Output.row(label, size: mail.allocatedBytes ?? 0,
                             detail: "\(mailboxes.formatted()) mailbox\(mailboxes == 1 ? "" : "es"); empty it in Mail"))
        }
    }
}

/// `raker trash --json`: every Trash, and Mail's Trash for information.
struct TrashListJSON: Encodable {
    let trashes: [TrashJSON]
    /// Absent when Mail was never set up.
    let mail: MailTrashJSON?
}

/// Mail's Trash mailboxes, as `raker trash --json` prints them. Raker never removes mail.
struct MailTrashJSON: Encodable {
    struct Mailbox: Encodable {
        let name: String
        let path: String
        let allocatedBytes: UInt64
        let complete: Bool
    }

    let mailboxes: [Mailbox]
    let allocatedBytes: UInt64?
    /// Why it couldn't be measured.
    let problem: String?

    /// Nil when Mail was never set up.
    init?(home: String) {
        do throws(MailTrash.Failure) {
            guard let summary = try MailTrash.measure(homeDirectory: home) else { return nil }
            mailboxes = summary.mailboxes.map {
                Mailbox(name: $0.name, path: $0.path, allocatedBytes: $0.size.allocated, complete: $0.isComplete)
            }
            allocatedBytes = summary.allocatedBytes
            problem = nil
        } catch {
            mailboxes = []
            allocatedBytes = nil
            switch error {
            case .accessDenied: problem = "needs Full Disk Access for the app that runs raker"
            case .ioError(let code): problem = "error \(code)"
            }
        }
    }
}

struct TrashEmpty: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "empty",
        abstract: "Delete everything in one Trash permanently.",
        discussion: """
        Lists the Trash first and deletes only what that list holds, one item at a time; anything put \
        in the Trash meanwhile stays. Nothing deleted this way can be put back. Raker refuses while a \
        cleanup is running. Without a disk, it empties the Trash in your home folder.
        """
    )

    @Argument(help: "The disk whose Trash to empty: its name, as `raker trash` shows it, or any path on it.")
    var disk: String?

    @Flag(help: "Don't ask for confirmation.")
    var yes = false

    func run() async throws {
        let location = try Self.location(for: disk, in: TrashLocations.current())
        let listing: TrashListing
        do {
            listing = try location.list()
        } catch {
            throw ValidationError("The Trash on \(location.volumeName) can't be emptied: \(Receipts.describe(listing: error)).")
        }
        guard !listing.items.isEmpty else {
            print("The Trash on \(location.volumeName) is empty.")
            return
        }
        let size = ByteCount(listing.size.allocated).formatted
        print("The Trash on \(location.volumeName) holds \(Receipts.items(listing.items.count)), \(size) in all.")
        print("Emptying it deletes them permanently: they can't be put back.")
        if !yes {
            guard isatty(STDIN_FILENO) == 1 else {
                throw ValidationError("Emptying the Trash needs a yes: run it in a terminal, or add --yes.")
            }
            print("Type yes to empty it: ", terminator: "")
            guard readLine()?.trimmingCharacters(in: .whitespaces).lowercased() == "yes" else {
                print("Cancelled. Nothing was deleted.")
                return
            }
        }
        let report = await TrashEmptier(journal: try JournalStore.open()).empty(listing)
        Self.printReport(report)
        if report.refusal != nil || report.stoppedBecauseJournalFailed { throw ExitCode.failure }
    }

    /// The home folder's Trash without a disk; otherwise the Trash whose disk has that name, or
    /// holds that path.
    static func location(for disk: String?, in locations: [TrashLocation]) throws -> TrashLocation {
        guard let disk else {
            guard let home = locations.first(where: { $0.kind == .home }) else { throw ValidationError("There's no home folder Trash.") }
            return home
        }
        if let named = locations.first(where: { $0.volumeName.localizedCaseInsensitiveCompare(disk) == .orderedSame }) {
            return named
        }
        var info = stat()
        if stat(disk, &info) == 0 {
            for location in locations {
                var root = stat()
                if stat(location.root, &root) == 0, root.st_dev == info.st_dev { return location }
            }
        }
        throw ValidationError("No Trash on \(disk). `raker trash` lists every one.")
    }

    static func printReport(_ report: TrashEmptyingReport) {
        let disk = report.location.volumeName
        if let refusal = report.refusal {
            Swift.print(describe(refusal) + " Nothing was deleted.")
            return
        }
        let freed = ByteCount(report.freedBytes).formatted
        Swift.print("Emptied the Trash on \(disk): \(Receipts.items(report.deletedCount)) deleted permanently, \(freed) released.")
        var counts: [String: Int] = [:]
        for item in report.items {
            switch item.outcome {
            case .deleted: continue
            case .alreadyGone: counts["already gone", default: 0] += 1
            case .changedSinceListing: counts["changed since the list was made, so it stayed", default: 0] += 1
            case .failed(let failure): counts["not deleted completely: \(describe(failure))", default: 0] += 1
            case .notReached: counts["not reached, so it stayed", default: 0] += 1
            }
        }
        for (reason, count) in counts.sorted(by: { $0.value > $1.value }) {
            Swift.print("  \(Receipts.items(count)): \(reason)")
        }
        if report.stoppedBecauseJournalFailed {
            Swift.print("  Raker stopped because its history couldn't be saved.")
        }
        if report.expiredEntryCount > 0 {
            Swift.print("  \(Receipts.items(report.expiredEntryCount)) from Raker's cleanups can't be put back any more.")
        }
        if let before = report.spaceBefore, let after = report.spaceAfter, let change = report.observedChange {
            Swift.print("Free space: \(ByteCount(before.free).formatted) → \(ByteCount(after.free).formatted) "
                + "(observed \(change >= 0 ? "+" : "−")\(ByteCount(change.magnitude).formatted))")
        }
    }

    static func describe(_ refusal: TrashEmptyingReport.Refusal) -> String {
        switch refusal {
        case .cleanupRunning: "A cleanup is running; empty the Trash when it finishes."
        case .journalUnavailable: "Raker's history couldn't be read or saved."
        case .trashBusy: "Raker is already emptying this Trash, or putting something back from it."
        case .trashChanged: "The Trash changed since it was listed; run the command again."
        case .accessDenied: "Raker can't read this Trash: give the app that runs raker Full Disk Access."
        case .ioError(let code): "The Trash couldn't be opened (error \(code))."
        }
    }

    static func describe(_ failure: TrashEmptyingReport.Failure) -> String {
        switch failure {
        case .permissionDenied: "no permission"
        case .locked: "locked"
        case .crossesVolume: "part of it is on another disk"
        case .changedWhileDeleting: "it changed or left the Trash while it was being deleted"
        case .ioError(let code): "error \(code)"
        }
    }
}

/// One Trash, as `raker trash --json` prints it.
struct TrashJSON: Encodable {
    let volume: String
    let path: String
    /// "home" or "volume".
    let kind: String
    /// Items at the top of the Trash, and everything inside them.
    let items: Int?
    let allItems: Int?
    let allocatedBytes: UInt64?
    let reclaimableBytes: UInt64?
    /// False when part of it couldn't be read, so the sizes are lower bounds.
    let complete: Bool?
    /// Why it couldn't be listed.
    let problem: String?

    init(_ listing: TrashListing) {
        volume = listing.location.volumeName
        path = listing.location.path
        kind = listing.location.kind == .home ? "home" : "volume"
        items = listing.items.count
        allItems = listing.totalItemCount
        allocatedBytes = listing.size.allocated
        reclaimableBytes = listing.size.reclaimable
        complete = listing.isComplete
        problem = nil
    }

    init(_ location: TrashLocation, problem: String) {
        volume = location.volumeName
        path = location.path
        kind = location.kind == .home ? "home" : "volume"
        items = nil
        allItems = nil
        allocatedBytes = nil
        reclaimableBytes = nil
        complete = nil
        self.problem = problem
    }
}

// MARK: - Receipts

enum Receipts {
    static func print(_ receipt: CleanupReceipt, apps: LaunchServicesAppDirectory) {
        let id = receipt.id.uuidString.prefix(8)
        let date = receipt.startedAt.formatted(date: .abbreviated, time: .shortened)
        Swift.print("Cleanup \(id) · \(date)" + (receipt.state == .running ? " · still running" : ""))
        let restorable = receipt.state == .running ? 0 : receipt.items.filter(\.isRestorable).count
        let trashDetail = items(receipt.movedToTrash.count) + (restorable > 0 ? ", restore with: raker restore \(id)" : "")
        Swift.print(Output.row("  \(CleanupReceipt.movedToTrashTitle)", size: receipt.movedToTrash.bytes, detail: trashDetail))
        if receipt.deletedPermanently.count > 0 {
            Swift.print(Output.row("  \(CleanupReceipt.deletedPermanentlyTitle)", size: receipt.deletedPermanently.bytes,
                                   detail: items(receipt.deletedPermanently.count)))
        }
        Swift.print(Output.row("  Skipped", size: receipt.skipped.bytes, detail: items(receipt.skipped.count)))
        Swift.print(Output.row("  Failed", size: receipt.failed.bytes, detail: items(receipt.failed.count)))
        if receipt.interrupted.count > 0 {
            Swift.print(Output.row("  Outcome unknown", size: receipt.interrupted.bytes, detail: items(receipt.interrupted.count)))
            Swift.print("    Raker stopped before recording these results. Check the original locations and Trash before trying again.")
        }
        if receipt.emptiedFromTrash.count > 0 {
            Swift.print(Output.row("  \(CleanupReceipt.emptiedFromTrashTitle)", size: receipt.emptiedFromTrash.bytes,
                                   detail: items(receipt.emptiedFromTrash.count)))
        }
        if let before = receipt.spaceBefore, let after = receipt.spaceAfter, let change = receipt.observedChange {
            let sign = change >= 0 ? "+" : "−"
            Swift.print("  Free space: \(ByteCount(before.free).formatted) → \(ByteCount(after.free).formatted) "
                + "(observed \(sign)\(ByteCount(change.magnitude).formatted))")
            if let emptied = receipt.spaceAfterEmptyingTrash, let total = receipt.observedChangeAfterEmptyingTrash {
                Swift.print("  After emptying the Trash: \(ByteCount(emptied.free).formatted) "
                    + "(observed \(total >= 0 ? "+" : "−")\(ByteCount(total.magnitude).formatted) since before the cleanup)")
            }
        }
        let problems = Dictionary(grouping: receipt.items.filter {
            if case .failed = $0.outcome { true } else if case .skipped = $0.outcome { true } else { false }
        }) { describe($0.outcome, apps: apps) }
        for (reason, group) in problems.sorted(by: { $0.value.count > $1.value.count }) {
            Swift.print("    \(items(group.count)): \(reason)")
        }
    }

    static func items(_ count: Int) -> String {
        "\(count.formatted()) item\(count == 1 ? "" : "s")"
    }

    /// The one cleanup whose ID starts with `prefix`.
    static func find(_ prefix: String, in journal: JournalStore) throws -> CleanupReceipt {
        let matches = try journal.receipts(limit: 500).filter {
            $0.id.uuidString.lowercased().hasPrefix(prefix.lowercased())
        }
        guard matches.count == 1, let receipt = matches.first else {
            throw ValidationError(matches.isEmpty ? "No cleanup starts with \(prefix)." : "\(prefix) matches more than one cleanup.")
        }
        return receipt
    }

    /// Why a Trash couldn't be listed.
    static func describe(listing error: any Error) -> String {
        switch error as? TrashListingError {
        case .accessDenied: "needs Full Disk Access for the app that runs raker"
        case .notAFolder: "it isn't a real folder, or the way to it goes through a link"
        case .ioError(let code): "error \(code)"
        case nil: error.localizedDescription
        }
    }

    static func describe(_ outcome: ItemOutcome, apps: LaunchServicesAppDirectory) -> String {
        switch outcome {
        case .interrupted: "outcome unknown after interruption; check the original location and Trash"
        case .movedToTrash: "moved to the Trash, can be put back"
        case .deleted: "deleted permanently, can't be restored"
        case .skipped(let reason): "skipped, \(describe(reason, apps: apps))"
        case .failed(let reason): "failed, \(describe(reason))"
        }
    }

    static func describe(_ reason: SkipReason, apps: LaunchServicesAppDirectory) -> String {
        switch reason {
        case .changedSinceScan: "changed since the scan"
        case .missing: "already gone"
        case .protected: "protected by the safety policy"
        case .appRunning(let bundleID): "quit \(apps.installedApp(bundleID: bundleID)?.name ?? bundleID) first"
        case .synced: "synced with iCloud or another provider"
        case .lastCopy: "the copy to keep is missing or changed"
        case .unsupported: "not supported yet"
        case .managedByApp(let name): "\(name) manages it; remove it in \(name)"
        case .excluded: "you excluded it"
        case .lockedOriginal: "a locked original"
        case .holdsExcluded(let path): "holds \(Text.abbreviated(path)), which you excluded"
        case .holdsLockedOriginal(let path): "holds \(Text.abbreviated(path)), a locked original"
        }
    }

    static func describe(_ reason: FailureReason) -> String {
        switch reason {
        case .journalUnavailable: "history could not be saved; cleanup stopped"
        case .permissionDenied: "no permission"
        case .locked: "locked"
        case .crossesVolume: "part of it is on another volume"
        case .trashUnavailable: "couldn't move it to the Trash"
        case .ioError(let code): "error \(code)"
        }
    }

    static func describe(_ outcome: Restorer.Outcome) -> String {
        switch outcome {
        case .restored: "restored"
        case .notRestorable: "wasn't moved to the Trash"
        case .notInTrash: "no longer in the Trash"
        case .originalLocationTaken: "something else is at the original location now"
        case .destinationTaken: "something else already has that name there"
        case .destinationUnavailable: "that folder isn't there, or the way to it goes through a link"
        case .otherVolume: "that folder is on another disk than the Trash holding it; choose one on the same disk"
        case .invalidName: "that isn't a name a file can have"
        case .cleanupRunning: "the cleanup is still running; try again when it finishes"
        case .trashBusy: "Raker is emptying that Trash; try again when it finishes"
        case .failed(let message): message
        }
    }
}
