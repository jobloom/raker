import Foundation
import RakerFoundation

/// Why an item was left alone.
public enum SkipReason: Codable, Sendable, Hashable {
    /// The item changed between the scan and the cleanup.
    case changedSinceScan
    /// The item no longer exists.
    case missing
    /// The safety policy doesn't allow removing it this way.
    case protected
    /// The app that uses it is still running.
    case appRunning(bundleID: String)
    /// Synced with iCloud or another provider: removing it here would remove it everywhere.
    case synced
    /// A duplicate whose kept copy is gone, changed, or also being removed.
    case lastCopy
    /// Raker can't carry out this kind of action yet.
    case unsupported
    /// Data an app manages, which the person didn't confirm removing here.
    case managedByApp(name: String)
    /// The person excluded it, or a folder holding it: Raker never removes what they excluded.
    case excluded
    /// The person locked it, or a folder holding it, as an original to keep.
    case lockedOriginal
    /// A folder holding something the person excluded, at `path`: removing the folder would
    /// remove that too.
    case holdsExcluded(path: String)
    /// A folder holding an original the person locked, at `path`: removing the folder would
    /// remove that too.
    case holdsLockedOriginal(path: String)
}

/// Why removing an item didn't work.
public enum FailureReason: Codable, Sendable, Hashable {
    /// History could not be saved, so Raker stopped before removing more items.
    case journalUnavailable
    case permissionDenied
    /// Locked with the immutable flag.
    case locked
    /// Part of it is on another volume.
    case crossesVolume
    case trashUnavailable
    case ioError(code: Int32)
}

public enum ItemOutcome: Codable, Sendable, Hashable {
    /// The app stopped before recording this item's result. It may have moved; never retry automatically.
    case interrupted
    case movedToTrash(trashPath: String)
    case deleted
    case skipped(SkipReason)
    case failed(FailureReason)
}

/// Which item something is, whatever its name: a move within its volume keeps it.
public struct ItemIdentity: Codable, Sendable, Hashable {
    public var device: Int32
    public var inode: UInt64

    public init(device: Int32, inode: UInt64) {
        self.device = device
        self.inode = inode
    }
}

/// One item of an executed plan.
public struct ExecutedItem: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var findingID: String
    public var path: String
    public var destination: Destination
    public var size: SizeEstimate
    public var outcome: ItemOutcome
    /// The item in the Trash, so a restore never puts back something else that later took
    /// its name there. Nil for cleanups recorded before Raker kept it.
    public var trashedIdentity: ItemIdentity?
    /// When the item was put back from the Trash.
    public var restoredAt: Date?
    /// Where the item was put back, when that wasn't its original path: under another name, or
    /// in a folder the person chose. Nil when it went back where it was, or wasn't put back.
    public var restoredPath: String?
    /// When the journal entry expired: Raker emptied the Trash that held the item, so it can't
    /// be put back. An item that left the Trash some other way, such as Finder's Empty Trash,
    /// keeps nil; History finds those by looking (`Restorer.missingTrashItems`).
    public var expiredAt: Date?

    public init(
        id: UUID = UUID(),
        findingID: String,
        path: String,
        destination: Destination,
        size: SizeEstimate,
        outcome: ItemOutcome,
        trashedIdentity: ItemIdentity? = nil,
        restoredAt: Date? = nil,
        restoredPath: String? = nil,
        expiredAt: Date? = nil
    ) {
        self.id = id
        self.findingID = findingID
        self.path = path
        self.destination = destination
        self.size = size
        self.outcome = outcome
        self.trashedIdentity = trashedIdentity
        self.restoredAt = restoredAt
        self.restoredPath = restoredPath
        self.expiredAt = expiredAt
    }

    /// Whether the item can be put back: it went to the Trash, hasn't been restored, and Raker
    /// hasn't emptied the Trash that held it. An item deleted permanently never can.
    public var isRestorable: Bool {
        if case .movedToTrash = outcome { return restoredAt == nil && expiredAt == nil }
        return false
    }

    /// Whether the item went when Raker emptied the Trash that held it.
    public var wasEmptiedFromTrash: Bool {
        if case .movedToTrash = outcome { return restoredAt == nil && expiredAt != nil }
        return false
    }

    /// What became of the item, as receipts and History say it, so the app and the CLI use the
    /// same words.
    public var outcomeDescription: String {
        if restoredAt != nil {
            guard let restoredPath else { return "Put back from the Trash" }
            let sameFolder = (restoredPath as NSString).deletingLastPathComponent == (path as NSString).deletingLastPathComponent
            return sameFolder ? "Put back from the Trash under another name" : "Put back from the Trash in another folder"
        }
        if wasEmptiedFromTrash { return CleanupReceipt.emptiedFromTrashTitle }
        switch outcome {
        case .movedToTrash: return CleanupReceipt.movedToTrashTitle
        case .deleted: return CleanupReceipt.deletedPermanentlyTitle
        case .skipped: return "Skipped"
        case .failed: return "Failed"
        case .interrupted: return "Outcome unknown: check the original location and the Trash"
        }
    }
}

/// What a cleanup did. The receipt screen and History show it.
public struct CleanupReceipt: Codable, Sendable, Identifiable {
    public struct Total: Sendable, Hashable {
        public var count = 0
        public var bytes: UInt64 = 0

        public init() {}

        mutating func add(_ item: ExecutedItem) {
            count += 1
            bytes &+= item.size.allocated
        }
    }

    /// Whether a cleanup is over. History knows only what has been recorded so far.
    public enum State: String, Codable, Sendable, Hashable {
        case finished
        /// Still removing items, in this or another Raker process. Nothing is put back yet.
        case running
        /// Stopped before finishing, for example because Raker quit unexpectedly.
        case interrupted
    }

    public var id: UUID
    public var startedAt: Date
    public var finishedAt: Date
    public var items: [ExecutedItem]
    public var spaceBefore: VolumeSpace?
    public var spaceAfter: VolumeSpace?
    public var state: State
    /// The second reading: free space right after Raker emptied the Trash in the home folder,
    /// the last time that took items of this cleanup with it. Measured on the same volume as
    /// `spaceBefore` and `spaceAfter`. Nil until then.
    public var spaceAfterEmptyingTrash: VolumeSpace?
    /// When that emptying finished.
    public var trashEmptiedAt: Date?

    public init(
        id: UUID,
        startedAt: Date,
        finishedAt: Date,
        items: [ExecutedItem],
        spaceBefore: VolumeSpace?,
        spaceAfter: VolumeSpace?,
        state: State = .finished,
        spaceAfterEmptyingTrash: VolumeSpace? = nil,
        trashEmptiedAt: Date? = nil
    ) {
        self.id = id
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.items = items
        self.spaceBefore = spaceBefore
        self.spaceAfter = spaceAfter
        self.state = state
        self.spaceAfterEmptyingTrash = spaceAfterEmptyingTrash
        self.trashEmptiedAt = trashEmptiedAt
    }

    /// How receipts and History name items moved to the Trash.
    public static let movedToTrashTitle = "Moved to the Trash, can be put back"
    /// How receipts and History name items deleted permanently.
    public static let deletedPermanentlyTitle = "Deleted permanently, can't be restored"
    /// How receipts and History name items moved to the Trash that went when Raker emptied it.
    public static let emptiedFromTrashTitle = "Emptied from the Trash, can't be restored"

    public var selected: Total { total { _ in true } }
    public var movedToTrash: Total { total { if case .movedToTrash = $0 { true } else { false } } }
    /// Items deleted permanently: only items a rule marks as rebuilding themselves, and only
    /// when the person turned that on. They can't be put back.
    public var deletedPermanently: Total { total { $0 == .deleted } }
    public var skipped: Total { total { if case .skipped = $0 { true } else { false } } }
    public var failed: Total { total { if case .failed = $0 { true } else { false } } }
    public var interrupted: Total { total { $0 == .interrupted } }
    /// Items moved to the Trash that went when Raker emptied it. They count in `movedToTrash` too.
    public var emptiedFromTrash: Total {
        var total = Total()
        for item in items where item.wasEmptiedFromTrash {
            total.add(item)
        }
        return total
    }

    /// The change in free space measured on the volume; positive means space was freed.
    /// Other activity on the Mac, local snapshots and the Trash all affect it.
    public var observedChange: Int64? {
        guard let before = spaceBefore, let after = spaceAfter else { return nil }
        return Int64(clamping: after.free) - Int64(clamping: before.free)
    }

    /// The change in free space from before the cleanup to right after the Trash was emptied.
    /// Observed too: everything else that happened on the volume in between counts.
    public var observedChangeAfterEmptyingTrash: Int64? {
        guard let before = spaceBefore, let after = spaceAfterEmptyingTrash else { return nil }
        return Int64(clamping: after.free) - Int64(clamping: before.free)
    }

    private func total(where matches: (ItemOutcome) -> Bool) -> Total {
        var total = Total()
        for item in items where matches(item.outcome) {
            total.add(item)
        }
        return total
    }
}

/// One time Raker emptied a Trash, as the journal keeps it. The journal saves it before
/// anything is deleted and finishes it afterwards; each cleanup item that went with it is
/// marked expired as it goes.
public struct TrashEmptying: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    /// The Trash folder that was emptied.
    public var trashPath: String
    /// Whether it was the Trash in the home folder, on the volume cleanups measure.
    public var isHomeTrash: Bool
    public var startedAt: Date
    /// Nil while it runs, and for good when Raker stopped before finishing.
    public var finishedAt: Date?
    /// Free space on the Trash's volume right before and right after, as observed.
    public var spaceBefore: VolumeSpace?
    public var spaceAfter: VolumeSpace?
    /// Items deleted for good, counting the top of the Trash only.
    public var removedItemCount: Int
    /// The space their removal released, counting a hard-linked file only when its last link went.
    public var removedBytes: UInt64

    public init(
        id: UUID = UUID(),
        trashPath: String,
        isHomeTrash: Bool,
        startedAt: Date,
        finishedAt: Date? = nil,
        spaceBefore: VolumeSpace? = nil,
        spaceAfter: VolumeSpace? = nil,
        removedItemCount: Int = 0,
        removedBytes: UInt64 = 0
    ) {
        self.id = id
        self.trashPath = trashPath
        self.isHomeTrash = isHomeTrash
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.spaceBefore = spaceBefore
        self.spaceAfter = spaceAfter
        self.removedItemCount = removedItemCount
        self.removedBytes = removedBytes
    }

    /// The change in free space on the Trash's volume; positive means space was freed.
    public var observedChange: Int64? {
        guard let before = spaceBefore, let after = spaceAfter else { return nil }
        return Int64(clamping: after.free) - Int64(clamping: before.free)
    }
}

// MARK: - Words and export

extension SkipReason {
    /// Why an item was left alone, as an exported receipt says it after "Skipped:", and as the
    /// app can list it after a count. `appName` names an app from its bundle ID.
    public func explanation(appName: (String) -> String) -> String {
        switch self {
        case .changedSinceScan: "changed since the scan"
        case .missing: "already gone"
        case .protected: "protected by the safety policy"
        case .appRunning(let bundleID): "\(appName(bundleID)) was open"
        case .synced: "synced with iCloud or another provider, so removing it here would remove it everywhere"
        case .lastCopy: "the copy you chose to keep was missing or had changed"
        case .unsupported: "not supported yet"
        case .managedByApp(let name): "\(name) manages it, and removing it here wasn't confirmed"
        case .excluded: "you excluded it"
        case .lockedOriginal: "you locked it as an original"
        case .holdsExcluded(let path): "it holds “\(Self.name(of: path))”, which you excluded"
        case .holdsLockedOriginal(let path): "it holds “\(Self.name(of: path))”, which you locked as an original"
        }
    }

    /// The name a reason gives for an item at `path`: its last component.
    public static func name(of path: String) -> String {
        (path as NSString).lastPathComponent
    }
}

extension FailureReason {
    /// Why removing an item didn't work, as an exported receipt says it after "Failed:".
    public var explanation: String {
        switch self {
        case .journalUnavailable: "history could not be saved, so no further items were removed"
        case .permissionDenied: "no permission"
        case .locked: "locked"
        case .crossesVolume: "part of it is on another volume"
        case .trashUnavailable: "couldn't be moved to the Trash"
        case .ioError(let code): "disk error \(code)"
        }
    }
}

extension CleanupReceipt {
    /// The receipt as plain text, to save or share: when it ran, every total, the free space
    /// before, after and after emptying the Trash, each labeled observed, and every item with its
    /// full path, size and what became of it, including where it is now.
    /// - Parameters:
    ///   - appName: Names an app from its bundle ID.
    ///   - missingFromTrash: Items History found gone from the Trash (`Restorer.missingTrashItems`).
    ///   - timeZone: For the times, which carry their offset from UTC.
    public func exportedText(
        appName: (String) -> String = { $0 },
        missingFromTrash: Set<UUID> = [],
        timeZone: TimeZone = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss xx"
        func time(_ date: Date) -> String { formatter.string(from: date) }
        func size(_ bytes: UInt64) -> String { ByteCount(bytes).formatted }
        func total(_ total: Total) -> String {
            "\(total.count.formatted()) item\(total.count == 1 ? "" : "s"), \(size(total.bytes))"
        }
        func change(_ bytes: Int64) -> String { (bytes < 0 ? "−" : "+") + size(bytes.magnitude) }

        var lines = ["Raker cleanup receipt", "Cleanup \(id.uuidString)", "Started: \(time(startedAt))"]
        switch state {
        case .finished: lines.append("Finished: \(time(finishedAt))")
        case .running: lines.append("Still running: items can be put back once it finishes.")
        case .interrupted: lines.append("Stopped before finishing, for example because Raker quit.")
        }

        lines += ["", "\(Self.movedToTrashTitle): \(total(movedToTrash))"]
        var putBack = Total()
        for item in items where item.restoredAt != nil { putBack.add(item) }
        if putBack.count > 0 { lines.append("  Put back from the Trash since: \(total(putBack))") }
        if emptiedFromTrash.count > 0 { lines.append("  \(Self.emptiedFromTrashTitle): \(total(emptiedFromTrash))") }
        if deletedPermanently.count > 0 { lines.append("\(Self.deletedPermanentlyTitle): \(total(deletedPermanently))") }
        lines.append("Skipped: \(total(skipped))")
        lines.append("Failed: \(total(failed))")
        if interrupted.count > 0 {
            lines.append("Outcome unknown: \(total(interrupted)). Raker stopped before recording these; "
                + "check their original locations and the Trash before trying again.")
        }

        if let before = spaceBefore {
            lines += ["", "Free space before: \(size(before.free))"]
            if let after = spaceAfter, let observed = observedChange {
                lines.append("Free space after: \(size(after.free)) (observed \(change(observed)))")
            }
            if let emptied = spaceAfterEmptyingTrash, let observed = observedChangeAfterEmptyingTrash {
                lines.append("Free space after emptying the Trash: \(size(emptied.free)) (observed \(change(observed)) "
                    + "since before the cleanup\(trashEmptiedAt.map { ", " + time($0) } ?? ""))")
            }
            lines.append("Free space is as observed on the disk: other activity on the Mac, local snapshots and the "
                + "Trash affect it.")
        }

        lines += ["", "Items"]
        for (index, item) in items.enumerated() {
            lines.append("\(index + 1). \(item.path)")
            let status: String
            switch item.outcome {
            case .skipped(let reason): status = "Skipped: \(reason.explanation(appName: appName))"
            case .failed(let reason): status = "Failed: \(reason.explanation)"
            case .movedToTrash where item.isRestorable && missingFromTrash.contains(item.id):
                status = "No longer in the Trash, can't be put back"
            default: status = item.outcomeDescription
            }
            lines.append("   \(size(item.size.allocated)) · \(status)")
            if let restoredAt = item.restoredAt {
                lines.append("   Put back \(time(restoredAt))" + (item.restoredPath.map { ", now at \($0)" } ?? ""))
            } else if let expiredAt = item.expiredAt {
                lines.append("   Emptied from the Trash \(time(expiredAt))")
            } else if case .movedToTrash(let trashPath) = item.outcome, !missingFromTrash.contains(item.id) {
                lines.append("   In the Trash: \(trashPath)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
