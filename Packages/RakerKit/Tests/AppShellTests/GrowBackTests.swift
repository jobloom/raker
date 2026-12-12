import FileSystemKit
import Foundation
import Persistence
import RakerFoundation
import RakerModel
import ScanEngine
import Testing
@testable import AppShell

@Suite("Grow-back in History", .serialized)
@MainActor
struct GrowBackTests {
    private func item(_ path: String, _ bytes: UInt64, _ outcome: ItemOutcome, restoredAt: Date? = nil) -> ExecutedItem {
        ExecutedItem(findingID: "test:" + path, path: path, destination: outcome == .deleted ? .delete : .trash,
                     size: SizeEstimate(logical: bytes, allocated: bytes, reclaimable: bytes), outcome: outcome,
                     restoredAt: restoredAt)
    }

    @Test("A receipt shows how much of what it removed has come back where it was, from the saved scans made after it")
    func growBack() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-growback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base.appendingPathComponent("folder"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let folder = try FileStatus.resolvedPath(base.appendingPathComponent("folder").path)
        // What came back since the cleanup: the cache it emptied, refilled.
        for (path, bytes) in [("Caches/app/data.bin", 3_000_000), ("Logs/today.log", 2_000_000)] {
            let url = URL(fileURLWithPath: folder + "/" + path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 0x47, count: bytes).write(to: url)
        }
        let savedScans = SavedScansModel(database: try AppDatabase.inMemory(), directory: base.appendingPathComponent("Snapshots"))
        savedScans.minimumBytes = 1_000_000

        // An hour ago a cleanup moved the cache to the Trash and deleted an old disk image; it also
        // moved a folder that has been put back since, skipped one item, and removed one elsewhere.
        let anHourAgo = Date().addingTimeInterval(-3_600)
        let cleanup = CleanupReceipt(
            id: UUID(), startedAt: anHourAgo.addingTimeInterval(-60), finishedAt: anHourAgo,
            items: [
                item(folder + "/Caches/app", 8_000_000, .movedToTrash(trashPath: "/trash/app")),
                // Another rule's item inside it, removed too: the folder counts once, with it.
                item(folder + "/Caches/app/data.bin", 1_000_000, .deleted),
                item(folder + "/old.iso", 3_000_000, .deleted),
                item(folder + "/Restored", 1_000_000, .movedToTrash(trashPath: "/trash/Restored"), restoredAt: anHourAgo),
                item(folder + "/Open", 1_000_000, .skipped(.appRunning(bundleID: "com.example.App"))),
                item("/elsewhere/thing", 500_000, .movedToTrash(trashPath: "/trash/thing")),
            ],
            spaceBefore: nil, spaceAfter: nil)
        // A cleanup after the saved scan: nothing since shows what came back.
        let later = CleanupReceipt(
            id: UUID(), startedAt: Date().addingTimeInterval(3_500), finishedAt: Date().addingTimeInterval(3_600),
            items: [item(folder + "/Logs", 2_000_000, .deleted)], spaceBefore: nil, spaceAfter: nil)
        let running = CleanupReceipt(
            id: UUID(), startedAt: anHourAgo, finishedAt: anHourAgo, items: [item(folder + "/Logs", 2_000_000, .deleted)],
            spaceBefore: nil, spaceAfter: nil, state: .running)

        let report = try await ScanEngine().scan(ScanScope(path: folder))
        await savedScans.save(report)
        await savedScans.refreshGrowBack(for: [cleanup, later, running])

        let back = try #require(savedScans.growBack[cleanup.id])
        // The cache, the disk image and the item elsewhere: not the one put back, nor the skipped one.
        #expect(back.removedItems == 3)
        #expect(back.removedBytes == 8_000_000 + 3_000_000 + 500_000)
        #expect(back.coveredItems == 2)
        #expect(back.notRecorded == 1)
        let cache = try #require(report.tree.index(ofPath: folder + "/Caches/app"))
        #expect(back.cameBack == report.tree.allocatedSize(of: cache))
        #expect(back.cameBack >= 3_000_000)
        #expect(back.folder == folder)
        #expect(back.threshold == 1_000_000)
        #expect(back.asOf == savedScans.scans.first?.capturedAt)

        let none = try #require(savedScans.growBack[later.id])
        #expect(none.coveredItems == 0 && none.cameBack == 0 && none.asOf == nil)
        #expect(savedScans.growBack[running.id] == nil)

        // A cache that filled up again can hold more than was removed from it.
        let refilled = SavedScansModel.GrowBack(removedBytes: 1_000_000, removedItems: 1, cameBack: 5_000_000, coveredItems: 1,
                                                notRecorded: 0, threshold: 1, asOf: Date(), folder: folder)
        #expect(GrowBackRow(growBack: refilled).headline.hasPrefix("More has come back than it removed"))

        // The words under each receipt.
        let row = GrowBackRow(growBack: back)
        #expect(row.headline == "\(ByteCount(back.cameBack).formatted) of the \(ByteCount(11_500_000).formatted) it removed has come back")
        #expect(row.detail.contains("1 item isn't there"))
        #expect(row.detail.contains("1 item isn't in a later saved scan"))
        #expect(GrowBackRow(growBack: none).headline == "What came back isn't known yet")
    }
}
