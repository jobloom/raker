import FileSystemKit
import Foundation
import Persistence
import RakerFoundation
import RakerModel

/// Empties one Trash for good, item by item. Nothing it deletes can be put back, so the app says
/// "permanently" before asking, and every step is checked and recorded:
///
/// - Nothing is deleted while a cleanup is running, or without a journal to record it in.
/// - Only the items in the listing the person saw are deleted, each only while the entry with
///   its name is still that item: the same device and inode, and for a file the same size and
///   modification time. Anything put in the Trash after the listing stays.
/// - The Trash folder must still be the one listed. Items are deleted through it, held open and
///   locked, so a Trash swapped for a symlink or another folder is never acted on, and Raker
///   never empties a Trash while putting something back from it. Symlinks are removed, never
///   followed, nothing on another volume is touched, and an item that leaves the Trash meanwhile
///   is left with whatever it still holds.
/// - The emptying is saved before anything is deleted. Each cleanup item that goes with it is
///   marked expired as it goes, so History stops offering to put it back; a journal error stops
///   the emptying before the next item.
/// - Free space on the Trash's volume is read before and after: the observed change, and for the
///   home folder's Trash the second reading on each receipt whose items went.
public struct TrashEmptier: Sendable {
    public struct Progress: Sendable, Hashable {
        public var completed: Int
        public var total: Int
        public var currentName: String?
    }

    private let journal: (any TrashJournaling)?
    private let now: @Sendable () -> Date
    private let readSpace: @Sendable (String) -> VolumeSpace?

    /// - Parameter readSpace: Reads the free space of the volume that holds a path.
    public init(
        journal: (any TrashJournaling)?,
        now: @escaping @Sendable () -> Date = { Date() },
        readSpace: @escaping @Sendable (String) -> VolumeSpace? = { try? VolumeInfo.space(containing: $0) }
    ) {
        self.journal = journal
        self.now = now
        self.readSpace = readSpace
    }

    /// Empties the items of `listing` from their Trash and returns what happened to each.
    public func empty(
        _ listing: TrashListing,
        onProgress: @escaping @Sendable (Progress) -> Void = { _ in }
    ) async -> TrashEmptyingReport {
        await withCheckedContinuation { continuation in
            // Removal blocks on file system calls, so it gets its own thread, with room for
            // deep folders.
            let thread = Thread {
                continuation.resume(returning: emptyBlocking(listing, onProgress: onProgress))
            }
            thread.name = "Raker emptying the Trash"
            thread.qualityOfService = .userInitiated
            thread.stackSize = 8 << 20
            thread.start()
        }
    }

    func emptyBlocking(_ listing: TrashListing, onProgress: (Progress) -> Void) -> TrashEmptyingReport {
        let startedAt = now()
        var report = TrashEmptyingReport(location: listing.location, startedAt: startedAt, items: listing.items)
        func refuse(_ refusal: TrashEmptyingReport.Refusal) -> TrashEmptyingReport {
            Log.clean.info("Emptying the Trash was refused: \(String(describing: refusal), privacy: .public)")
            report.refusal = refusal
            report.finishedAt = now()
            return report
        }
        guard !listing.items.isEmpty else { return report }
        guard let journal else { return refuse(.journalUnavailable) }

        // The folder listed, held open and locked from here on.
        let trash: OpenTrashFolder
        switch OpenTrashFolder.open(listing) {
        case .success(let opened): trash = opened
        case .failure(.busy): return refuse(.trashBusy)
        case .failure(.changed), .failure(.notAFolder), .failure(.missing): return refuse(.trashChanged)
        case .failure(.accessDenied): return refuse(.accessDenied)
        case .failure(.ioError(let code)): return refuse(.ioError(code))
        }
        // Asked once the Trash is locked, right before anything goes. A cleanup that starts
        // after this only adds items the listing doesn't have.
        let entries: [JournaledTrashItem]
        do {
            guard try journal.runningCleanups().isEmpty else { return refuse(.cleanupRunning) }
            entries = try journal.itemsInTrash()
        } catch {
            return refuse(.journalUnavailable)
        }
        let matcher = JournalMatcher(entries, trashFolder: listing.location.path)

        report.spaceBefore = readSpace(listing.location.path)
        var emptying = TrashEmptying(trashPath: listing.location.path, isHomeTrash: listing.location.kind == .home,
                                     startedAt: startedAt, spaceBefore: report.spaceBefore)
        do {
            try journal.beginTrashEmptying(emptying)
        } catch {
            return refuse(.journalUnavailable)
        }

        for (index, item) in listing.items.enumerated() {
            onProgress(Progress(completed: index, total: listing.items.count, currentName: item.name))
            switch trash.removePermanently(item) {
            case .removed(_, let bytes):
                report.items[index].outcome = .deleted
                report.items[index].freedBytes = bytes
                emptying.removedItemCount += 1
                emptying.removedBytes &+= bytes
                let expiring = matcher.entries(takenBy: item)
                guard !expiring.isEmpty else { continue }
                do {
                    try journal.markEmptied(itemIDs: expiring, by: emptying.id, at: now())
                    report.expiredEntryCount += expiring.count
                } catch {
                    // The item is gone and History will find it missing; stop before the next one.
                    Log.clean.error("Emptying the Trash stopped because history could not be updated")
                    report.stoppedBecauseJournalFailed = true
                }
            case .gone:
                report.items[index].outcome = .alreadyGone
            case .changed:
                report.items[index].outcome = .changedSinceListing
            case .failed(let error, _, let bytes):
                report.items[index].outcome = .failed(TrashEmptyingReport.Failure(error))
                report.items[index].freedBytes = bytes
                emptying.removedBytes &+= bytes
            }
            if report.stoppedBecauseJournalFailed { break }
        }

        report.spaceAfter = readSpace(listing.location.path)
        report.finishedAt = now()
        emptying.finishedAt = report.finishedAt
        emptying.spaceAfter = report.spaceAfter
        do {
            try journal.finishTrashEmptying(emptying)
        } catch {
            Log.clean.error("Couldn't save the end of emptying the Trash: \(error.localizedDescription, privacy: .public)")
        }
        onProgress(Progress(completed: listing.items.count, total: listing.items.count, currentName: nil))
        return report
    }
}

/// What emptying a Trash did.
public struct TrashEmptyingReport: Sendable {
    /// Why nothing was deleted at all.
    public enum Refusal: Sendable, Hashable {
        /// A cleanup is running: its items may still be on their way to the Trash.
        case cleanupRunning
        /// History couldn't be read or saved, so nothing could be recorded.
        case journalUnavailable
        /// Raker is already emptying this Trash, or putting something back from it.
        case trashBusy
        /// The Trash folder isn't the one listed any more, or isn't a real folder: list it again.
        case trashChanged
        /// macOS keeps the Trash private: Raker needs Full Disk Access.
        case accessDenied
        case ioError(Int32)
    }

    /// Why part of an item stayed.
    public enum Failure: Sendable, Hashable {
        case permissionDenied
        /// Locked with the immutable or append-only flag, which Raker never clears.
        case locked
        /// Part of it is on another volume.
        case crossesVolume
        /// Something inside it changed while it was being deleted, or it left the Trash.
        case changedWhileDeleting
        case ioError(Int32)

        init(_ error: RemovalError) {
            switch error {
            case .permissionDenied: self = .permissionDenied
            case .locked: self = .locked
            case .crossesVolume: self = .crossesVolume
            case .changedDuringRemoval, .symlinkInPath, .notFound, .invalidPath: self = .changedWhileDeleting
            case .ioError(_, let code): self = .ioError(code)
            }
        }
    }

    public enum Outcome: Sendable, Hashable {
        /// Deleted for good.
        case deleted
        /// Not in the Trash any more when Raker reached it, for example put back in Finder.
        case alreadyGone
        /// Another item took its name, or it changed, since the listing: it stays in the Trash.
        case changedSinceListing
        /// Part of it couldn't be deleted. What went before stays gone; the rest is in the Trash.
        case failed(Failure)
        /// Raker didn't reach it: it stays in the Trash.
        case notReached
    }

    public struct Item: Sendable, Hashable, Identifiable {
        public var item: TrashItem
        public var outcome: Outcome
        /// Space its removal released; for a failed one, what went before it stopped.
        public var freedBytes: UInt64

        public var id: String { item.name }
    }

    public var location: TrashLocation
    /// Set when nothing was deleted, and why.
    public var refusal: Refusal?
    /// History couldn't record an item that went, so the items after it weren't reached.
    public var stoppedBecauseJournalFailed = false
    public var startedAt: Date
    public var finishedAt: Date
    public var items: [Item]
    /// Free space on the Trash's volume right before and right after.
    public var spaceBefore: VolumeSpace?
    public var spaceAfter: VolumeSpace?
    /// Cleanup items in History that went with the Trash and can't be put back any more.
    public var expiredEntryCount = 0

    init(location: TrashLocation, startedAt: Date, items: [TrashItem]) {
        self.location = location
        self.startedAt = startedAt
        finishedAt = startedAt
        self.items = items.map { Item(item: $0, outcome: .notReached, freedBytes: 0) }
    }

    /// Items deleted for good.
    public var deletedCount: Int { items.filter { $0.outcome == .deleted }.count }

    /// Space the deletions released, counting a hard-linked file only when its last link went.
    public var freedBytes: UInt64 { items.reduce(0) { $0 &+ $1.freedBytes } }

    /// The change in free space on the Trash's volume; positive means space was freed. Other
    /// activity on the Mac and local snapshots affect it too.
    public var observedChange: Int64? {
        guard let before = spaceBefore, let after = spaceAfter else { return nil }
        return Int64(clamping: after.free) - Int64(clamping: before.free)
    }
}

/// Which journal entries an item deleted from a Trash takes with it, among the entries whose
/// Trash path is in that Trash: the entries that recorded its device and inode; entries from
/// before Raker kept identities that recorded its name; and, for a folder, entries inside it.
/// An entry that recorded another device and inode under the same name is a different item that
/// was already gone, and is left for History to find missing.
struct JournalMatcher {
    private var byIdentity: [ItemIdentity: [UUID]] = [:]
    private var byNameWithoutIdentity: [String: [UUID]] = [:]
    private var insideByName: [String: [UUID]] = [:]

    init(_ entries: [JournaledTrashItem], trashFolder: String) {
        let prefix = trashFolder.hasSuffix("/") ? trashFolder : trashFolder + "/"
        for entry in entries where entry.trashPath.hasPrefix(prefix) {
            let rest = entry.trashPath.dropFirst(prefix.count)
            guard let top = rest.split(separator: "/", maxSplits: 1).first.map(String.init), !top.isEmpty else { continue }
            if rest.count > top.count {
                insideByName[top, default: []].append(entry.itemID)
            } else if let identity = entry.trashedIdentity {
                byIdentity[identity, default: []].append(entry.itemID)
            } else {
                byNameWithoutIdentity[top, default: []].append(entry.itemID)
            }
        }
    }

    func entries(takenBy item: TrashItem) -> [UUID] {
        var ids = byIdentity[ItemIdentity(device: item.identity.device, inode: item.identity.inode)] ?? []
        ids += byNameWithoutIdentity[item.name] ?? []
        if item.kind == .directory { ids += insideByName[item.name] ?? [] }
        return ids
    }
}
