import RakerFoundation
import RakerModel

/// What Raker says before a cleanup deletes anything permanently: how many items, and how much
/// space that frees at once. The app's confirmation and `raker clean`'s prompt both use it, so
/// they name the same count.
public struct PermanentDeletionNotice: Sendable, Hashable {
    /// Items the plan deletes permanently.
    public let count: Int
    /// Space deleting them frees at once; data they share with clones or other files stays.
    public let bytesFreedAtOnce: UInt64
    /// Items the plan moves to the Trash instead.
    public let trashCount: Int

    /// Nil when the plan deletes nothing permanently: then there's nothing extra to confirm.
    public init?(plan: CleanupPlan) {
        let permanent = plan.deletedPermanently
        guard !permanent.isEmpty else { return nil }
        count = permanent.count
        bytesFreedAtOnce = permanent.reduce(0) { $0 &+ ($1.finding.size.reclaimable ?? 0) }
        trashCount = plan.movedToTrash.count
    }

    /// "Delete 3 items permanently?"
    public var title: String {
        "Delete \(Self.items(count)) permanently?"
    }

    /// What deleting them means, and where everything else goes.
    public var message: String {
        let them = count == 1 ? "It rebuilds itself" : "They rebuild themselves"
        var text = "\(them) and free about \(ByteCount(bytesFreedAtOnce).formatted) at once, "
            + "but \(count == 1 ? "it" : "they") can't be put back."
        if trashCount == 1 {
            text += " The other item goes to the Trash."
        } else if trashCount > 1 {
            text += " The other \(Self.items(trashCount)) go to the Trash."
        }
        return text
    }

    /// The button that confirms: "Delete 3 Permanently and Clean".
    public var confirmTitle: String {
        "Delete \(count.formatted()) Permanently and Clean"
    }

    static func items(_ count: Int) -> String {
        "\(count.formatted()) item\(count == 1 ? "" : "s")"
    }
}
