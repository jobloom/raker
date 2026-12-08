import RakerFoundation
import RakerModel
import SpaceIndex

/// How much one kind of item changed between two saved scans. The change is exact: it counts
/// only the items both scans recorded, with nothing either scan couldn't read in or around
/// them. Items only one scan recorded, such as a new file, are counted apart with the least
/// they changed, and folders whose own kind isn't known count through the items inside them,
/// so the kinds don't add up to the folder's change. History only.
public struct StorageKindChange: Sendable, Hashable, Identifiable {
    public let kind: StorageKind
    /// How much the items that grew grew, in all, and how many there were.
    public internal(set) var grewBytes: UInt64 = 0
    public internal(set) var grewCount = 0
    /// How much the items that shrank shrank, in all, and how many there were.
    public internal(set) var shrankBytes: UInt64 = 0
    public internal(set) var shrankCount = 0
    /// Items only the later scan recorded: new, moved here, or under the earlier scan's
    /// threshold then. How many, and the least they grew by in all.
    public internal(set) var onlyLaterCount = 0
    public internal(set) var onlyLaterBytes: UInt64 = 0
    /// Items only the earlier scan recorded: removed, moved away, or under the later scan's
    /// threshold now. How many, and the least they shrank by in all.
    public internal(set) var onlyEarlierCount = 0
    public internal(set) var onlyEarlierBytes: UInt64 = 0

    public init(kind: StorageKind) {
        self.kind = kind
    }

    public var id: StorageKind { kind }

    /// No item of this kind changed size, as far as the two scans show.
    public var isUnchanged: Bool { !hasExactChange && onlyLaterCount == 0 && onlyEarlierCount == 0 }

    /// Some item both scans recorded changed size, so `changeBytes` means something.
    public var hasExactChange: Bool { grewCount > 0 || shrankCount > 0 }

    /// The exact net change of the items both scans recorded: positive when they grew,
    /// negative when they shrank.
    public var changeBytes: Int64 { Int64(clamping: grewBytes) - Int64(clamping: shrankBytes) }
}

extension StorageKindChange: Encodable {
    private enum Keys: String, CodingKey {
        case kind, grewBytes, grewCount, shrankBytes, shrankCount, changeBytes
        case onlyLaterCount, onlyLaterAtLeastBytes, onlyEarlierCount, onlyEarlierAtLeastBytes
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        try container.encode(kind, forKey: .kind)
        try container.encode(grewBytes, forKey: .grewBytes)
        try container.encode(grewCount, forKey: .grewCount)
        try container.encode(shrankBytes, forKey: .shrankBytes)
        try container.encode(shrankCount, forKey: .shrankCount)
        try container.encode(changeBytes, forKey: .changeBytes)
        try container.encode(onlyLaterCount, forKey: .onlyLaterCount)
        try container.encode(onlyLaterBytes, forKey: .onlyLaterAtLeastBytes)
        try container.encode(onlyEarlierCount, forKey: .onlyEarlierCount)
        try container.encode(onlyEarlierBytes, forKey: .onlyEarlierAtLeastBytes)
    }
}

// Saved scans are compared in SpaceIndex, which can't see this classifier, so the change per
// kind is worked out here, once, for the app and the command line alike.
extension StorageKindClassifier {
    /// The change per kind between the two scans of `comparison`, for every kind in
    /// `StorageKind.allCases` order, unchanged kinds included. Items count the way
    /// `breakdown(of:under:)` counts them: a file by its name, an app or a developer folder as
    /// one item, and any other folder through the items recorded inside it. Items whose change
    /// can't be known, because part of them couldn't be read, don't count at all.
    public static func changes(in comparison: SnapshotComparison) -> [StorageKindChange] {
        var changes = StorageKind.allCases.map(StorageKindChange.init)
        func position(of kind: StorageKind) -> Int { StorageKind.allCases.firstIndex(of: kind) ?? 0 }
        // Uncertain items are in a list of their own. In the other two, an item both scans
        // recorded changed by exactly `bytes`, and one only a single scan recorded by at least that.
        for item in comparison.grew {
            guard let kind = kind(ofSavedItem: item.relativePath, kind: item.kind) else { continue }
            let index = position(of: kind)
            if item.isExact {
                changes[index].grewBytes &+= item.bytes
                changes[index].grewCount += 1
            } else {
                changes[index].onlyLaterBytes &+= item.bytes
                changes[index].onlyLaterCount += 1
            }
        }
        for item in comparison.shrank {
            guard let kind = kind(ofSavedItem: item.relativePath, kind: item.kind) else { continue }
            let index = position(of: kind)
            if item.isExact {
                changes[index].shrankBytes &+= item.bytes
                changes[index].shrankCount += 1
            } else {
                changes[index].onlyEarlierBytes &+= item.bytes
                changes[index].onlyEarlierCount += 1
            }
        }
        return changes
    }

    /// The kind a saved item counts as, or nil when it doesn't count on its own: a folder whose
    /// recorded items count instead, an item inside an app or a developer folder (which counts
    /// as a whole), or a kind of item this version doesn't know.
    static func kind(ofSavedItem relativePath: String, kind: SnapshotEntry.Kind) -> StorageKind? {
        // Split at "/" bytes: a "/" followed by a combining mark is a single Character.
        let names = Array(relativePath.utf8).split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        guard let name = names.last, !name.isEmpty else { return nil }
        guard !names.dropLast().contains(where: { wholeItemKind(ofFolderNamed: $0) != nil }) else { return nil }
        switch kind {
        case .file: return self.kind(ofFileNamed: name)
        case .folder: return wholeItemKind(ofFolderNamed: name)
        case .other: return nil
        }
    }

    /// Apps and developer folders count as one item each, as in `breakdown(of:under:)`.
    private static func wholeItemKind(ofFolderNamed name: String) -> StorageKind? {
        if Paths.pathExtension(name) == "app" { return .apps }
        if developerFolders.contains(name) { return .developer }
        return nil
    }
}
