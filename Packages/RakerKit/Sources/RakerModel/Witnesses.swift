import Foundation

/// Something a list notes about an item when it makes the finding, beyond the device, inode, size
/// and date every finding records, that must still be true right before the item is removed (L5):
/// for a device backup, its Status.plist and Info.plist, which Finder rewrites at every backup; for
/// a launch job, the label and program its property list names. A folder's device and inode stay the
/// same while what's in it changes, and a property list can name another program at the same size
/// and date, so these are what tell that the item is still the one the person chose.
///
/// The finding carries what was noted as evidence (`Evidence.custom`) of a kind ending in
/// `.witness`, and the list that made it gives the cleanup the check for that kind. The cleanup
/// checks every witness a finding carries right before acting on it, and leaves the item where it
/// is when one no longer holds, or when it has no check for one: what can't be checked never goes.
public struct ItemWitness: Sendable {
    /// What the check found.
    public enum Verdict: Sendable, Hashable {
        /// The item is still what the finding noted.
        case holds
        /// Something changed: what the person chose isn't what's there now.
        case changed
        /// The item isn't there any more.
        case gone
    }

    /// The kind of evidence the finding carries its witness as, ending in `.witness`.
    public let kind: String
    /// Checks the item on disk against what the finding noted. It reads only, and quickly.
    public let check: @Sendable (Finding) -> Verdict

    public init(kind: String, check: @escaping @Sendable (Finding) -> Verdict) {
        precondition(kind.hasSuffix(Self.suffix), "A witness's kind ends in \(Self.suffix).")
        self.kind = kind
        self.check = check
    }

    /// How every witness's kind of evidence ends.
    public static let suffix = ".witness"

    /// A launch daemon's or agent's property list: its values are the label and the program it named
    /// when it was listed, each empty when it named none.
    public static let launchJob = "launchItem.witness"
}

extension Finding {
    /// The kinds of witness the finding carries (`ItemWitness`), each once.
    public var witnessKinds: [String] {
        var kinds: [String] = []
        for case .custom(let kind, _) in evidence where kind.hasSuffix(ItemWitness.suffix) && !kinds.contains(kind) {
            kinds.append(kind)
        }
        return kinds
    }

    /// The values of the witness of this kind the finding carries; nil when it carries none.
    public func witnessValues(_ kind: String) -> [String]? {
        for case .custom(let found, let values) in evidence where found == kind { return values }
        return nil
    }

    /// For a launch daemon's or agent's property list, the label the person was shown, which it must
    /// still give when it goes; nil when the finding shows none.
    public var shownLaunchLabel: String? {
        guard let values = witnessValues(ItemWitness.launchJob), values.count == 2, !values[0].isEmpty else { return nil }
        return values[0]
    }
}
