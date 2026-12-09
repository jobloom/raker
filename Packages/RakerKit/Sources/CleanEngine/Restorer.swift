import Darwin
import FileSystemKit
import Foundation
import Persistence
import RakerFoundation
import RakerModel

/// Puts items back from the Trash, using the journal's record of where they came from: to where
/// they were, under another name, or in a folder the person chooses.
///
/// Nothing is ever put back over anything: the move is one rename that fails when the name is
/// taken, even by a symlink. Only the item the cleanup moved is put back, never another one that
/// later took its name in the Trash; nothing is put back while its cleanup runs, or while Raker
/// empties that Trash; and the way to the folder it goes to never passes through a symlink.
public struct Restorer: Sendable {
    public enum Outcome: Sendable, Hashable {
        case restored
        /// The item didn't go to the Trash, was already put back, or went when Raker emptied the Trash.
        case notRestorable
        /// The item is no longer in the Trash, for example because the Trash was emptied.
        case notInTrash
        /// Something else now exists at the original location; it is never replaced.
        case originalLocationTaken
        /// Something already has the chosen name in the chosen folder; it is never replaced.
        case destinationTaken
        /// The chosen folder isn't there, or the way to it goes through a symlink or a file.
        case destinationUnavailable
        /// The chosen folder is on another disk than the Trash holding the item: items are moved
        /// back, never copied.
        case otherVolume
        /// The new name isn't one a file can have.
        case invalidName
        /// The cleanup is still removing items; nothing is put back until it finishes.
        case cleanupRunning
        /// Raker is emptying the Trash that holds the item.
        case trashBusy
        case failed(String)
    }

    /// Where an item goes back to.
    public enum Destination: Sendable, Hashable {
        /// Where it was before the cleanup. Its folder is made again if it's gone.
        case original
        /// Its original folder, under another name.
        case originalFolder(name: String)
        /// A folder the person chose, which must exist, under the item's own name or another one.
        case folder(String, name: String? = nil)
    }

    private let journal: JournalStore?

    public init(journal: JournalStore?) {
        self.journal = journal
    }

    /// Puts one item back.
    /// - Parameter keepingBoth: When the name is taken where the item goes, give it the first
    ///   free name such as "report 2.pdf" instead of leaving it in the Trash.
    public func restore(_ item: ExecutedItem, to destination: Destination = .original, keepingBoth: Bool = false) -> Outcome {
        guard item.isRestorable, case .movedToTrash(let trashPath) = item.outcome else { return .notRestorable }
        // The item's own folder is made again when it's gone; a folder the person chose never is.
        let folder: String
        let name: String
        let creatingFolder: Bool
        switch destination {
        case .original:
            (folder, name, creatingFolder) = ((item.path as NSString).deletingLastPathComponent, Paths.lastComponent(item.path), true)
        case .originalFolder(let newName):
            (folder, name, creatingFolder) = ((item.path as NSString).deletingLastPathComponent, newName, true)
        case .folder(let chosen, let newName):
            // The person chose this folder; where it really is, symlinks resolved, is where the item goes.
            guard let resolved = try? FileStatus.resolvedPath(chosen) else { return .destinationUnavailable }
            (folder, name, creatingFolder) = (resolved, newName ?? Paths.lastComponent(item.path), false)
        }
        switch PutBack.move(trashPath, expecting: item.trashedIdentity, toFolder: folder, name: name,
                            creatingFolder: creatingFolder, keepingBoth: keepingBoth) {
        case .success(let newPath):
            try? journal?.markRestored(itemID: item.id, at: Date(), to: newPath == item.path ? nil : newPath)
            return .restored
        case .failure(.notInTrash):
            return .notInTrash
        case .failure(.trashUnreadable):
            return .failed("Raker couldn’t read the item in the Trash. Check access in Settings.")
        case .failure(.trashBusy):
            return .trashBusy
        case .failure(.destinationTaken):
            return destination == .original ? .originalLocationTaken : .destinationTaken
        case .failure(.destinationUnavailable):
            return .destinationUnavailable
        case .failure(.otherVolume):
            return .otherVolume
        case .failure(.invalidName):
            return .invalidName
        case .failure(.ioError(let code)):
            return .failed("Raker couldn’t put it back: \(String(cString: strerror(code))). Nothing was replaced.")
        }
    }

    /// Puts back one item of a cleanup, unless the cleanup is still running.
    public func restore(
        _ item: ExecutedItem, of receipt: CleanupReceipt, to destination: Destination = .original, keepingBoth: Bool = false
    ) -> Outcome {
        guard let recorded = receipt.items.first(where: { $0.id == item.id }), recorded.isRestorable else { return .notRestorable }
        guard receipt.state != .running else { return .cleanupRunning }
        return restore(recorded, to: destination, keepingBoth: keepingBoth)
    }

    /// Restores every restorable item of a cleanup: to where each was, or into one chosen folder.
    public func restoreAll(in receipt: CleanupReceipt, toFolder folder: String? = nil, keepingBoth: Bool = false) -> [UUID: Outcome] {
        var outcomes: [UUID: Outcome] = [:]
        for item in receipt.items where item.isRestorable {
            outcomes[item.id] = receipt.state == .running
                ? .cleanupRunning
                : restore(item, to: folder.map { .folder($0) } ?? .original, keepingBoth: keepingBoth)
        }
        return outcomes
    }

    /// A name the item could have where it goes: its own when that's free, else the first such as
    /// "report 2.pdf", to offer when asking for a new one. Nil when that folder can't be read.
    public static func suggestedName(for item: ExecutedItem, inFolder folder: String? = nil) -> String? {
        let target = folder.flatMap { try? FileStatus.resolvedPath($0) } ?? (item.path as NSString).deletingLastPathComponent
        return PutBack.freeName(for: Paths.lastComponent(item.path), in: target)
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
