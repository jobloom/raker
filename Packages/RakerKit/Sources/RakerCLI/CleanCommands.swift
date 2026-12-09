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

        let journal = execute ? try JournalStore.open() : nil
        let executor = CleanupExecutor(exclusions: rules.exclusions, lockedOriginals: rules.lockedOriginals,
                                       managedData: loadManagedData(), apps: apps, journal: journal)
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
    static let configuration = CommandConfiguration(abstract: "List past cleanups.")

    @Option(name: .shortAndLong, help: "How many cleanups to list.")
    var limit = 10

    func run() throws {
        let receipts = try JournalStore.open().receipts(limit: limit)
        guard !receipts.isEmpty else {
            print("No cleanups yet.")
            return
        }
        let apps = LaunchServicesAppDirectory()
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
        Items are restored only while they're still in the Trash and nothing else has taken their \
        place. Items deleted permanently can't be restored.
        """
    )

    @Argument(help: "The cleanup's ID, or its first few characters, as shown by `raker history`.")
    var cleanup: String

    func run() throws {
        let journal = try JournalStore.open()
        let matches = try journal.receipts(limit: 500).filter {
            $0.id.uuidString.lowercased().hasPrefix(cleanup.lowercased())
        }
        guard matches.count == 1, let receipt = matches.first else {
            throw ValidationError(matches.isEmpty ? "No cleanup starts with \(cleanup)." : "\(cleanup) matches more than one cleanup.")
        }
        let outcomes = Restorer(journal: journal).restoreAll(in: receipt)
        let deleted = receipt.deletedPermanently.count
        if deleted > 0 {
            print("\(Receipts.items(deleted)) \(deleted == 1 ? "was" : "were") deleted permanently and can't be restored.")
        }
        guard !outcomes.isEmpty else {
            print("Nothing from this cleanup is waiting in the Trash.")
            return
        }
        let restored = outcomes.values.filter { $0 == .restored }.count
        print("Restored \(restored) of \(outcomes.count) item\(outcomes.count == 1 ? "" : "s").")
        for item in receipt.items {
            guard let outcome = outcomes[item.id], outcome != .restored else { continue }
            print("  \(Text.abbreviated(item.path)): \(Receipts.describe(outcome))")
        }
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
        if let before = receipt.spaceBefore, let after = receipt.spaceAfter, let change = receipt.observedChange {
            let sign = change >= 0 ? "+" : "−"
            Swift.print("  Free space: \(ByteCount(before.free).formatted) → \(ByteCount(after.free).formatted) "
                + "(observed \(sign)\(ByteCount(change.magnitude).formatted))")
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
