import Foundation
import RakerModel

/// What changed between two saved scans of the same folder on the same disk. History only:
/// nothing here is a cleanup finding.
///
/// Saved scans are sparse, so an item that one scan has and the other doesn't may be new,
/// moved, renamed, removed, or just under the other scan's threshold. A location either scan
/// couldn't read leaves every item that holds it, and every item inside it, without a known
/// change. The comparison keeps both kinds of uncertainty instead of guessing.
public struct SnapshotComparison: Sendable {
    public let earlier: ScanSnapshotSummary
    public let later: ScanSnapshotSummary
    /// The larger of the two scans' thresholds. An item under it in one scan and missing from
    /// the other can't be compared, so it isn't listed.
    public let threshold: UInt64
    /// The scanned folder's own size in both scans.
    public let total: TotalChange
    /// Items that grew, the most first: by exactly `bytes` when both scans recorded them,
    /// otherwise by at least `bytes`.
    public let grew: [ItemChange]
    /// Items that shrank, the most first, the same way.
    public let shrank: [ItemChange]
    /// Items whose sizes as measured differ, but that hold or sit inside a location one of
    /// the scans couldn't read, so their real change is unknown. The largest difference first.
    public let uncertain: [ItemChange]
    /// Locations either scan couldn't read, and items whose size it couldn't read, each
    /// counted once.
    public let unreadableCount: Int

    /// The scanned folder's size in both scans.
    public struct TotalChange: Sendable, Hashable {
        public let before: UInt64
        public let after: UInt64
        /// False when either scan couldn't read something, so neither total is complete and
        /// the change between them isn't known exactly.
        public let isExact: Bool
    }

    /// How much space one item used in each scan, and how much that changed.
    public struct ItemChange: Sendable, Hashable, Identifiable {
        public enum Size: Sendable, Hashable {
            /// Recorded with this many bytes of allocated space.
            case recorded(UInt64)
            /// Not recorded: under the scan's threshold of this many bytes, or not there at
            /// all (removed, moved or renamed). For an uncertain item, possibly inside a
            /// location the scan couldn't read.
            case notRecorded(threshold: UInt64)
        }

        /// Unique within one comparison.
        public let id: Int
        /// "/"-separated, below the scanned folder.
        public let relativePath: String
        public let kind: SnapshotEntry.Kind
        public let before: Size
        public let after: Size
        /// How much it grew or shrank: exactly when both scans recorded it, at least this
        /// much when only one did. For an uncertain item, the difference as measured.
        public let bytes: UInt64

        /// Both scans recorded it, so `bytes` is its exact change.
        public var isExact: Bool {
            if case .recorded = before, case .recorded = after { true } else { false }
        }
    }

    /// Compares two saved scans of the same folder on the same disk, in either order: the one
    /// that finished first is `earlier`. Checks cancellation as it goes.
    public static func compare(_ first: ScanSnapshot, _ second: ScanSnapshot) throws -> SnapshotComparison {
        let (earlier, later) = second.summary.capturedAt < first.summary.capturedAt ? (second, first) : (first, second)
        guard earlier.invariantViolation() == nil, later.invariantViolation() == nil else {
            throw SnapshotError.damaged
        }
        let before = earlier.summary
        let after = later.summary
        guard before.id != after.id else { throw ComparisonError.sameScan }
        guard before.rootPath.utf8.elementsEqual(after.rootPath.utf8) else { throw ComparisonError.differentFolders }
        guard before.crossesMountPoints == after.crossesMountPoints else { throw ComparisonError.differentScope }
        guard let earlierVolume = before.volumeID, let laterVolume = after.volumeID else {
            throw ComparisonError.unknownDisk
        }
        guard earlierVolume == laterVolume else { throw ComparisonError.differentDisks }

        let unreadablePaths = earlier.gaps.map(\.path) + earlier.unmeasuredPaths + later.gaps.map(\.path)
            + later.unmeasuredPaths
        let unreadable = UnreadableLocations(rootPath: before.rootPath, paths: unreadablePaths)
        var builder = Builder(
            earlierThreshold: before.minimumBytes, laterThreshold: after.minimumBytes, unreadable: unreadable)
        // Both lists are in the UTF-8 byte order of their paths after the scanned folder, so
        // one pass pairs them. Matching bytes rather than text keeps two spellings of the same
        // name apart, as the scans do.
        let old = earlier.entries
        let new = later.entries
        var i = 1
        var j = 1
        var step = 0
        while i < old.count || j < new.count {
            step += 1
            if step % 4_096 == 0 { try Task.checkCancellation() }
            let order: Int =
                if i == old.count { 1 } else if j == new.count { -1 } else {
                    Self.order(old[i].relativePath, new[j].relativePath)
                }
            if order == 0 {
                builder.both(old[i], new[j])
                i += 1
                j += 1
            } else if order < 0 {
                builder.onlyEarlier(old[i])
                i += 1
            } else {
                builder.onlyLater(new[j])
                j += 1
            }
        }
        try Task.checkCancellation()
        return SnapshotComparison(
            earlier: before, later: after, threshold: max(before.minimumBytes, after.minimumBytes),
            total: TotalChange(
                before: before.rootSize.allocated, after: after.rootSize.allocated, isExact: unreadablePaths.isEmpty),
            grew: Self.ranked(builder.grew), shrank: Self.ranked(builder.shrank),
            uncertain: Self.ranked(builder.uncertain),
            unreadableCount: Set(unreadablePaths.map { Array($0.utf8) }).count)
    }

    /// The most bytes first; equal ones in the byte order of their paths.
    static func ranked(_ items: [ItemChange]) -> [ItemChange] {
        items.sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : order($0.relativePath, $1.relativePath) < 0 }
    }

    /// -1, 0 or 1 as `a` comes before, equals or follows `b` in UTF-8 byte order.
    static func order(_ a: String, _ b: String) -> Int {
        var left = a.utf8.makeIterator()
        var right = b.utf8.makeIterator()
        while true {
            switch (left.next(), right.next()) {
            case (nil, nil): return 0
            case (nil, _): return -1
            case (_, nil): return 1
            case (let x?, let y?) where x != y: return x < y ? -1 : 1
            default: continue
            }
        }
    }

    /// Sorts each pair of entries into a list.
    private struct Builder {
        let earlierThreshold: UInt64
        let laterThreshold: UInt64
        let unreadable: UnreadableLocations
        var grew: [ItemChange] = []
        var shrank: [ItemChange] = []
        var uncertain: [ItemChange] = []
        private var nextID = 0

        init(earlierThreshold: UInt64, laterThreshold: UInt64, unreadable: UnreadableLocations) {
            self.earlierThreshold = earlierThreshold
            self.laterThreshold = laterThreshold
            self.unreadable = unreadable
        }

        /// Recorded by both scans: an exact change, unless an unreadable location is involved.
        mutating func both(_ old: SnapshotEntry, _ new: SnapshotEntry) {
            let before = old.size.allocated
            let after = new.size.allocated
            guard before != after else { return }
            let item = make(
                new, before: .recorded(before), after: .recorded(after),
                bytes: after > before ? after - before : before - after)
            if unreadable.makesUncertain(new.relativePath) {
                uncertain.append(item)
            } else if after > before {
                grew.append(item)
            } else {
                shrank.append(item)
            }
        }

        /// Recorded only by the earlier scan: now under the later scan's threshold, or gone.
        /// An item that was already under that threshold says nothing either way.
        mutating func onlyEarlier(_ old: SnapshotEntry) {
            let before = old.size.allocated
            guard before >= laterThreshold else { return }
            let now = ItemChange.Size.notRecorded(threshold: laterThreshold)
            if unreadable.makesUncertain(old.relativePath) {
                uncertain.append(make(old, before: .recorded(before), after: now, bytes: before))
            } else {
                let least = Self.leastChange(from: before, threshold: laterThreshold)
                shrank.append(make(old, before: .recorded(before), after: now, bytes: least))
            }
        }

        /// Recorded only by the later scan: new, moved here, or under the earlier threshold.
        mutating func onlyLater(_ new: SnapshotEntry) {
            let after = new.size.allocated
            guard after >= earlierThreshold else { return }
            let then = ItemChange.Size.notRecorded(threshold: earlierThreshold)
            if unreadable.makesUncertain(new.relativePath) {
                uncertain.append(make(new, before: then, after: .recorded(after), bytes: after))
            } else {
                let least = Self.leastChange(from: after, threshold: earlierThreshold)
                grew.append(make(new, before: then, after: .recorded(after), bytes: least))
            }
        }

        /// The least an item of `size` bytes can have changed when the other scan left it out:
        /// there it used at most `threshold - 1` bytes, or nothing with a threshold of 0.
        static func leastChange(from size: UInt64, threshold: UInt64) -> UInt64 {
            threshold == 0 ? size : size - (threshold - 1)
        }

        private mutating func make(
            _ entry: SnapshotEntry, before: ItemChange.Size, after: ItemChange.Size, bytes: UInt64
        ) -> ItemChange {
            nextID += 1
            return ItemChange(
                id: nextID, relativePath: entry.relativePath, kind: entry.kind, before: before, after: after,
                bytes: bytes)
        }
    }
}

extension ScanSnapshot {
    /// The allocated size this scan recorded for each path below its folder, or nil where it
    /// recorded none. Paths match as UTF-8 bytes, the way comparisons pair items.
    public func recordedSizes(of relativePaths: [String]) -> [UInt64?] {
        relativePaths.map { path in
            // The items after the scanned folder are in the byte order of their paths.
            var low = 1
            var high = entries.count
            while low < high {
                let middle = (low + high) / 2
                let order = SnapshotComparison.order(entries[middle].relativePath, path)
                if order == 0 { return entries[middle].size.allocated }
                if order < 0 { low = middle + 1 } else { high = middle }
            }
            return nil
        }
    }
}

/// Locations the scans couldn't read, as paths below the scanned folder, to tell which items
/// they leave uncertain: the ones that hold such a location, and the ones inside one. Paths
/// are compared as UTF-8 bytes, so a name that starts with a combining mark still counts as
/// inside its folder. Each check costs a few lookups, however many locations there are.
struct UnreadableLocations {
    /// Every unreadable location and every folder above it, below the scanned folder.
    private var holders: Set<PathKey> = []
    /// The unreadable locations themselves.
    private var locations: Set<PathKey> = []
    /// The scanned folder itself couldn't be read.
    private var coversEverything = false

    init(rootPath: String, paths: [String]) {
        let root = Array(rootPath.utf8)
        for path in paths {
            let bytes = Array(path.utf8)
            var relative: ArraySlice<UInt8>
            if bytes == root {
                coversEverything = true
                continue
            } else if root == [UInt8(ascii: "/")], bytes.first == UInt8(ascii: "/") {
                relative = bytes.dropFirst()
            } else if bytes.count > root.count + 1, bytes.starts(with: root), bytes[root.count] == UInt8(ascii: "/") {
                relative = bytes.dropFirst(root.count + 1)
            } else {
                // Outside the scanned folder; it can only make the total uncertain.
                continue
            }
            while relative.last == UInt8(ascii: "/") { relative = relative.dropLast() }
            guard !relative.isEmpty else {
                coversEverything = true
                continue
            }
            locations.insert(PathKey(relative))
            holders.insert(PathKey(relative))
            for index in relative.indices where relative[index] == UInt8(ascii: "/") {
                holders.insert(PathKey(relative[..<index]))
            }
        }
    }

    /// Whether an item's change can't be known: it holds or is an unreadable location, or
    /// it's inside one.
    func makesUncertain(_ relativePath: String) -> Bool {
        if coversEverything { return true }
        if holders.isEmpty { return false }
        let bytes = Array(relativePath.utf8)
        if holders.contains(PathKey(bytes[...])) { return true }
        // Inside a location only if each folder on the way down holds one.
        for index in bytes.indices where bytes[index] == UInt8(ascii: "/") {
            let folder = PathKey(bytes[..<index])
            guard holders.contains(folder) else { return false }
            if locations.contains(folder) { return true }
        }
        return false
    }

    /// A path compared and hashed by its bytes, so two spellings of the same text stay apart.
    private struct PathKey: Hashable {
        let bytes: [UInt8]
        init(_ bytes: ArraySlice<UInt8>) { self.bytes = Array(bytes) }
    }
}

/// Why two saved scans can't be compared.
public enum ComparisonError: Error, Equatable, Sendable, LocalizedError {
    case sameScan
    case differentFolders
    case differentDisks
    /// At least one scan doesn't know which disk it was on.
    case unknownDisk
    /// One scan went into other volumes mounted inside the folder and the other didn't.
    case differentScope

    public var errorDescription: String? {
        switch self {
        case .sameScan: "Choose two different saved scans."
        case .differentFolders: "These saved scans are of different folders."
        case .differentDisks: "These saved scans are of the same folder path on different disks."
        case .unknownDisk:
            "Raker couldn't tell which disk one of these scans was on, so it can't compare them."
        case .differentScope:
            "Only one of these scans included disks mounted inside the folder, so they can't be compared."
        }
    }
}

extension SnapshotComparison: Encodable {
    private enum Keys: String, CodingKey {
        case earlier, later, threshold, total, grew, shrank, uncertain, unreadableCount
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        try container.encode(earlier, forKey: .earlier)
        try container.encode(later, forKey: .later)
        try container.encode(threshold, forKey: .threshold)
        try container.encode(total, forKey: .total)
        try container.encode(grew, forKey: .grew)
        try container.encode(shrank, forKey: .shrank)
        try container.encode(uncertain, forKey: .uncertain)
        try container.encode(unreadableCount, forKey: .unreadableCount)
    }
}

extension SnapshotComparison.TotalChange: Encodable {
    private enum Keys: String, CodingKey { case beforeBytes, afterBytes, exact }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        try container.encode(before, forKey: .beforeBytes)
        try container.encode(after, forKey: .afterBytes)
        try container.encode(isExact, forKey: .exact)
    }
}

extension SnapshotComparison.ItemChange: Encodable {
    private enum Keys: String, CodingKey { case path, kind, before, after, changeBytes, exact }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        try container.encode(relativePath, forKey: .path)
        try container.encode(kind, forKey: .kind)
        try container.encode(before, forKey: .before)
        try container.encode(after, forKey: .after)
        try container.encode(bytes, forKey: .changeBytes)
        try container.encode(isExact, forKey: .exact)
    }
}

extension SnapshotComparison.ItemChange.Size: Encodable {
    private enum Keys: String, CodingKey { case bytes, notRecordedUnder }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        switch self {
        case .recorded(let bytes): try container.encode(bytes, forKey: .bytes)
        case .notRecorded(let threshold): try container.encode(threshold, forKey: .notRecordedUnder)
        }
    }
}
