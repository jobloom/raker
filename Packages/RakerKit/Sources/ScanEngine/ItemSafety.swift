import FileSystemKit
import Foundation
import RuleEngine
import SafetyPolicy
import SpaceIndex

/// What removing an item of a scan would mean, in the five bands Space Lens colors by.
public struct ItemSafety: Sendable, Hashable {
    public enum Band: Sendable, Hashable, CaseIterable {
        /// A cache, temporary file, log or build output a rule knows, which rebuilds itself.
        case rebuildsAutomatically
        /// The person's own: removed only when they choose it, after reviewing it.
        case review
        /// Data an app manages, such as its library or database, or a folder that holds some:
        /// removing it here breaks the app, so staging it asks first. Never counted as safe.
        case appData
        /// Synced with a cloud service: removing it here would remove it everywhere, so it can't
        /// go in the Tray.
        case synced
        /// Never removed here: macOS, sign-ins, the home folder and the folders in it, anything
        /// the person excluded or locked, and anything whose state can't be read.
        case protected
    }

    public let band: Band
    /// Whether the person may put it in the Tray: the policy lets them choose it, and it isn't
    /// synced or a symlink. Staging data an app manages still asks first.
    public let mayStage: Bool

    public init(band: Band, mayStage: Bool) {
        self.band = band
        self.mayStage = mayStage
    }
}

/// Works out `ItemSafety` for items of a scanned tree, from the safety policy, the rule pack,
/// each item's cloud status and the library packages the tree holds. It reads metadata only, and
/// some of it from disk, so call it off the main thread.
public struct ItemSafetyClassifier: Sendable {
    /// A rule target, expanded once.
    struct Target: Sendable {
        let components: [String]
        let scope: TargetScope
        let exclude: [String]
        let olderThanDays: Int?
        let onlyOwnedByUser: Bool
        /// The rule says what it finds rebuilds itself.
        let rebuilds: Bool

        /// How deep in a path what the target finds is: a contents target finds what's in its folder.
        var depth: Int { components.count + (scope == .contents ? 1 : 0) }
    }

    private let policy: SafetyPolicy
    private let cloudFiles: any CloudFileChecking
    private let targets: [Target]
    /// The person's exclusions and locked originals, as the policy compares paths.
    private let ruleKeys: [String]
    /// The extensions of library packages and catalog files apps manage, lowercased, to find
    /// candidates in a tree without making a string of every name.
    private let libraryExtensions: [[UInt8]]
    private let now: Date

    /// - Parameters:
    ///   - policy: The policy with the person's exclusions, locked originals and the data apps
    ///     manage, as staging checks it.
    ///   - exclusions, lockedOriginals: The same rules, so a folder that holds one counts as
    ///     protected: removing it would remove them.
    ///   - environment: Where the rules' `~` and variables point.
    ///   - now: When "older than" a number of days counts from.
    public init(policy: SafetyPolicy, cloudFiles: any CloudFileChecking, pack: RulePack,
                exclusions: [String] = [], lockedOriginals: [String] = [],
                environment: PathEnvironment = .current(), now: Date = Date()) {
        self.policy = policy
        self.cloudFiles = cloudFiles
        self.now = now
        ruleKeys = (exclusions + lockedOriginals).compactMap(PathCanonicalizer.comparisonKey(for:))
        targets = pack.activeRules.flatMap { rule in
            rule.targets.compactMap { target -> Target? in
                guard let expanded = PathPattern.expand(target.path, in: environment) else { return nil }
                return Target(components: expanded.split(separator: "/").map(String.init), scope: target.scope,
                              exclude: target.exclude, olderThanDays: target.olderThanDays,
                              onlyOwnedByUser: target.onlyOwnedByUser, rebuilds: rule.safety == .regenerable)
            }
        }
        libraryExtensions = Set(pack.managedData(in: environment).flatMap(\.extensions).map { pathExtension in
            (pathExtension.hasPrefix(".") ? String(pathExtension.dropFirst()) : pathExtension).lowercased()
        }).filter { !$0.isEmpty }.map { Array($0.utf8) }
    }

    /// The folders that hold a library package an app manages somewhere inside, such as a Photos
    /// library moved into a folder of old projects. Only the tree tells these; the policy tells
    /// the rest from paths. One pass over the tree.
    public func foldersHoldingLibraries(in tree: SizeTree, isCancelled: () -> Bool = { false }) -> Set<SizeTree.Index> {
        var holders = Set<SizeTree.Index>()
        guard !libraryExtensions.isEmpty else { return holders }
        for index in 0 ..< tree.count {
            if index % 8192 == 0, isCancelled() { break }
            guard hasLibraryExtension(tree.nameUTF8(of: index)), policy.isLibraryPackage(named: tree.name(of: index))
            else { continue }
            // Every folder on the way up holds it; stop where an earlier package marked the rest.
            var current = tree.parent(of: index)
            while let folder = current, holders.insert(folder).inserted {
                current = tree.parent(of: folder)
            }
        }
        return holders
    }

    /// What removing the item would mean.
    /// - Parameter holdingLibraries: `foldersHoldingLibraries(in:)` for the same tree.
    public func safety(of index: SizeTree.Index, in tree: SizeTree, holdingLibraries: Set<SizeTree.Index>) -> ItemSafety {
        let path = tree.path(of: index)
        let verdict = policy.evaluate(path)
        switch verdict {
        case .denied(.insideAppLibrary), .denied(.photosLibraryInternals):
            // Part of a library: it goes only with the whole library.
            return ItemSafety(band: .appData, mayStage: false)
        case .denied:
            return ItemSafety(band: .protected, mayStage: false)
        case .selectionOnly(.syncedFolder):
            return ItemSafety(band: .synced, mayStage: false)
        case .allowed, .selectionOnly:
            break
        }
        // Removing a folder removes what's in it, including what the person excluded or locked.
        if holdsRuledItem(path) {
            return ItemSafety(band: .protected, mayStage: false)
        }
        let isSymlink = tree.kind(of: index) == .symlink
        let cloud = tree.flags(of: index).contains(.dataless) ? .synced : cloudFiles.status(of: path)
        if verdict == .selectionOnly(.managedByApp) || holdingLibraries.contains(index) {
            return ItemSafety(band: .appData, mayStage: cloud == .local && !isSymlink)
        }
        switch cloud {
        case .synced:
            return ItemSafety(band: .synced, mayStage: false)
        case .unknown:
            // Not known to be local, so it's kept out of the Tray, as staging would.
            return ItemSafety(band: .protected, mayStage: false)
        case .local:
            break
        }
        let rebuilds = verdict.permitsRules && rebuildsAutomatically(path, index: index, in: tree)
        return ItemSafety(band: rebuilds ? .rebuildsAutomatically : .review, mayStage: !isSymlink)
    }

    /// Whether something the person excluded or locked is inside the item.
    public func holdsRuledItem(_ path: String) -> Bool {
        guard !ruleKeys.isEmpty, let key = PathCanonicalizer.comparisonKey(for: path) else { return false }
        let inside = key == "/" ? "/" : key + "/"
        return ruleKeys.contains { $0.hasPrefix(inside) }
    }

    /// Whether the most specific rule target that would find the item says it rebuilds itself,
    /// as the rule would find it: not a name the target leaves out, old enough when the target
    /// asks for that, and owned by the person when it asks for that. A folder whose contents a
    /// target finds stays itself, so only what's inside it counts, and a folder never counts when
    /// it holds something a more careful rule finds.
    private func rebuildsAutomatically(_ path: String, index: SizeTree.Index, in tree: SizeTree) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        if tree.kind(of: index) == .directory {
            let holdsCarefulItems = targets.contains { target in
                !target.rebuilds && target.depth > components.count
                    && zip(target.components, components).allSatisfy { PathPattern.matches(Substring($0), $1) }
            }
            if holdsCarefulItems { return false }
        }
        var best: Target?
        for target in targets where covers(target, components) {
            // The target nearest the item wins, and a tie goes to the more careful rule.
            if let chosen = best, chosen.depth > target.depth || (chosen.depth == target.depth && !chosen.rebuilds) {
                continue
            }
            best = target
        }
        guard let target = best, target.rebuilds else { return false }
        if let days = target.olderThanDays {
            let cutoff = Int64(now.timeIntervalSince1970) - Int64(days) * 86_400
            guard newestModification(in: index, of: tree) < cutoff else { return false }
        }
        if target.onlyOwnedByUser {
            guard let status = try? FileStatus.of(path), status.ownerID == getuid() else { return false }
        }
        return true
    }

    private func covers(_ target: Target, _ components: [String]) -> Bool {
        let count = target.components.count
        switch target.scope {
        case .item: guard count > 0, components.count >= count else { return false }
        case .contents: guard components.count > count else { return false }
        }
        for position in 0 ..< count where !PathPattern.matches(Substring(target.components[position]), components[position]) {
            return false
        }
        let candidate = components[target.scope == .item ? count - 1 : count]
        return !target.exclude.contains { PathPattern.matches(Substring($0), candidate) }
    }

    /// The newest modification time, in seconds, of the item and everything in it.
    private func newestModification(in index: SizeTree.Index, of tree: SizeTree) -> Int64 {
        var newest = Int64(tree.modificationDate(of: index).timeIntervalSince1970)
        var stack = [index]
        while let current = stack.popLast() {
            for child in tree.children(of: current) {
                newest = max(newest, Int64(tree.modificationDate(of: child).timeIntervalSince1970))
                if tree.kind(of: child) == .directory { stack.append(child) }
            }
        }
        return newest
    }

    private func hasLibraryExtension(_ name: ArraySlice<UInt8>) -> Bool {
        guard let dot = name.lastIndex(of: UInt8(ascii: ".")), dot < name.endIndex - 1 else { return false }
        let found = name[(dot + 1)...]
        return libraryExtensions.contains { known in
            known.count == found.count && zip(known, found).allSatisfy { $0 == Self.lowercased($1) }
        }
    }

    private static func lowercased(_ byte: UInt8) -> UInt8 {
        byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z") ? byte + 32 : byte
    }
}
