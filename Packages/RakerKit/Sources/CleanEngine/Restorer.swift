import Darwin
import FileSystemKit
import Foundation
import Persistence
import RakerModel

/// Puts items back from the Trash, using the journal's record of where they came from.
public struct Restorer: Sendable {
    public enum Outcome: Sendable, Hashable {
        case restored
        /// The item didn't go to the Trash, or was already put back.
        case notRestorable
        /// The item is no longer in the Trash, for example because the Trash was emptied.
        case notInTrash
        /// Something else now exists at the original location; it is never replaced.
        case originalLocationTaken
        /// The cleanup is still removing items; nothing is put back until it finishes.
        case cleanupRunning
        case failed(String)
    }

    private let trash: any TrashService
    private let journal: JournalStore?

    public init(trash: any TrashService = SystemTrash(), journal: JournalStore?) {
        self.trash = trash
        self.journal = journal
    }

    public func restore(_ item: ExecutedItem) -> Outcome {
        guard item.isRestorable, case .movedToTrash(let trashPath) = item.outcome else { return .notRestorable }
        switch Self.presence(trashPath, expected: item.trashedIdentity) {
        case .missing, .replaced: return .notInTrash
        case .unreadable: return .failed("Raker couldn’t read the item in the Trash. Check access in Settings.")
        case .present: break
        }
        switch Self.presence(item.path) {
        case .present, .replaced: return .originalLocationTaken
        case .unreadable: return .failed("Raker couldn’t check the original location. Nothing was replaced.")
        case .missing: break
        }
        do {
            try trash.restore(trashPath, to: item.path)
        } catch {
            return .failed(error.localizedDescription)
        }
        try? journal?.markRestored(itemID: item.id, at: Date())
        return .restored
    }

    /// Restores every restorable item of a cleanup.
    public func restoreAll(in receipt: CleanupReceipt) -> [UUID: Outcome] {
        var outcomes: [UUID: Outcome] = [:]
        for item in receipt.items where item.isRestorable {
            outcomes[item.id] = receipt.state == .running ? .cleanupRunning : restore(item)
        }
        return outcomes
    }

    /// Items no longer in the Trash: gone (only ENOENT proves that; a privacy denial must never
    /// expire recovery), or replaced by another item that took the same name.
    public static func missingTrashItems(in receipts: [CleanupReceipt]) -> Set<UUID> {
        Set(receipts.flatMap(\.items).compactMap { item in
            guard item.isRestorable, case .movedToTrash(let path) = item.outcome else { return nil }
            switch presence(path, expected: item.trashedIdentity) {
            case .missing, .replaced: return item.id
            case .present, .unreadable: return nil
            }
        })
    }

    private enum Presence { case present, missing, unreadable, replaced }

    /// Checks without following a final symlink. With `expected`, an item with another device
    /// or inode is a different one that took the name.
    private static func presence(_ path: String, expected: ItemIdentity? = nil) -> Presence {
        var info = stat()
        guard lstat(path, &info) == 0 else { return errno == ENOENT ? .missing : .unreadable }
        if let expected, info.st_dev != expected.device || info.st_ino != expected.inode { return .replaced }
        return .present
    }
}
