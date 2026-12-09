import Foundation

/// A finding staged for cleaning, and the section it was staged from.
public struct TrayItem: Codable, Sendable, Hashable, Identifiable {
    /// The section an item was staged from, by a name stored with the item that never changes.
    /// The sources below are the first ones. A sidebar area that adds a list declares its own
    /// source beside it, with the name Tray rows show (`AppShell/Areas`), so this type stays
    /// as it is.
    public struct Source: RawRepresentable, Codable, Sendable, Hashable {
        public let rawValue: String

        /// The source stored under `rawValue`, whichever it is; nil only for an empty name.
        public init?(rawValue: String) {
            guard !rawValue.isEmpty else { return nil }
            self.rawValue = rawValue
        }

        /// A source, by the name it's stored under.
        public init(_ name: String) {
            precondition(!name.isEmpty, "A Tray source needs a name.")
            rawValue = name
        }

        /// Caches, temporary files and logs.
        public static let cleanup = Source("cleanup")
        public static let downloads = Source("downloads")
        public static let largeAndOld = Source("largeAndOld")
        public static let duplicates = Source("duplicates")
        /// Anything chosen while exploring the largest items.
        public static let largest = Source("largest")
        /// An app and its files.
        public static let apps = Source("apps")
        /// Files left behind by apps that are no longer installed.
        public static let leftovers = Source("leftovers")
    }

    public var finding: Finding
    public var source: Source
    public var stagedAt: Date

    public var id: String { finding.id }

    public init(finding: Finding, source: Source, stagedAt: Date = .now) {
        self.finding = finding
        self.source = source
        self.stagedAt = stagedAt
    }
}

/// Items staged for cleaning from any section, in the order they were staged. Each
/// finding is in it at most once. Nothing in it is removed until the person reviews it.
public struct Tray: Sendable, Equatable {
    public private(set) var items: [TrayItem] = []
    /// IDs by section, so lists can ask about every row cheaply.
    private var idsBySource: [TrayItem.Source: Set<String>] = [:]
    private var sourceByID: [String: TrayItem.Source] = [:]

    public init(items: [TrayItem] = []) {
        for item in items {
            stage(item)
        }
    }

    public var isEmpty: Bool { items.isEmpty }
    public var count: Int { items.count }
    public var findings: [Finding] { items.map(\.finding) }

    public func contains(_ id: String) -> Bool {
        sourceByID[id] != nil
    }

    /// IDs of the findings staged from one section.
    public func ids(from source: TrayItem.Source) -> Set<String> {
        idsBySource[source] ?? []
    }

    public func items(from source: TrayItem.Source) -> [TrayItem] {
        items.filter { $0.source == source }
    }

    /// Adds an item. Staging a finding that's already in the Tray updates it in place.
    public mutating func stage(_ item: TrayItem) {
        if let previous = sourceByID[item.id] {
            guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
            items[index].finding = item.finding
            items[index].source = item.source
            idsBySource[previous]?.remove(item.id)
        } else {
            items.append(item)
        }
        sourceByID[item.id] = item.source
        idsBySource[item.source, default: []].insert(item.id)
    }

    public mutating func unstage(_ id: String) {
        guard let source = sourceByID.removeValue(forKey: id) else { return }
        idsBySource[source]?.remove(id)
        items.removeAll { $0.id == id }
    }

    public mutating func unstage(where shouldRemove: (TrayItem) -> Bool) {
        var removed: [TrayItem] = []
        items.removeAll { item in
            guard shouldRemove(item) else { return false }
            removed.append(item)
            return true
        }
        for item in removed {
            sourceByID[item.id] = nil
            idsBySource[item.source]?.remove(item.id)
        }
    }

    public mutating func removeAll() {
        items = []
        idsBySource = [:]
        sourceByID = [:]
    }

    /// Space the staged items take on disk.
    public var allocatedBytes: UInt64 {
        items.reduce(0) { $0 &+ $1.finding.size.allocated }
    }

    /// Space removing them would free at least; data shared with clones or other files stays.
    public var reclaimableBytes: UInt64 {
        items.reduce(0) { $0 &+ ($1.finding.size.reclaimable ?? 0) }
    }

    public static func == (lhs: Tray, rhs: Tray) -> Bool {
        lhs.items == rhs.items
    }
}
