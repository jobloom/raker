import FileSystemKit
import Foundation
import Persistence
import RakerModel
import Testing
@testable import CleanEngine

extension Sandbox {
    /// A file the person chose, in Largest Items or a list of their own files. No rule found
    /// it, so it needs their review.
    func ownFile(_ path: String, safety: SafetyLevel = .review) throws -> Finding {
        var finding = try finding(path, safety: safety)
        finding.id = "largest:\(path)"
        finding.category = "explore"
        finding.evidence = []
        finding.preselected = false
        return finding
    }

    /// Whether the folder that plays the Trash is empty.
    var trashIsEmpty: Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: trash))?.isEmpty ?? true
    }
}

func isMovedToTrash(_ outcome: ItemOutcome) -> Bool {
    if case .movedToTrash = outcome { return true }
    return false
}

@Suite("Permanent deletion needs consent")
struct PermanentDeletionTests {
    @Test("By default everything goes to the Trash, items that rebuild themselves included, and can come back")
    func trashByDefault() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let cache = try sandbox.file("Library/Caches/com.example.App/data.bin")
        let log = try sandbox.file("Library/Logs/com.example.App/old.log")
        let download = try sandbox.file("Downloads/report.pdf")
        let journal = try JournalStore.inMemory()
        let plan = PlanBuilder.plan(
            for: [try sandbox.finding(cache), try sandbox.finding(log), try sandbox.ownFile(download)], spaceBefore: nil
        )

        #expect(plan.items.map(\.destination) == [.trash, .trash, .trash])
        #expect(plan.deletedPermanently.isEmpty)
        #expect(PermanentDeletionNotice(plan: plan) == nil)

        let receipt = await sandbox.executor(journal: journal).execute(plan)
        #expect(receipt.items.allSatisfy { isMovedToTrash($0.outcome) && $0.isRestorable })
        #expect(receipt.deletedPermanently.count == 0)

        // Every item can be put back, the cache and the log included.
        let outcomes = Restorer(trash: FolderTrash(folder: sandbox.trash), journal: journal).restoreAll(in: receipt)
        #expect(outcomes.count == 3)
        #expect(outcomes.values.allSatisfy { $0 == .restored })
        #expect(sandbox.exists(cache) && sandbox.exists(log) && sandbox.exists(download))
    }

    @Test("With consent, only items a rule marks as rebuilding themselves are deleted permanently")
    func onlyRuleMarkedItems() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let cache = try sandbox.file("Library/Caches/com.example.App/data.bin")
        let browser = try sandbox.file("Library/Caches/ms-playwright/chromium.bin")
        let unclaimed = try sandbox.file("Library/Caches/com.example.Other/data.bin")
        let download = try sandbox.file("Downloads/installer.dmg")
        // Marked as rebuilding itself, but no rule says so.
        var withoutRule = try sandbox.finding(unclaimed)
        withoutRule.evidence = []
        let findings = [
            try sandbox.finding(cache),
            try sandbox.finding(browser, safety: .review),
            withoutRule,
            try sandbox.ownFile(download),
        ]

        let plan = PlanBuilder.plan(for: findings, permanentlyDeleteRebuildable: true, spaceBefore: nil)
        #expect(plan.items.map(\.destination) == [.delete, .trash, .trash, .trash])

        let receipt = await sandbox.executor().execute(plan)
        #expect(receipt.items.first?.outcome == .deleted)
        #expect(receipt.items.dropFirst().allSatisfy { isMovedToTrash($0.outcome) && $0.isRestorable })
        #expect(!sandbox.exists(cache))
        #expect(try FileManager.default.contentsOfDirectory(atPath: sandbox.trash).count == 3)
    }

    @Test("A person's own file is never deleted permanently, whatever the setting")
    func ownFilesNeverDeletedPermanently() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let download = try sandbox.file("Downloads/report.pdf")
        let document = try sandbox.file("Documents/notes.txt")
        let movie = try sandbox.file("Movies/clip.mov")
        // The last one is wrongly marked as rebuilding itself by something other than a rule.
        let own = [try sandbox.ownFile(download), try sandbox.ownFile(document), try sandbox.ownFile(movie, safety: .regenerable)]
        for consent in [false, true] {
            let plan = PlanBuilder.plan(for: own, permanentlyDeleteRebuildable: consent, spaceBefore: nil)
            #expect(plan.items.allSatisfy { $0.destination == .trash }, "consent: \(consent)")
        }

        // Even a plan that asks for it can't: the executor leaves each one where it is.
        let forced = CleanupPlan(items: own.map { PlanItem(finding: $0, destination: .delete) }, spaceBefore: nil)
        #expect(sandbox.executor().preview(forced) == [.unsupported, .unsupported, .unsupported])
        let receipt = await sandbox.executor().execute(forced)
        #expect(receipt.items.map(\.outcome) == Array(repeating: .skipped(.unsupported), count: 3))

        // Nor can a rule that claims one: rules never reach a person's own folders.
        let claimed = try sandbox.finding(document)
        let ruled = await sandbox.executor().execute(
            PlanBuilder.plan(for: [claimed], permanentlyDeleteRebuildable: true, spaceBefore: nil)
        )
        #expect(ruled.items.map(\.outcome) == [.skipped(.protected)])
        #expect(sandbox.exists(download) && sandbox.exists(document) && sandbox.exists(movie))
        #expect(sandbox.trashIsEmpty)
    }

    @Test("Receipts and History say what can be put back, and restore offers only that")
    func receiptsLabelBothKinds() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let cache = try sandbox.file("Library/Caches/com.example.App/data.bin")
        let download = try sandbox.file("Downloads/report.pdf")
        let journal = try JournalStore.inMemory()
        let plan = PlanBuilder.plan(for: [try sandbox.finding(cache), try sandbox.ownFile(download)],
                                    permanentlyDeleteRebuildable: true, spaceBefore: nil)

        let receipt = await sandbox.executor(journal: journal).execute(plan)

        #expect(receipt.deletedPermanently.count == 1)
        #expect(receipt.movedToTrash.count == 1)
        #expect(CleanupReceipt.deletedPermanentlyTitle == "Deleted permanently, can't be restored")
        #expect(CleanupReceipt.movedToTrashTitle == "Moved to the Trash, can be put back")
        #expect(receipt.items.map(\.outcomeDescription) == [CleanupReceipt.deletedPermanentlyTitle, CleanupReceipt.movedToTrashTitle])

        // History reads the same from the journal, and offers to put back only what's in the Trash.
        let saved = try #require(try journal.receipt(id: receipt.id))
        #expect(saved.items.map(\.outcomeDescription) == receipt.items.map(\.outcomeDescription))
        #expect(saved.items.map(\.isRestorable) == [false, true])
        let restorer = Restorer(trash: FolderTrash(folder: sandbox.trash), journal: journal)
        #expect(restorer.restore(saved.items[0]) == .notRestorable)
        #expect(restorer.restoreAll(in: saved) == [saved.items[1].id: .restored])
        #expect(sandbox.exists(download))
        #expect(!sandbox.exists(cache))

        let after = try #require(try journal.receipt(id: receipt.id))
        #expect(after.items.map(\.outcomeDescription) == [CleanupReceipt.deletedPermanentlyTitle, "Put back from the Trash"])
        #expect(!after.items.contains { $0.isRestorable })
    }

    @Test("The confirmation names how many items are deleted permanently and the space that frees at once")
    func confirmationNamesTheCount() throws {
        let identity = FileIdentity(device: 1, inode: 1, size: 1, modificationTime: 0)
        func finding(_ path: String, bytes: UInt64, rule: String?) -> Finding {
            Finding(id: path, subject: .file(FileRef(path: path, identity: identity)),
                    category: rule == nil ? "explore" : "caches.apps", safety: rule == nil ? .review : .regenerable,
                    size: SizeEstimate(logical: bytes, allocated: bytes, reclaimable: bytes),
                    evidence: rule.map { [.rule(id: $0)] } ?? [], explanation: "Test item", preselected: rule != nil)
        }
        let findings = [
            finding("/Users/alex/Library/Caches/a", bytes: 1_000_000, rule: "apps.caches"),
            finding("/Users/alex/Downloads/b.dmg", bytes: 5_000_000, rule: nil),
            finding("/Users/alex/Library/Caches/c", bytes: 2_000_000, rule: "apps.caches"),
        ]

        #expect(PermanentDeletionNotice(plan: PlanBuilder.plan(for: findings, spaceBefore: nil)) == nil)
        let notice = try #require(PermanentDeletionNotice(plan: PlanBuilder.plan(
            for: findings, permanentlyDeleteRebuildable: true, spaceBefore: nil
        )))
        #expect(notice.count == 2)
        #expect(notice.bytesFreedAtOnce == 3_000_000)
        #expect(notice.trashCount == 1)
        #expect(notice.title == "Delete 2 items permanently?")
        #expect(notice.confirmTitle == "Delete 2 Permanently and Clean")
        let freed = ByteCountFormatter.string(fromByteCount: 3_000_000, countStyle: .file)
        #expect(notice.message
            == "They rebuild themselves and free about \(freed) at once, but they can't be put back. The other item goes to the Trash.")
    }
}
