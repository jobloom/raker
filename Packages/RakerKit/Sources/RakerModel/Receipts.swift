import Foundation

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

    public init(
        id: UUID = UUID(),
        findingID: String,
        path: String,
        destination: Destination,
        size: SizeEstimate,
        outcome: ItemOutcome,
        trashedIdentity: ItemIdentity? = nil,
        restoredAt: Date? = nil
    ) {
        self.id = id
        self.findingID = findingID
        self.path = path
        self.destination = destination
        self.size = size
        self.outcome = outcome
        self.trashedIdentity = trashedIdentity
        self.restoredAt = restoredAt
    }

    /// Whether the item can be put back: it went to the Trash and hasn't been restored. An item
    /// deleted permanently never can.
    public var isRestorable: Bool {
        if case .movedToTrash = outcome { return restoredAt == nil }
        return false
    }

    /// What became of the item, as receipts and History say it, so the app and the CLI use the
    /// same words.
    public var outcomeDescription: String {
        if restoredAt != nil { return "Put back from the Trash" }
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

    public init(
        id: UUID,
        startedAt: Date,
        finishedAt: Date,
        items: [ExecutedItem],
        spaceBefore: VolumeSpace?,
        spaceAfter: VolumeSpace?,
        state: State = .finished
    ) {
        self.id = id
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.items = items
        self.spaceBefore = spaceBefore
        self.spaceAfter = spaceAfter
        self.state = state
    }

    /// How receipts and History name items moved to the Trash.
    public static let movedToTrashTitle = "Moved to the Trash, can be put back"
    /// How receipts and History name items deleted permanently.
    public static let deletedPermanentlyTitle = "Deleted permanently, can't be restored"

    public var selected: Total { total { _ in true } }
    public var movedToTrash: Total { total { if case .movedToTrash = $0 { true } else { false } } }
    /// Items deleted permanently: only items a rule marks as rebuilding themselves, and only
    /// when the person turned that on. They can't be put back.
    public var deletedPermanently: Total { total { $0 == .deleted } }
    public var skipped: Total { total { if case .skipped = $0 { true } else { false } } }
    public var failed: Total { total { if case .failed = $0 { true } else { false } } }
    public var interrupted: Total { total { $0 == .interrupted } }

    /// The change in free space measured on the volume; positive means space was freed.
    /// Other activity on the Mac, local snapshots and the Trash all affect it.
    public var observedChange: Int64? {
        guard let before = spaceBefore, let after = spaceAfter else { return nil }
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
