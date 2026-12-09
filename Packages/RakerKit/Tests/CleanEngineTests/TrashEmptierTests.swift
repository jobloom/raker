import Darwin
import Foundation
import Persistence
import RakerModel
import Testing
@testable import CleanEngine
@testable import FileSystemKit

/// A throwaway folder that plays a home folder with its `.Trash`, a mounted volume with its
/// `.Trashes/<uid>`, and a folder outside both. Nothing here reads or changes the real Trash.
struct TrashSandbox {
    let sandbox: Sandbox
    var home: String { sandbox.home }
    var homeTrash: String { home + "/.Trash" }
    var volume: String { sandbox.root + "/Volumes/Backup" }
    var volumeTrash: String { volume + "/.Trashes/\(getuid())" }
    var outside: String { sandbox.root + "/outside" }

    init() throws {
        sandbox = try Sandbox()
        for folder in [homeTrash, volumeTrash, outside] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
    }

    var locations: [TrashLocation] {
        TrashLocations.locations(homeDirectory: home, volumes: [.init(path: volume, name: "Backup")])
    }

    var homeLocation: TrashLocation { locations[0] }
    var volumeLocation: TrashLocation { locations[1] }

    @discardableResult
    func file(_ path: String, bytes: Int = 1_000) throws -> String {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: bytes).write(to: URL(fileURLWithPath: path))
        return path
    }

    func exists(_ path: String) -> Bool { sandbox.exists(path) }

    func contents(of folder: String) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
    }

    /// Runs a cleanup of these files into the home folder's Trash, as `trashItem` would.
    func cleanup(_ paths: [String], journal: JournalStore) async throws -> CleanupReceipt {
        let executor = CleanupExecutor(homeDirectory: home, trash: FolderTrash(folder: homeTrash), apps: FakeApps(),
                                       journal: journal, volumePath: sandbox.root)
        let plan = PlanBuilder.plan(for: try paths.map { try sandbox.finding($0) }, spaceBefore: nil)
        let receipt = await executor.execute(plan)
        #expect(receipt.items.allSatisfy { if case .movedToTrash = $0.outcome { true } else { false } })
        return receipt
    }

    func remove() {
        sandbox.remove()
    }
}

/// A journal that fails where it's told to.
private final class FailingTrashJournal: TrashJournaling, @unchecked Sendable {
    struct Broken: Error {}
    let store: JournalStore
    var failsToBegin = false
    var failsToMark = false

    init(store: JournalStore) { self.store = store }

    func runningCleanups() throws -> [UUID] { try store.runningCleanups() }
    func itemsInTrash() throws -> [JournaledTrashItem] { try store.itemsInTrash() }
    func beginTrashEmptying(_ emptying: TrashEmptying) throws {
        if failsToBegin { throw Broken() }
        try store.beginTrashEmptying(emptying)
    }
    func markEmptied(itemIDs: [UUID], by emptyingID: UUID, at date: Date) throws {
        if failsToMark { throw Broken() }
        try store.markEmptied(itemIDs: itemIDs, by: emptyingID, at: date)
    }
    func finishTrashEmptying(_ emptying: TrashEmptying) throws { try store.finishTrashEmptying(emptying) }
}

@Suite("Emptying the Trash")
struct TrashEmptierTests {
    @Test("Deletes only the items listed, and their cleanup entries expire")
    func emptiesListedItems() async throws {
        let trash = try TrashSandbox()
        defer { trash.remove() }
        let journal = try JournalStore.inMemory()
        let first = try trash.sandbox.file("Library/Caches/com.example/first.bin", bytes: 20_000)
        let second = try trash.sandbox.file("Library/Caches/com.example/second.bin", bytes: 30_000)
        let receipt = try await trash.cleanup([first, second], journal: journal)
        // Something trashed in Finder, and a folder.
        try trash.file(trash.homeTrash + "/old download.dmg", bytes: 50_000)
        try trash.file(trash.homeTrash + "/project/notes.txt")
        let listing = try trash.homeLocation.list()
        #expect(listing.items.count == 4)

        // Trashed after the listing was made: not in it, so it stays.
        try trash.file(trash.homeTrash + "/added later.txt")
        let progress = ProgressLog()
        let report = await TrashEmptier(journal: journal).empty(listing) { progress.append($0) }

        #expect(report.refusal == nil && !report.stoppedBecauseJournalFailed)
        #expect(report.items.allSatisfy { $0.outcome == .deleted })
        #expect(report.deletedCount == 4 && report.freedBytes >= 100_000)
        #expect(report.expiredEntryCount == 2)
        #expect(report.spaceBefore != nil && report.spaceAfter != nil && report.observedChange != nil)
        #expect(trash.contents(of: trash.homeTrash) == ["added later.txt"])
        #expect(progress.values.last == TrashEmptier.Progress(completed: 4, total: 4, currentName: nil))

        // History: both items went with the Trash and can't be put back; the receipt has its
        // second reading, and the emptying is recorded.
        let saved = try #require(try journal.receipt(id: receipt.id))
        #expect(saved.items.allSatisfy { $0.wasEmptiedFromTrash && !$0.isRestorable })
        #expect(saved.items.allSatisfy { $0.outcomeDescription == CleanupReceipt.emptiedFromTrashTitle })
        #expect(saved.emptiedFromTrash.count == 2)
        #expect(saved.spaceAfterEmptyingTrash == report.spaceAfter && saved.trashEmptiedAt != nil)
        #expect(Restorer(journal: journal).restoreAll(in: saved).isEmpty)
        let emptying = try #require(try journal.trashEmptyings().first)
        #expect(emptying.trashPath == trash.homeTrash && emptying.isHomeTrash)
        #expect(emptying.removedItemCount == 4 && emptying.finishedAt != nil)
        #expect(try journal.itemsInTrash().isEmpty)
    }

    @Test("An item swapped for another since the listing stays, and so does its replacement")
    func swappedItem() async throws {
        let trash = try TrashSandbox()
        defer { trash.remove() }
        let journal = try JournalStore.inMemory()
        let cache = try trash.sandbox.file("Library/Caches/com.example/cache.bin")
        let receipt = try await trash.cleanup([cache], journal: journal)
        guard case .movedToTrash(let trashPath) = try #require(receipt.items.first).outcome else { return }
        try trash.file(trash.homeTrash + "/kept.txt")
        let listing = try trash.homeLocation.list()

        // The listed item is put back in Finder and a different file takes its name.
        try FileManager.default.moveItem(atPath: trashPath, toPath: cache)
        try trash.file(trash.outside + "/newcomer.bin", bytes: 5_000)
        #expect(rename(trash.outside + "/newcomer.bin", trashPath) == 0)
        // And a listed file changes in place, keeping its inode.
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: trash.homeTrash + "/kept.txt"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([1]))
        try handle.close()

        let report = await TrashEmptier(journal: journal).empty(listing)

        #expect(report.items.map(\.outcome) == [.changedSinceListing, .changedSinceListing])
        #expect(trash.exists(trashPath) && trash.exists(trash.homeTrash + "/kept.txt") && trash.exists(cache))
        #expect(report.expiredEntryCount == 0)
        // The cleanup's entry didn't expire: Raker didn't delete its item.
        #expect(try journal.receipt(id: receipt.id)?.items.first?.expiredAt == nil)
    }

    @Test("Symlinks in the Trash go as links: what they point to outside stays")
    func symlinksPointingOutside() async throws {
        let trash = try TrashSandbox()
        defer { trash.remove() }
        try trash.file(trash.outside + "/Documents/thesis.pdf", bytes: 2_000)
        try FileManager.default.createSymbolicLink(atPath: trash.homeTrash + "/link to Documents",
                                                   withDestinationPath: trash.outside + "/Documents")
        try FileManager.default.createSymbolicLink(atPath: trash.homeTrash + "/link to thesis",
                                                   withDestinationPath: trash.outside + "/Documents/thesis.pdf")
        try trash.file(trash.homeTrash + "/folder/inner.txt")
        try FileManager.default.createSymbolicLink(atPath: trash.homeTrash + "/folder/link to Documents",
                                                   withDestinationPath: trash.outside + "/Documents")
        let listing = try trash.homeLocation.list()

        let report = await TrashEmptier(journal: try JournalStore.inMemory()).empty(listing)

        #expect(report.deletedCount == 3)
        #expect(trash.contents(of: trash.homeTrash).isEmpty)
        #expect(trash.exists(trash.outside + "/Documents/thesis.pdf"))
        #expect(trash.contents(of: trash.outside + "/Documents") == ["thesis.pdf"])
    }

    @Test("Refuses while a cleanup is running, deleting nothing")
    func refusesWhileCleanupRuns() async throws {
        let trash = try TrashSandbox()
        defer { trash.remove() }
        let journal = try JournalStore.inMemory()
        try trash.file(trash.homeTrash + "/item.bin")
        let listing = try trash.homeLocation.list()
        // A cleanup saved its plan and is still working through it.
        let running = CleanupReceipt(id: UUID(), startedAt: Date(), finishedAt: Date(), items: [
            ExecutedItem(findingID: "a", path: trash.home + "/Library/Caches/a", destination: .trash,
                         size: SizeEstimate(logical: 1, allocated: 1, reclaimable: 1), outcome: .interrupted),
        ], spaceBefore: nil, spaceAfter: nil)
        try journal.save(running)

        let refused = await TrashEmptier(journal: journal).empty(listing)
        #expect(refused.refusal == .cleanupRunning)
        #expect(refused.items.allSatisfy { $0.outcome == .notReached })
        #expect(trash.exists(trash.homeTrash + "/item.bin"))
        #expect(try journal.trashEmptyings().isEmpty)

        try journal.finish(running)
        let emptied = await TrashEmptier(journal: journal).empty(listing)
        #expect(emptied.refusal == nil && emptied.deletedCount == 1)
    }

    @Test("Refuses without a journal to record it in, deleting nothing")
    func refusesWithoutJournal() async throws {
        let trash = try TrashSandbox()
        defer { trash.remove() }
        try trash.file(trash.homeTrash + "/item.bin")
        let listing = try trash.homeLocation.list()

        #expect(await TrashEmptier(journal: nil).empty(listing).refusal == .journalUnavailable)
        let broken = FailingTrashJournal(store: try JournalStore.inMemory())
        broken.failsToBegin = true
        #expect(await TrashEmptier(journal: broken).empty(listing).refusal == .journalUnavailable)
        #expect(trash.exists(trash.homeTrash + "/item.bin"))
    }

    @Test("Stops before the next item when History can't record one that went")
    func stopsAtJournalError() async throws {
        let trash = try TrashSandbox()
        defer { trash.remove() }
        let store = try JournalStore.inMemory()
        let cache = try trash.sandbox.file("Library/Caches/com.example/cache.bin", bytes: 90_000)
        _ = try await trash.cleanup([cache], journal: store)
        try trash.file(trash.homeTrash + "/smaller.bin", bytes: 1_000)
        try trash.file(trash.homeTrash + "/smallest.bin", bytes: 10)
        let listing = try trash.homeLocation.list()
        let journal = FailingTrashJournal(store: store)
        journal.failsToMark = true

        let report = await TrashEmptier(journal: journal).empty(listing)

        // Largest first: the cleanup's item goes, its entry can't be marked, and nothing else is touched.
        #expect(report.stoppedBecauseJournalFailed)
        #expect(report.items.map(\.outcome) == [.deleted, .notReached, .notReached])
        #expect(trash.contents(of: trash.homeTrash) == ["smaller.bin", "smallest.bin"])
        #expect(try store.trashEmptyings().first?.finishedAt != nil)
    }

    @Test("Refuses a Trash folder replaced since the listing, or turned into a symlink")
    func replacedTrashFolder() async throws {
        let trash = try TrashSandbox()
        defer { trash.remove() }
        let journal = try JournalStore.inMemory()
        try trash.file(trash.homeTrash + "/item.bin")
        let listing = try trash.homeLocation.list()

        // Another folder now has the Trash's place, holding an item with the same name.
        try FileManager.default.moveItem(atPath: trash.homeTrash, toPath: trash.outside + "/old Trash")
        try trash.file(trash.homeTrash + "/item.bin")
        #expect(await TrashEmptier(journal: journal).empty(listing).refusal == .trashChanged)
        #expect(trash.exists(trash.homeTrash + "/item.bin") && trash.exists(trash.outside + "/old Trash/item.bin"))

        // A symlink to the very folder that was listed.
        try FileManager.default.removeItem(atPath: trash.homeTrash)
        try FileManager.default.createSymbolicLink(atPath: trash.homeTrash, withDestinationPath: trash.outside + "/old Trash")
        #expect(await TrashEmptier(journal: journal).empty(listing).refusal == .trashChanged)
        #expect(trash.exists(trash.outside + "/old Trash/item.bin"))
        #expect(try journal.trashEmptyings().isEmpty)
    }

    @Test("Empties only the Trash listed: another volume's, then the home folder's untouched")
    func oneTrashOnly() async throws {
        let trash = try TrashSandbox()
        defer { trash.remove() }
        let journal = try JournalStore.inMemory()
        let cache = try trash.sandbox.file("Library/Caches/com.example/cache.bin")
        let receipt = try await trash.cleanup([cache], journal: journal)
        try trash.file(trash.volumeTrash + "/backup.sparsebundle/band.0", bytes: 4_000)
        try trash.file(trash.volumeTrash + "/notes.txt")
        #expect(trash.locations.map(\.path) == [trash.homeTrash, trash.volumeTrash])

        let report = await TrashEmptier(journal: journal).empty(try trash.volumeLocation.list())

        #expect(report.deletedCount == 2 && report.expiredEntryCount == 0)
        #expect(trash.contents(of: trash.volumeTrash).isEmpty)
        #expect(trash.contents(of: trash.homeTrash).count == 1)
        let emptying = try #require(try journal.trashEmptyings().first)
        #expect(!emptying.isHomeTrash && emptying.trashPath == trash.volumeTrash)
        // Another disk's reading is never a receipt's second reading.
        let saved = try #require(try journal.receipt(id: receipt.id))
        #expect(saved.spaceAfterEmptyingTrash == nil && saved.items.allSatisfy { $0.isRestorable })
    }

    @Test("Refuses while Raker is putting something back from the same Trash")
    func refusesWhileTrashBusy() async throws {
        let trash = try TrashSandbox()
        defer { trash.remove() }
        try trash.file(trash.homeTrash + "/item.bin")
        let listing = try trash.homeLocation.list()
        do {
            let held = try OpenTrashFolder.open(listing).get()
            let report = await TrashEmptier(journal: try JournalStore.inMemory()).empty(listing)
            withExtendedLifetime(held) {}
            #expect(report.refusal == .trashBusy)
            #expect(trash.exists(trash.homeTrash + "/item.bin"))
        }
        // Once it's let go, the Trash can be emptied.
        #expect(await TrashEmptier(journal: try JournalStore.inMemory()).empty(listing).deletedCount == 1)
    }

    @Test("A locked file is reported and left locked, and the rest goes")
    func lockedItem() async throws {
        let trash = try TrashSandbox()
        defer {
            chflags(trash.homeTrash + "/folder/locked.txt", 0)
            trash.remove()
        }
        try trash.file(trash.homeTrash + "/folder/locked.txt")
        try trash.file(trash.homeTrash + "/other.bin")
        try #require(chflags(trash.homeTrash + "/folder/locked.txt", UInt32(UF_IMMUTABLE)) == 0)
        let listing = try trash.homeLocation.list()

        let report = await TrashEmptier(journal: try JournalStore.inMemory()).empty(listing)

        let outcomes = Dictionary(uniqueKeysWithValues: report.items.map { ($0.item.name, $0.outcome) })
        #expect(outcomes["folder"] == .failed(.locked))
        #expect(outcomes["other.bin"] == .deleted)
        #expect(trash.exists(trash.homeTrash + "/folder/locked.txt"))
        var info = stat()
        #expect(lstat(trash.homeTrash + "/folder/locked.txt", &info) == 0 && info.st_flags & UInt32(UF_IMMUTABLE) != 0)
    }

    @Test("An empty Trash, or one that doesn't exist, needs nothing")
    func emptyTrash() async throws {
        let trash = try TrashSandbox()
        defer { trash.remove() }
        try FileManager.default.removeItem(atPath: trash.homeTrash)
        let report = await TrashEmptier(journal: nil).empty(try trash.homeLocation.list())
        #expect(report.refusal == nil && report.items.isEmpty)
    }

    @Test("An emptied item takes with it the entries that recorded it, its name from before identities, and what's inside it")
    func journalMatching() {
        let folder = "/Users/alex/.Trash"
        func entry(_ path: String, _ inode: UInt64?) -> JournaledTrashItem {
            JournaledTrashItem(cleanupID: UUID(), itemID: UUID(), trashPath: path,
                               trashedIdentity: inode.map { ItemIdentity(device: 7, inode: $0) })
        }
        let same = entry(folder + "/report.pdf", 10)
        let renamedInTrash = entry(folder + "/old name.pdf", 10)
        let legacy = entry(folder + "/report.pdf", nil)
        let otherItemSameName = entry(folder + "/report.pdf", 11)
        let inside = entry(folder + "/project/notes.txt", 12)
        let otherTrash = entry("/Volumes/Backup/.Trashes/501/report.pdf", 10)
        let lookalike = entry("/Users/alex/.Trash-old/report.pdf", 10)
        let matcher = JournalMatcher([same, renamedInTrash, legacy, otherItemSameName, inside, otherTrash, lookalike],
                                     trashFolder: folder)
        func item(_ name: String, _ inode: UInt64, _ kind: EntryKind) -> TrashItem {
            TrashItem(name: name, identity: FileIdentity(device: 7, inode: inode, size: 1, modificationTime: 0), kind: kind,
                      size: .zero, contentCount: 0, isComplete: true)
        }

        #expect(Set(matcher.entries(takenBy: item("report.pdf", 10, .file))) == [same.itemID, renamedInTrash.itemID, legacy.itemID])
        #expect(Set(matcher.entries(takenBy: item("project", 20, .directory))) == [inside.itemID])
        #expect(matcher.entries(takenBy: item("project", 20, .file)).isEmpty)
        #expect(matcher.entries(takenBy: item("unrelated", 30, .file)).isEmpty)
    }
}

/// Collects progress reports from the emptier's thread.
private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var reports: [TrashEmptier.Progress] = []

    func append(_ progress: TrashEmptier.Progress) {
        lock.withLock { reports.append(progress) }
    }

    var values: [TrashEmptier.Progress] {
        lock.withLock { reports }
    }
}
