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
        switch Self.presence(trashPath) {
        case .missing: return .notInTrash
        case .unreadable: return .failed("Raker couldn’t read the item in the Trash. Check access in Settings.")
        case .present: break
        }
        switch Self.presence(item.path) {
        case .present: return .originalLocationTaken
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
            outcomes[item.id] = restore(item)
        }
        return outcomes
    }

    /// Only ENOENT proves an item is gone. A privacy denial must never expire recovery.
    public static func missingTrashItems(in receipts: [CleanupReceipt]) -> Set<UUID> {
        Set(receipts.flatMap(\.items).compactMap { item in
            guard item.isRestorable, case .movedToTrash(let path) = item.outcome,
                  case .missing = presence(path) else { return nil }
            return item.id
        })
    }

    private enum Presence { case present, missing, unreadable }

    /// Checks without following a final symlink.
    private static func presence(_ path: String) -> Presence {
        var info = stat()
        if lstat(path, &info) == 0 { return .present }
        return errno == ENOENT ? .missing : .unreadable
    }
}
