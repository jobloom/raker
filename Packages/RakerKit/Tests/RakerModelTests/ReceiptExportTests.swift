import Foundation
import RakerFoundation
import RakerModel
import Testing

@Suite("Receipt export")
struct ReceiptExportTests {
    private static let utc = TimeZone(identifier: "UTC")!
    private static let start = Date(timeIntervalSince1970: 1_796_000_000)  // 2026-11-30 00:53:20 UTC

    private static func size(_ bytes: UInt64) -> String { ByteCount(bytes).formatted }

    private static func item(_ path: String, bytes: UInt64, _ outcome: ItemOutcome, restoredAt: Date? = nil,
                             restoredPath: String? = nil, expiredAt: Date? = nil) -> ExecutedItem {
        ExecutedItem(findingID: path, path: path, destination: .trash,
                     size: SizeEstimate(logical: bytes, allocated: bytes, reclaimable: bytes), outcome: outcome,
                     restoredAt: restoredAt, restoredPath: restoredPath, expiredAt: expiredAt)
    }

    @Test("Says when it ran, every total, the free space each time it was read, and what became of every item")
    func fullReceipt() throws {
        let gb: UInt64 = 1_000_000_000
        let receipt = CleanupReceipt(
            id: UUID(uuidString: "1A2B3C4D-0000-4000-8000-000000000001")!,
            startedAt: Self.start, finishedAt: Self.start.addingTimeInterval(4),
            items: [
                Self.item("/Users/alex/Library/Caches/app", bytes: 2 * gb, .movedToTrash(trashPath: "/Users/alex/.Trash/app")),
                Self.item("/Users/alex/Downloads/old.dmg", bytes: gb, .movedToTrash(trashPath: "/Users/alex/.Trash/old.dmg"),
                          expiredAt: Self.start.addingTimeInterval(600)),
                Self.item("/Users/alex/Documents/report.pdf", bytes: 1_000, .movedToTrash(trashPath: "/Users/alex/.Trash/report.pdf"),
                          restoredAt: Self.start.addingTimeInterval(60), restoredPath: "/Users/alex/Desktop/report.pdf"),
                Self.item("/Users/alex/Library/Logs/app.log", bytes: 500, .deleted),
                Self.item("/Users/alex/Library/Caches/editor", bytes: 300, .skipped(.appRunning(bundleID: "com.example.Editor"))),
                Self.item("/Users/alex/Library/Caches/locked", bytes: 200, .failed(.locked)),
                Self.item("/Users/alex/Pictures/gone.jpg", bytes: 100, .movedToTrash(trashPath: "/Users/alex/.Trash/gone.jpg")),
            ],
            spaceBefore: VolumeSpace(total: 500 * gb, free: 100 * gb, availableIncludingPurgeable: 120 * gb),
            spaceAfter: VolumeSpace(total: 500 * gb, free: 100 * gb + 500, availableIncludingPurgeable: 120 * gb),
            spaceAfterEmptyingTrash: VolumeSpace(total: 500 * gb, free: 101 * gb, availableIncludingPurgeable: 121 * gb),
            trashEmptiedAt: Self.start.addingTimeInterval(600)
        )
        let missing = receipt.items[6].id

        let text = receipt.exportedText(appName: { $0 == "com.example.Editor" ? "Editor" : $0 }, missingFromTrash: [missing],
                                        timeZone: Self.utc)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        #expect(Array(lines.prefix(4)) == [
            "Raker cleanup receipt",
            "Cleanup 1A2B3C4D-0000-4000-8000-000000000001",
            "Started: 2026-11-30 00:53:20 +0000",
            "Finished: 2026-11-30 00:53:24 +0000",
        ])
        let trashed = 3 * gb + 1_100
        #expect(lines.contains("Moved to the Trash, can be put back: 4 items, \(Self.size(trashed))"))
        #expect(lines.contains("  Put back from the Trash since: 1 item, \(Self.size(1_000))"))
        #expect(lines.contains("  Emptied from the Trash, can't be restored: 1 item, \(Self.size(gb))"))
        #expect(lines.contains("Deleted permanently, can't be restored: 1 item, \(Self.size(500))"))
        #expect(lines.contains("Skipped: 1 item, \(Self.size(300))"))
        #expect(lines.contains("Failed: 1 item, \(Self.size(200))"))
        #expect(lines.contains("Free space before: \(Self.size(100 * gb))"))
        #expect(lines.contains("Free space after: \(Self.size(100 * gb + 500)) (observed +\(Self.size(500)))"))
        #expect(lines.contains("Free space after emptying the Trash: \(Self.size(101 * gb)) (observed +\(Self.size(gb)) "
            + "since before the cleanup, 2026-11-30 01:03:20 +0000)"))
        #expect(lines.contains { $0.hasPrefix("Free space is as observed") })

        let items = Array(lines.drop { $0 != "Items" }.dropFirst())
        #expect(Array(items.prefix(3)) == [
            "1. /Users/alex/Library/Caches/app",
            "   \(Self.size(2 * gb)) · Moved to the Trash, can be put back",
            "   In the Trash: /Users/alex/.Trash/app",
        ])
        #expect(items.contains("   \(Self.size(gb)) · Emptied from the Trash, can't be restored"))
        #expect(items.contains("   Emptied from the Trash 2026-11-30 01:03:20 +0000"))
        #expect(items.contains("   \(Self.size(1_000)) · Put back from the Trash in another folder"))
        #expect(items.contains("   Put back 2026-11-30 00:54:20 +0000, now at /Users/alex/Desktop/report.pdf"))
        #expect(items.contains("   \(Self.size(500)) · Deleted permanently, can't be restored"))
        #expect(items.contains("   \(Self.size(300)) · Skipped: Editor was open"))
        #expect(items.contains("   \(Self.size(200)) · Failed: locked"))
        #expect(items.contains("   \(Self.size(100)) · No longer in the Trash, can't be put back"))
        #expect(!items.contains("   In the Trash: /Users/alex/.Trash/gone.jpg"))
        #expect(text.hasSuffix("\n") && !text.contains("Outcome unknown"))
    }

    @Test("A receipt without readings, still running or interrupted, says so and nothing more")
    func partialReceipts() {
        let pending = Self.item("/Users/alex/Library/Caches/app", bytes: 10, .interrupted)
        var receipt = CleanupReceipt(id: UUID(), startedAt: Self.start, finishedAt: Self.start, items: [pending],
                                     spaceBefore: nil, spaceAfter: nil, state: .running)
        var text = receipt.exportedText(timeZone: Self.utc)
        #expect(text.contains("Still running: items can be put back once it finishes."))
        #expect(!text.contains("Finished:") && !text.contains("Free space"))
        #expect(text.contains("Outcome unknown: 1 item"))
        #expect(text.contains("   \(Self.size(10)) · Outcome unknown: check the original location and the Trash"))

        receipt.state = .interrupted
        text = receipt.exportedText(timeZone: Self.utc)
        #expect(text.contains("Stopped before finishing, for example because Raker quit."))
    }

    @Test("Says why each item was skipped or failed in words that follow \"Skipped:\" and \"Failed:\"")
    func reasonWording() {
        #expect(SkipReason.synced.explanation(appName: { $0 })
            == "synced with iCloud or another provider, so removing it here would remove it everywhere")
        #expect(SkipReason.appRunning(bundleID: "com.example.Editor").explanation(appName: { _ in "Editor" }) == "Editor was open")
        #expect(SkipReason.managedByApp(name: "Photos").explanation(appName: { $0 })
            == "Photos manages it, and removing it here wasn't confirmed")
        #expect(FailureReason.journalUnavailable.explanation == "history could not be saved, so no further items were removed")
        #expect(FailureReason.ioError(code: 5).explanation == "disk error 5")
    }
}
