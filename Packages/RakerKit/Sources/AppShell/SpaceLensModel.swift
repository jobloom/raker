import Foundation
import Observation
import ScanEngine
import SpaceIndex
import VisualizationKit

/// Space Lens's own state: its layout, the treemap laid out for the size on screen, the folder's
/// items for the list beside it, and what removing each item shown would mean
/// (`ItemSafetyClassifier`). That last one reads metadata from disk, so it's worked out off the
/// main thread, for the items the lens asks about as they come on screen; until then an item has
/// no safety, so it's neither colored as safe nor dragged.
@MainActor
@Observable
final class SpaceLensModel {
    /// How Space Lens draws the folder.
    enum Layout: Hashable {
        /// Rings around the folder: the sunburst.
        case rings
        /// Nested rectangles: the treemap.
        case treemap
    }

    /// The scan the caches here are for.
    struct ScanToken: Equatable {
        let root: String
        let finishedAt: Date
        let count: Int

        init(_ report: ScanReport) {
            root = report.tree.rootPath
            finishedAt = report.finishedAt
            count = report.tree.count
        }
    }

    var layout: Layout = .rings

    /// What removing each item asked about would mean, as it's worked out.
    private(set) var safety: [SizeTree.Index: ItemSafety] = [:]

    /// Counts the treemap's layouts. The treemap is laid out while it's drawn, once its size is
    /// known, so what's drawn from its last layout beside it, such as the list's colors, reads
    /// this to be drawn again after a new one.
    private(set) var treemapRevision = 0

    /// Whether the pointer is on the list beside the lens, so hovering a row doesn't scroll the
    /// list under the pointer to show that row.
    @ObservationIgnored var isPointerOnList = false

    @ObservationIgnored private var scan: ScanToken?
    @ObservationIgnored private var scanTree: SizeTree?
    @ObservationIgnored private var classifier: ItemSafetyClassifier?
    @ObservationIgnored private var asked: Set<SizeTree.Index> = []
    @ObservationIgnored private var waiting: [SizeTree.Index] = []
    @ObservationIgnored private var holdingLibraries: Set<SizeTree.Index>?
    @ObservationIgnored private var work: Task<(Set<SizeTree.Index>, [SizeTree.Index: ItemSafety]), Never>?
    /// Ignores work for a scan or rules since replaced.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var sortedChildren: [SizeTree.Index: [SizeTree.Index]] = [:]
    @ObservationIgnored private var treemap: (folder: SizeTree.Index, width: Double, height: Double,
                                              tiles: [TreemapTile<SizeTree.Index>])?

    /// A folder's items, largest first, worked out once per scan.
    func children(of index: SizeTree.Index, in report: ScanReport) -> [SizeTree.Index] {
        guard isCurrent(report) else { return report.tree.largestChildren(of: index) }
        if let known = sortedChildren[index] { return known }
        let sorted = report.tree.largestChildren(of: index)
        sortedChildren[index] = sorted
        return sorted
    }

    /// The treemap of `folder`, three levels deep, for an area of this size, kept until the
    /// folder or the size changes.
    func treemap(of folder: SizeTree.Index, in report: ScanReport, width: Double, height: Double)
        -> [TreemapTile<SizeTree.Index>] {
        // Whole points: a window being resized lays out again only when that shows.
        let width = width.rounded(.down)
        let height = height.rounded(.down)
        if isCurrent(report), let treemap, treemap.folder == folder, treemap.width == width, treemap.height == height {
            return treemap.tiles
        }
        let tree = report.tree
        let tiles = TreemapLayout.tiles(root: folder, value: { Double(tree.allocatedSize(of: $0)) },
                                        children: { self.children(of: $0, in: report) }, width: width, height: height)
        if isCurrent(report) {
            treemap = (folder, width, height, tiles)
            // After the view update that laid it out.
            Task { [weak self] in self?.treemapRevision += 1 }
        }
        return tiles
    }

    /// The keys of the tiles of `folder` laid out last: the ones on screen. None until the
    /// treemap of that folder has been laid out.
    func treemapKeys(of folder: SizeTree.Index) -> [SunburstSegment<SizeTree.Index>.Key] {
        _ = treemapRevision
        guard let treemap, treemap.folder == folder else { return [] }
        return treemap.tiles.map(\.key)
    }

    /// The branch of each first-level tile of `folder` laid out last, which colors it and its row.
    func treemapBranches(of folder: SizeTree.Index) -> [SizeTree.Index: Int] {
        _ = treemapRevision
        guard let treemap, treemap.folder == folder else { return [:] }
        var branches: [SizeTree.Index: Int] = [:]
        for tile in treemap.tiles where tile.depth == 1 {
            if case .item(let index) = tile.key { branches[index] = tile.branch }
        }
        return branches
    }

    /// What removing the item would mean, once worked out; nil until then. Asking starts it.
    /// - Parameter makeClassifier: The classifier for the person's current rules, made the first
    ///   time an item of this scan, or since the rules changed, is asked about.
    func safety(of index: SizeTree.Index, in report: ScanReport,
                makeClassifier: () -> ItemSafetyClassifier?) -> ItemSafety? {
        guard isCurrent(report) else { return nil }
        if let known = safety[index] { return known }
        guard asked.insert(index).inserted else { return nil }
        if classifier == nil { classifier = makeClassifier() }
        waiting.append(index)
        // Items come on screen many at a time: let the view ask about all of them first.
        if waiting.count == 1 {
            Task { [weak self] in self?.classifyWaiting() }
        }
        return nil
    }

    /// Starts afresh for another scan, or none.
    func reset(for report: ScanReport?) {
        generation += 1
        work?.cancel()
        work = nil
        scan = report.map(ScanToken.init)
        scanTree = report?.tree
        classifier = nil
        asked = []
        waiting = []
        holdingLibraries = nil
        sortedChildren = [:]
        treemap = nil
        // Set even when empty, so a lens on screen asks about its items again.
        safety = [:]
    }

    /// The person's exclusions or locked originals changed: work every item out again.
    func forgetSafety() {
        generation += 1
        work?.cancel()
        work = nil
        classifier = nil
        asked = []
        waiting = []
        safety = [:]
    }

    /// Whether the caches are for this scan. The first scan is taken in at once, since nothing
    /// was worked out before it; the hooks start afresh for each later one, and a scan they
    /// missed is taken in after the view update that noticed it.
    private func isCurrent(_ report: ScanReport) -> Bool {
        let token = ScanToken(report)
        guard scan != token else { return true }
        guard scan != nil else {
            scan = token
            scanTree = report.tree
            return true
        }
        Task { [weak self] in
            guard let self, self.scan != token else { return }
            self.reset(for: report)
        }
        return false
    }

    /// Works out the items asked about, one batch at a time; the first batch for a scan also
    /// finds the folders that hold library packages.
    private func classifyWaiting() {
        guard work == nil, !waiting.isEmpty, let classifier, let tree = scanTree else { return }
        let indices = waiting
        waiting = []
        let generation = generation
        let known = holdingLibraries
        let task = Task.detached(priority: .userInitiated) { () -> (Set<SizeTree.Index>, [SizeTree.Index: ItemSafety]) in
            let holders = known ?? classifier.foldersHoldingLibraries(in: tree, isCancelled: { Task.isCancelled })
            var found: [SizeTree.Index: ItemSafety] = [:]
            for index in indices {
                if Task.isCancelled { break }
                found[index] = classifier.safety(of: index, in: tree, holdingLibraries: holders)
            }
            return (holders, found)
        }
        work = task
        Task { [weak self] in
            let (holders, found) = await task.value
            guard let self, self.generation == generation, !task.isCancelled else { return }
            self.work = nil
            if self.holdingLibraries == nil { self.holdingLibraries = holders }
            self.safety.merge(found) { _, new in new }
            // What was asked about meanwhile.
            self.classifyWaiting()
        }
    }
}
