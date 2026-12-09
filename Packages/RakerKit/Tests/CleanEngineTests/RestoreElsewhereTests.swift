import Darwin
import Foundation
import Persistence
import RakerModel
import Testing
@testable import CleanEngine
@testable import FileSystemKit

/// Putting items back under another name or in a chosen folder. Everything happens in a
/// throwaway folder that plays the home folder and its Trash; nothing touches the real Trash.
@Suite("Putting items back elsewhere")
struct RestoreElsewhereTests {
    /// A cleanup of one file into the sandbox's Trash folder, with the file's first bytes.
    private func trashed(_ sandbox: Sandbox, _ relative: String, journal: JournalStore, bytes: Int = 10_000)
        async throws -> (receipt: CleanupReceipt, item: ExecutedItem)
    {
        let path = try sandbox.file(relative, bytes: bytes)
        let receipt = await sandbox.executor(journal: journal).execute(PlanBuilder.plan(for: [try sandbox.finding(path)], spaceBefore: nil))
        let item = try #require(receipt.items.first)
        guard case .movedToTrash = item.outcome else {
            Issue.record("Expected a move to the Trash, not \(item.outcome)")
            throw CancellationError()
        }
        return (receipt, item)
    }

    private func size(_ path: String) -> Int? {
        var info = stat()
        return lstat(path, &info) == 0 ? Int(info.st_size) : nil
    }

    @Test("Puts an item back under a new name next to where it was, when its place is taken")
    func newNameInOriginalFolder() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let journal = try JournalStore.inMemory()
        let (_, item) = try await trashed(sandbox, "Library/Caches/com.example/report.bin", journal: journal)
        // Something new took the item's place.
        _ = try sandbox.file("Library/Caches/com.example/report.bin", bytes: 5)
        let restorer = Restorer(journal: journal)

        #expect(restorer.restore(item) == .originalLocationTaken)
        #expect(restorer.restore(item, to: .originalFolder(name: "report.bin")) == .destinationTaken)
        #expect(restorer.restore(item, to: .originalFolder(name: "report (from the Trash).bin")) == .restored)

        let folder = sandbox.home + "/Library/Caches/com.example"
        #expect(size(folder + "/report.bin") == 5)
        #expect(size(folder + "/report (from the Trash).bin") == 10_000)
        #expect(sandbox.trashIsEmpty)
        let saved = try #require(try journal.receipts().first?.items.first)
        #expect(saved.restoredPath == folder + "/report (from the Trash).bin")
        #expect(saved.outcomeDescription == "Put back from the Trash under another name")
        #expect(restorer.restore(saved) == .notRestorable)
    }

    @Test("Puts an item back in a folder the person chose, never over anything there")
    func chosenFolder() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let journal = try JournalStore.inMemory()
        let (_, item) = try await trashed(sandbox, "Library/Caches/com.example/data.bin", journal: journal)
        let desktop = sandbox.home + "/Desktop"
        _ = try sandbox.file("Desktop/data.bin", bytes: 7)
        try FileManager.default.createSymbolicLink(atPath: desktop + "/link.bin", withDestinationPath: sandbox.root + "/nowhere")
        let restorer = Restorer(journal: journal)

        // The name is taken there, by a file or even a dangling symlink: nothing is replaced.
        #expect(restorer.restore(item, to: .folder(desktop)) == .destinationTaken)
        #expect(restorer.restore(item, to: .folder(desktop, name: "link.bin")) == .destinationTaken)
        #expect(size(desktop + "/data.bin") == 7)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: desktop + "/link.bin")) == sandbox.root + "/nowhere")
        #expect(!sandbox.trashIsEmpty)

        #expect(restorer.restore(item, to: .folder(desktop, name: "data from the Trash.bin")) == .restored)
        #expect(size(desktop + "/data from the Trash.bin") == 10_000)
        let saved = try #require(try journal.receipts().first?.items.first)
        #expect(saved.restoredPath == desktop + "/data from the Trash.bin")
        #expect(saved.outcomeDescription == "Put back from the Trash in another folder")
    }

    @Test("Keeping both gives the first free name, for one item or a whole cleanup")
    func keepingBoth() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let journal = try JournalStore.inMemory()
        let first = try sandbox.file("Library/Caches/com.example/report.pdf")
        let second = try sandbox.file("Library/Caches/com.example/archive")
        let receipt = await sandbox.executor(journal: journal).execute(
            PlanBuilder.plan(for: [try sandbox.finding(first), try sandbox.finding(second)], spaceBefore: nil))
        let target = sandbox.home + "/Documents"
        for name in ["report.pdf", "report 2.pdf", "archive"] { _ = try sandbox.file("Documents/" + name, bytes: 3) }
        #expect(Restorer.suggestedName(for: receipt.items[0], inFolder: target) == "report 3.pdf")
        #expect(Restorer.suggestedName(for: receipt.items[1]) == "archive")

        let outcomes = Restorer(journal: journal).restoreAll(in: receipt, toFolder: target, keepingBoth: true)

        #expect(outcomes.values.allSatisfy { $0 == .restored })
        for name in ["report.pdf", "report 2.pdf", "archive"] { #expect(size(target + "/" + name) == 3) }
        #expect(size(target + "/report 3.pdf") == 10_000 && size(target + "/archive 2") == 10_000)
        let saved = try #require(try journal.receipt(id: receipt.id))
        #expect(saved.items.map(\.restoredPath) == [target + "/report 3.pdf", target + "/archive 2"])
    }

    @Test("Never puts an item back through a symlink, into a folder that isn't there, or on another disk")
    func refusedDestinations() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let journal = try JournalStore.inMemory()
        let (_, item) = try await trashed(sandbox, "Library/Caches/com.example/data.bin", journal: journal)
        let restorer = Restorer(journal: journal)

        // The item's folder is now a symlink to somewhere else.
        let outside = sandbox.root + "/outside"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try FileManager.default.removeItem(atPath: sandbox.home + "/Library/Caches/com.example")
        try FileManager.default.createSymbolicLink(atPath: sandbox.home + "/Library/Caches/com.example", withDestinationPath: outside)
        #expect(restorer.restore(item) == .destinationUnavailable)
        #expect(restorer.restore(item, to: .originalFolder(name: "other.bin")) == .destinationUnavailable)
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside).isEmpty)

        // A chosen folder that isn't there is never made.
        let missing = sandbox.home + "/Nowhere/Deeper"
        #expect(restorer.restore(item, to: .folder(missing)) == .destinationUnavailable)
        #expect(!sandbox.exists(sandbox.home + "/Nowhere"))

        // Another disk: Raker moves items back, it never copies them. Refused before anything moves.
        #expect(restorer.restore(item, to: .folder("/dev")) == .otherVolume)

        // The Trash itself, or a folder in it, isn't somewhere to put an item back.
        try FileManager.default.createDirectory(atPath: sandbox.trash + "/folder in the Trash", withIntermediateDirectories: true)
        #expect(restorer.restore(item, to: .folder(sandbox.trash), keepingBoth: true) == .destinationUnavailable)
        #expect(restorer.restore(item, to: .folder(sandbox.trash + "/folder in the Trash")) == .destinationUnavailable)
        try FileManager.default.createSymbolicLink(atPath: sandbox.root + "/Trash alias", withDestinationPath: sandbox.trash)
        #expect(restorer.restore(item, to: .folder(sandbox.root + "/Trash alias"), keepingBoth: true) == .destinationUnavailable)

        // Names no file can have.
        for name in ["", ".", "..", "a/b", String(repeating: "x", count: 256)] {
            #expect(restorer.restore(item, to: .originalFolder(name: name)) == .invalidName, "\(name.prefix(8))")
        }
        #expect(!sandbox.trashIsEmpty)
        #expect(try journal.receipts().first?.items.first?.isRestorable == true)

        // A chosen folder reached through a symlink is the folder the person chose: it goes there.
        try FileManager.default.createDirectory(atPath: sandbox.home + "/Real", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: sandbox.home + "/Alias", withDestinationPath: sandbox.home + "/Real")
        #expect(restorer.restore(item, to: .folder(sandbox.home + "/Alias")) == .restored)
        #expect(size(sandbox.home + "/Real/data.bin") == 10_000)
        #expect(try journal.receipts().first?.items.first?.restoredPath == sandbox.home + "/Real/data.bin")
    }

    @Test("Makes the item's own folder again when it's gone")
    func remakesOriginalFolder() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let journal = try JournalStore.inMemory()
        let (_, item) = try await trashed(sandbox, "Library/Caches/com.example/nested/data.bin", journal: journal)
        try FileManager.default.removeItem(atPath: sandbox.home + "/Library/Caches/com.example")

        #expect(Restorer(journal: journal).restore(item) == .restored)
        #expect(size(sandbox.home + "/Library/Caches/com.example/nested/data.bin") == 10_000)
        #expect(try journal.receipts().first?.items.first?.restoredPath == nil)
    }

    @Test("Puts nothing back while its cleanup runs, or while Raker empties that Trash")
    func waitsForCleanupsAndEmptying() async throws {
        let trash = try TrashSandbox()
        defer { trash.remove() }
        let journal = try JournalStore.inMemory()
        let cache = try trash.sandbox.file("Library/Caches/com.example/cache.bin")
        let receipt = try await trash.cleanup([cache], journal: journal)
        let item = try #require(receipt.items.first)
        let restorer = Restorer(journal: journal)

        var running = receipt
        running.state = .running
        #expect(restorer.restore(item, of: running) == .cleanupRunning)
        #expect(restorer.restore(item, of: running, to: .folder(trash.home)) == .cleanupRunning)

        // An emptying of the same Trash holds it until it's done.
        do {
            let emptying = try OpenTrashFolder.open(try trash.homeLocation.list()).get()
            let busy = restorer.restore(item, of: receipt, to: .folder(trash.home))
            withExtendedLifetime(emptying) {}
            #expect(busy == .trashBusy)
            #expect(!trash.exists(cache) && trash.contents(of: trash.homeTrash).count == 1)
        }

        #expect(restorer.restore(item, of: receipt) == .restored)
        #expect(trash.exists(cache))
        // One already back isn't offered again, nor is an item of another cleanup.
        let saved = try #require(try journal.receipt(id: receipt.id))
        #expect(restorer.restore(saved.items[0], of: saved) == .notRestorable)
        let stranger = ExecutedItem(findingID: "x", path: cache, destination: .trash, size: item.size,
                                    outcome: .movedToTrash(trashPath: trash.homeTrash + "/x"))
        #expect(restorer.restore(stranger, of: saved) == .notRestorable)
    }

    @Test("Numbers names the way Finder keeps both, and knows which names a file can have")
    func names() {
        #expect(PutBack.numbered("report.pdf", 1) == "report.pdf")
        #expect(PutBack.numbered("report.pdf", 2) == "report 2.pdf")
        #expect(PutBack.numbered("backup.tar.gz", 3) == "backup.tar 3.gz")
        #expect(PutBack.numbered("archive", 2) == "archive 2")
        #expect(PutBack.numbered(".hidden", 2) == ".hidden 2")
        #expect(PutBack.isValidName(String(repeating: "é", count: 127)))
        #expect(!PutBack.isValidName(String(repeating: "é", count: 128)))
        #expect(!PutBack.isValidName("nul\0name"))
    }
}
