import Foundation
import RakerFoundation

/// Finds items in a scan by name, kind, size and age, for Largest Items. The tree knows names,
/// sizes and dates; an item's kind, and when it was last opened, come from the caller, so the
/// filter stays pure and testable.
public struct TreeFilter<Kind: Hashable & Sendable>: Sendable, Hashable {
    /// Part of the name, in any letter case; empty for any name.
    public var name: String
    /// Only items of this kind; nil for any.
    public var kind: Kind?
    /// Smallest size on disk; 0 for any.
    public var minimumSize: UInt64
    /// Only items not opened for this many days, or, when that's unknown, not changed; nil for any.
    public var notOpenedForDays: Int?
    /// Lists hidden items: names starting with a dot, and folders Finder hides, such as Library.
    /// Off, they're left out, and nothing inside them is searched.
    public var showsHidden: Bool
    /// Looks inside packages such as apps and libraries. Off, each package is one item.
    public var showsPackageContents: Bool

    public init(name: String = "", kind: Kind? = nil, minimumSize: UInt64 = 0, notOpenedForDays: Int? = nil,
                showsHidden: Bool = false, showsPackageContents: Bool = false) {
        self.name = name
        self.kind = kind
        self.minimumSize = minimumSize
        self.notOpenedForDays = notOpenedForDays
        self.showsHidden = showsHidden
        self.showsPackageContents = showsPackageContents
    }

    /// Whether name, kind, size or age narrow the list. Then it lists matches from every folder
    /// below the one shown, instead of the folder's own items.
    public var isSearching: Bool {
        !trimmedName.isEmpty || kind != nil || minimumSize > 0 || notOpenedForDays != nil
    }

    /// The same view options, without name, kind, size or age.
    public var cleared: TreeFilter {
        TreeFilter(showsHidden: showsHidden, showsPackageContents: showsPackageContents)
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

    /// Whether a folder's list shows the item: hidden items only on request.
    public func shows(_ index: SizeTree.Index, in tree: SizeTree) -> Bool {
        showsHidden || !tree.flags(of: index).contains(.hidden)
    }

    /// Whether the item is a folder that's listed as one item and not opened: a package, unless
    /// its contents are asked for.
    public func isOneItem(_ index: SizeTree.Index, in tree: SizeTree) -> Bool {
        !showsPackageContents && tree.kind(of: index) == .directory && Packages.isPackage(named: tree.name(of: index))
    }

    /// The items below `folder` that match, largest first, at most `limit`. Nothing once
    /// `isCancelled` says so: a partial list would look complete.
    ///
    /// Files, packages and folders with a kind of their own (such as a developer folder) are
    /// items: they match on everything given, and a package or a folder with a kind counts as
    /// one item, its contents with it. A folder that's just a folder is looked inside, and is
    /// listed itself only when its name matches. Hidden items, and package contents, only on
    /// request.
    /// - Parameters:
    ///   - kindOf: The item's kind; nil for a folder that's just a folder.
    ///   - lastOpened: When the item was last opened, if known. Asked only of items that match
    ///     everything else, largest first, until `limit` are found.
    public func matches(
        in tree: SizeTree, under folder: SizeTree.Index, limit: Int = 500, now: Date = Date(),
        kindOf: (SizeTree.Index) -> Kind?, lastOpened: (SizeTree.Index) -> Date?,
        isCancelled: () -> Bool = { false }
    ) -> [SizeTree.Index] {
        let needle = trimmedName
        var candidates: [SizeTree.Index] = []
        var stack = [folder]
        while let current = stack.popLast() {
            if isCancelled() { return [] }
            for child in tree.children(of: current) where shows(child, in: tree) {
                // Nothing inside a smaller folder can be large enough.
                guard tree.allocatedSize(of: child) >= minimumSize else { continue }
                var isItem = true
                var childKind: Kind??
                if tree.kind(of: child) == .directory {
                    let found = kindOf(child)
                    childKind = .some(found)
                    if Packages.isPackage(named: tree.name(of: child)) {
                        if showsPackageContents { stack.append(child) }
                    } else if found == nil {
                        isItem = false
                        stack.append(child)
                    }
                }
                if let kind {
                    guard isItem, (childKind ?? kindOf(child)) == kind else { continue }
                } else if !isItem, needle.isEmpty {
                    // Size or age alone would list every folder above a big file.
                    continue
                }
                if !needle.isEmpty,
                   tree.name(of: child).range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) == nil {
                    continue
                }
                candidates.append(child)
            }
        }
        candidates.sort { tree.allocatedSize(of: $0) > tree.allocatedSize(of: $1) }
        guard let days = notOpenedForDays else { return Array(candidates.prefix(limit)) }
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        var found: [SizeTree.Index] = []
        for index in candidates {
            if isCancelled() { return [] }
            guard (lastOpened(index) ?? tree.modificationDate(of: index)) < cutoff else { continue }
            found.append(index)
            if found.count == limit { break }
        }
        return found
    }
}

/// Folders that Finder shows as one file, such as an app, a Photos library or a virtual
/// machine. Their extensions are enough to tell: looking at each folder's bundle bit would read
/// the disk for every folder in a scan.
public enum Packages {
    public static func isPackage(named name: String) -> Bool {
        extensions.contains(Paths.pathExtension(name))
    }

    static let extensions: Set<String> = [
        // Apps and the code inside them
        "app", "appex", "bundle", "framework", "plugin", "kext", "xpc", "prefpane", "saver", "qlgenerator",
        "mdimporter", "component", "scptd", "workflow",
        // Libraries apps manage
        "photoslibrary", "photolibrary", "migratedphotolibrary", "musiclibrary", "tvlibrary", "imovielibrary",
        "theater", "fcpbundle", "aplibrary", "logicx", "band",
        // Documents
        "pages", "numbers", "key", "rtfd",
        // Developer
        "xcarchive", "xcodeproj", "xcworkspace", "playground", "dsym", "docarchive", "mlpackage", "xcframework",
        // Installers, disk images and virtual machines
        "pkg", "mpkg", "sparsebundle", "pvm", "vmwarevm", "utm",
    ]
}
