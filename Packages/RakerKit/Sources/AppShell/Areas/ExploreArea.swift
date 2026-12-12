import AppKit
import DesignSystem
import DuplicateEngine
import FileSystemKit
import Foundation
import RakerFoundation
import RakerModel
import SafetyPolicy
import ScanEngine
import SpaceIndex
import SwiftUI
import SystemKit
import VisualizationKit

extension AppModel.Section {
    /// The scanned folder's items, largest first, as a list or as Space Lens.
    public static let largest = Self(rawValue: "largest")
    /// What's in Downloads, and what chat apps saved.
    public static let downloads = Self(rawValue: "downloads")
    /// Large files, and files not opened in a long time, in the folder scanned.
    public static let largeAndOld = Self(rawValue: "largeAndOld")
    /// Screenshots and screen recordings by month, and what Music, TV and Podcasts keep downloaded.
    public static let screenshots = Self(rawValue: "screenshots")
    /// Exact copies in the folder scanned, and which copy stays.
    public static let duplicates = Self(rawValue: "duplicates")
}

extension TrayItem.Source {
    /// Screenshots and screen recordings, from Screenshots & Media.
    static let screenshots = Self("screenshots")
}

extension SidebarArea {
    /// Explore: what takes up space in the folder scanned, and files worth a second look.
    static let explore = SidebarArea(
        heading: "Explore",
        screens: [
            SectionScreen(
                section: .largest, title: "Largest Items", symbol: "chart.bar.doc.horizontal", tint: Palette.lagoon,
                stagesItems: true,
                content: { AnyView(LargestItemsView(model: $0)) },
                inspector: { AnyView(LocationInspectorView(model: $0)) },
                hasInspector: { $0.report != nil },
                inspectedFinding: { $0.explorerFinding },
                toggleStaged: { app, finding in app.toggleExplorerStaging(finding) }),
            SectionScreen(
                section: .downloads, title: "Downloads & Installers", symbol: "arrow.down.circle", tint: Palette.ochre,
                stagesItems: true,
                content: { AnyView(PersonalFilesView(model: $0, list: .downloads)) },
                hasInspector: { $0.hasResults($0.downloadsPhase) && !$0.downloadsFindings.isEmpty },
                inspectedFinding: { app in
                    app.inspectedIDs[.downloads].flatMap { id in app.downloadsFindings.first { $0.id == id } }
                },
                toggleStaged: { app, finding in app.downloadsSelection.formSymmetricDifference([finding.id]) }),
            SectionScreen(
                section: .largeAndOld, title: "Large & Old", symbol: "clock.badge.exclamationmark", tint: Palette.lagoon,
                stagesItems: true,
                content: { AnyView(PersonalFilesView(model: $0, list: .largeAndOld)) },
                hasInspector: { $0.hasResults($0.largePhase) && !$0.largeFindings.isEmpty },
                inspectedFinding: { app in
                    app.inspectedIDs[.largeAndOld].flatMap { id in app.largeFindings.first { $0.id == id } }
                },
                toggleStaged: { app, finding in app.largeSelection.formSymmetricDifference([finding.id]) }),
            SectionScreen(
                section: .screenshots, title: "Screenshots & Media", symbol: "camera.viewfinder", tint: Palette.iris,
                stagesItems: true,
                content: { AnyView(ScreenshotsView(app: $0, model: $0.screenshots)) },
                hasInspector: { $0.hasResults($0.screenshots.phase) && !$0.screenshots.findings.isEmpty },
                inspectedFinding: { app in
                    app.inspectedIDs[.screenshots].flatMap { id in app.screenshots.findings.first { $0.id == id } }
                },
                toggleStaged: { app, finding in app.screenshotsSelection.formSymmetricDifference([finding.id]) }),
            SectionScreen(
                section: .duplicates, title: "Duplicates", symbol: "square.on.square", tint: Palette.iris,
                stagesItems: true,
                content: { AnyView(DuplicatesView(model: $0)) },
                hasInspector: { $0.hasResults($0.duplicatesPhase) && !$0.duplicateSets.isEmpty },
                inspectedFinding: { app in app.inspectedIDs[.duplicates].flatMap { app.duplicateFinding(at: $0) } },
                toggleStaged: { app, finding in app.duplicatesSelection.formSymmetricDifference([finding.path]) }),
        ],
        traySources: [
            .largest: "Largest Items", .downloads: "Downloads", .largeAndOld: "Large & Old", .duplicates: "Duplicate",
            .screenshots: "Screenshots",
        ],
        evidenceLines: [
            ScreenshotFinder.takenEvidence: { values in
                values.first.flatMap { try? Date($0, strategy: .iso8601) }
                    .map { ("Taken", $0.formatted(date: .abbreviated, time: .shortened)) }
            },
        ],
        scanFinished: { app, report in
            app.spaceLens.reset(for: report)
            app.refreshLargeFiles()
        },
        cleaned: { app, cleaned in app.exploreCleaned(cleaned) },
        userRulesChanged: { app in
            app.spaceLens.forgetSafety()
            app.exploreRulesChanged()
        },
        stageDropped: { app, id in app.exploreStageDropped(id) },
        windowsClosed: { app in app.spaceLens.reset(for: nil) })
}

/// Explore's items in the View menu.
struct ExploreCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Button(model.largestMode == .lens ? "Show as List" : "Show Space Lens") {
                model.selection = .largest
                model.largestMode = model.largestMode == .lens ? .list : .lens
            }
            .keyboardShortcut("l", modifiers: .command)
            .disabled(model.report == nil)
            Button(model.largestMode == .lens && model.spaceLens.layout == .treemap ? "Show Space Lens as Rings"
                : "Show Space Lens as a Treemap") {
                let treemap = model.largestMode == .lens && model.spaceLens.layout == .treemap
                model.selection = .largest
                model.largestMode = .lens
                model.spaceLens.layout = treemap ? .rings : .treemap
            }
            .keyboardShortcut("l", modifiers: [.command, .option])
            .disabled(model.report == nil)
        }
    }
}

// MARK: - Explore's feature models

extension AppModel {
    public enum LargestMode: Hashable {
        case list
        case lens
    }

    public enum LensColoring: Hashable {
        case folder
        case age
        /// What removing each item would mean (`ItemSafety`).
        case safety
    }

    /// Space Lens's layout, its caches and what each item it shows would mean to remove.
    var spaceLens: SpaceLensModel { featureModel { SpaceLensModel() } }

    /// Space Lens for the folder shown, five rings deep, computed once per folder and scan.
    public var lensSegments: [SunburstSegment<SizeTree.Index>] {
        guard let tree = report?.tree else { return [] }
        let folder = browsedIndex ?? tree.root
        if let cache = lensCache, cache.folder == folder {
            return cache.segments
        }
        let segments = SunburstLayout.segments(
            root: folder,
            value: { Double(tree.allocatedSize(of: $0)) },
            children: { tree.largestChildren(of: $0) }
        )
        lensCache = (folder, segments)
        return segments
    }

    /// The hovered segment, the folders around it back to the center, and the segments inside it.
    public var lensHighlight: Set<SunburstSegment<SizeTree.Index>.Key> {
        lensHighlight(among: lensSegments.map(\.key))
    }

    /// What Space Lens keeps lit while an item is hovered, in the lens or in the list beside it:
    /// the item, the folders around it back to the one shown, and, among the segments or tiles
    /// `shown`, everything inside it. The rest fades.
    func lensHighlight(among shown: [SunburstSegment<SizeTree.Index>.Key]) -> Set<SunburstSegment<SizeTree.Index>.Key> {
        guard let hovered = lensHovered, let tree = report?.tree else { return [] }
        var keys: Set<SunburstSegment<SizeTree.Index>.Key> = [hovered]
        var current: SizeTree.Index?
        switch hovered {
        case .item(let index): current = tree.parent(of: index)
        case .smaller(let parent): current = parent
        }
        let folder = browsedIndex ?? tree.root
        while let index = current, index != folder {
            keys.insert(.item(index))
            current = tree.parent(of: index)
        }
        guard case .item(let item) = hovered else { return keys }
        /// Whether `index` is `item` or inside it, below the folder shown.
        func isInside(_ index: SizeTree.Index) -> Bool {
            var current: SizeTree.Index? = index
            while let step = current, step != folder {
                if step == item { return true }
                current = tree.parent(of: step)
            }
            return false
        }
        for key in shown {
            switch key {
            case .item(let index): if isInside(index) { keys.insert(key) }
            case .smaller(let parent): if isInside(parent) { keys.insert(key) }
            }
        }
        // A row of an item too small to draw on its own lights up the smaller items holding it.
        if !shown.contains(.item(item)) {
            var step = item
            while let parent = tree.parent(of: step) {
                if shown.contains(.smaller(parent: parent)) {
                    keys.insert(.smaller(parent: parent))
                    break
                }
                if parent == folder { break }
                step = parent
            }
        }
        return keys
    }

    /// The row of the list beside Space Lens that the hovered segment or tile belongs to: the
    /// folder's own item on its way to the center. Nil for the folder's smaller items together.
    public var lensHoveredRow: SizeTree.Index? {
        guard let hovered = lensHovered, let tree = report?.tree else { return nil }
        let folder = browsedIndex ?? tree.root
        var current: SizeTree.Index
        switch hovered {
        case .item(let index): current = index
        case .smaller(let parent):
            guard parent != folder else { return nil }
            current = parent
        }
        while let parent = tree.parent(of: current), parent != folder {
            current = parent
        }
        return tree.parent(of: current) == folder ? current : nil
    }

    /// The folder's items for the list beside Space Lens, largest first: everything, as the lens
    /// maps everything, up to the list's limit.
    public var lensRows: [SizeTree.Index] {
        guard let report else { return [] }
        let folder = browsedIndex ?? report.tree.root
        return Array(spaceLens.children(of: folder, in: report).prefix(Self.largestRowLimit))
    }

    /// Space Lens as a treemap of the folder shown, for an area of this size.
    public func lensTreemap(width: Double, height: Double) -> [TreemapTile<SizeTree.Index>] {
        guard let report else { return [] }
        return spaceLens.treemap(of: browsedIndex ?? report.tree.root, in: report, width: width, height: height)
    }

    /// What removing the item would mean, once worked out off the main thread; nil until then.
    /// Asking starts it, so a lens asks about what it shows.
    public func lensSafety(of index: SizeTree.Index) -> ItemSafety? {
        guard let report else { return nil }
        return spaceLens.safety(of: index, in: report) {
            guard case .success(let pack) = rulePack else { return nil }
            return ItemSafetyClassifier(policy: userRulePolicy, cloudFiles: cloudFiles, pack: pack)
        }
    }

    /// What dragging the item from Space Lens or the list beside it carries to the Tray, when it
    /// may go there; nil otherwise, so it can't be dragged. The Tray stages it as Add to Tray
    /// would, asking first for data an app manages.
    func lensDrag(for index: SizeTree.Index) -> LensDrag? {
        guard let tree = report?.tree, lensSafety(of: index)?.mayStage == true else { return nil }
        let isFolder = tree.kind(of: index) == .directory
        return LensDrag(
            payload: { [weak self] in self?.lensDragPayload(for: index) ?? "" },
            title: { tree.name(of: index) },
            symbol: isFolder ? "folder" : "doc")
    }

    /// The payload, made as the drag starts: the ID of the finding staging the item makes, as
    /// rows of other lists carry theirs. Nil when the item is gone or has become a symlink.
    func lensDragPayload(for index: SizeTree.Index) -> String? {
        guard let tree = report?.tree else { return nil }
        return makeExplorerFinding(tree: tree, index: index, explanation: nil).map(AppModel.dragPayload(for:))
    }

    /// The most rows Largest Items lists: the largest ones.
    public nonisolated static let largestRowLimit = 500

    /// What Spotlight and the download records say about an item in Largest Items.
    public struct ItemDetails: Sendable, Equatable {
        public let lastOpened: Date?
        public let source: String?
    }

    /// The rows of Largest Items, largest first: the filters' matches while they narrow the list
    /// (none until the first search finishes), otherwise the folder's own items, hidden ones only
    /// on request.
    public var largestRows: [SizeTree.Index] {
        guard let tree = report?.tree else { return [] }
        if largestFilter.isSearching { return largestMatches ?? [] }
        let folder = browsedIndex ?? tree.root
        return Array(tree.largestChildren(of: folder).lazy.filter { self.largestFilter.shows($0, in: tree) }
            .prefix(Self.largestRowLimit))
    }

    /// The hidden items the list leaves out of the folder shown, and the space they take; nil
    /// when there are none or hidden items are shown. Library and dot folders can be large, so
    /// the list says how much it isn't showing.
    public var largestHiddenItems: (count: Int, bytes: UInt64)? {
        guard !largestFilter.showsHidden, let tree = report?.tree else { return nil }
        var count = 0
        var bytes: UInt64 = 0
        for child in tree.children(of: browsedIndex ?? tree.root) where tree.flags(of: child).contains(.hidden) {
            count += 1
            bytes &+= tree.allocatedSize(of: child)
        }
        return count == 0 ? nil : (count, bytes)
    }

    /// Takes name, kind, size and age off the list, keeping whether hidden items and package
    /// contents show.
    public func clearLargestFilters() {
        largestFilter = largestFilter.cleared
    }

    /// Looks for the filters' matches off the main thread, a moment after the last change, so
    /// typing a name doesn't search at every key.
    /// - Parameter keepingMatches: Keep showing the last matches until the new ones are in, as
    ///   when a filter changes; otherwise the list waits empty, as for another folder or scan.
    func refreshLargestSearch(keepingMatches: Bool) {
        largestSearchTask?.cancel()
        largestSearchCancellation?.cancel()
        largestSearchGeneration += 1
        guard let tree = report?.tree, largestFilter.isSearching else {
            largestMatches = nil
            isFilteringLargest = false
            let filter = largestFilter
            keepLargestSelection { tree, index in
                tree.parent(of: index) == (self.browsedIndex ?? tree.root) && filter.shows(index, in: tree)
            }
            return
        }
        if !keepingMatches { largestMatches = nil }
        let filter = largestFilter
        let folder = browsedIndex ?? tree.root
        let metadata = metadata
        let cancellation = CancellationFlag()
        let generation = largestSearchGeneration
        largestSearchCancellation = cancellation
        isFilteringLargest = true
        largestSearchTask = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let found = await Task.detached(priority: .userInitiated) {
                filter.matches(in: tree, under: folder, limit: Self.largestRowLimit,
                               kindOf: { StorageKindClassifier.kind(of: $0, in: tree) },
                               lastOpened: { metadata.lastOpened(tree.path(of: $0)) },
                               isCancelled: { cancellation.isCancelled })
            }.value
            guard !Task.isCancelled, !cancellation.isCancelled, generation == largestSearchGeneration else { return }
            largestMatches = found
            isFilteringLargest = false
            let listed = Set(found)
            keepLargestSelection { _, index in listed.contains(index) }
        }
    }

    /// Deselects rows the list no longer shows, so the inspector never describes an item that
    /// isn't on screen.
    private func keepLargestSelection(_ isListed: (SizeTree, SizeTree.Index) -> Bool) {
        guard let tree = report?.tree, !largestSelection.isEmpty else { return }
        let kept = largestSelection.filter { isListed(tree, $0) }
        if kept != largestSelection { largestSelection = kept }
    }

    /// Reads when each listed item was last opened and where it came from, for the ones not read
    /// yet. Folders that are just folders have neither; packages, such as apps, do.
    public func loadLargestDetails(for indices: [SizeTree.Index]) async {
        guard let tree = report?.tree else { return }
        let paths = indices.compactMap { index -> String? in
            guard tree.kind(of: index) != .directory || Packages.isPackage(named: tree.name(of: index))
            else { return nil }
            let path = tree.path(of: index)
            return largestDetails[path] == nil ? path : nil
        }
        guard !paths.isEmpty else { return }
        let metadata = metadata
        let read = await Task.detached(priority: .utility) {
            var details: [String: ItemDetails] = [:]
            for path in paths {
                details[path] = ItemDetails(lastOpened: metadata.lastOpened(path), source: metadata.downloadSource(path)?.site)
            }
            return details
        }.value
        // Another scan since: its rows ask for their own details.
        guard report?.tree.rootPath == tree.rootPath, report?.tree.count == tree.count else { return }
        largestDetails.merge(read) { _, new in new }
    }

    /// The two lists of personal files: everything in Downloads, and large or old files.
    public enum PersonalList: Hashable, Sendable {
        case downloads
        case largeAndOld
    }

    /// Opens Largest Items on everything of one kind in the scanned folder, hidden items
    /// included, as the Overview's ring counts them.
    public func showLargest(of kind: StorageKind) {
        guard let tree = report?.tree else { return }
        largestFilter = TreeFilter(kind: kind, showsHidden: true)
        largestMode = .list
        largestSelection = []
        browsedIndex = tree.root
        ringHovered = nil
        isPointerOnRing = false
        selection = .largest
    }

    // MARK: Personal files

    /// Scans Downloads and lists what's there. Asking is what triggers macOS's prompt for
    /// access to Downloads, at the moment the user wants it.
    public func scanDownloads() {
        downloadsTask?.cancel()
        downloadsCancellation?.cancel()
        let cancellation = CancellationFlag()
        downloadsCancellation = cancellation
        downloadsPhase = .scanning
        let path = ScanScopeChoice.downloads.path
        let finder = makeFinder()
        // Chat apps' folders are in Documents: look only once Raker may read it, so scanning
        // Downloads never makes macOS ask about another folder.
        let lookInDocuments = access[.documents] == .granted
        downloadsTask = Task {
            guard !Task.isCancelled else { return }
            do throws(ScanError) {
                let report = try await engine.scan(ScanScope(path: path))
                guard !Task.isCancelled, report.completed else { return }
                let tree = report.tree
                learnAccess { $0.learn(fromScanOf: tree.rootPath, skipped: report.skipped, homeDirectory: NSHomeDirectory()) }
                var findings = await Task.detached(priority: .userInitiated) {
                    finder.downloads(in: tree, cancellation: cancellation)
                }.value
                var skipped = report.skipped
                var chatFolders: [ChatDownloadFolder] = []
                for folder in lookInDocuments ? PersonalFileFinder.chatDownloadFolders() : [] {
                    guard !Task.isCancelled,
                          let chat = try? await engine.scan(ScanScope(path: folder.path)), chat.completed
                    else { continue }
                    let chatTree = chat.tree
                    findings += await Task.detached(priority: .userInitiated) {
                        finder.chatDownloads(in: chatTree, from: folder, cancellation: cancellation)
                    }.value
                    skipped += chat.skipped
                    chatFolders.append(folder)
                }
                guard !Task.isCancelled else { return }
                findings.sort { $0.size.allocated > $1.size.allocated }
                downloadsFindings = findings
                downloadsSkipped = skipped
                chatDownloadFolders = chatFolders
                restage(from: .downloads, keepingOnly: findings)
                downloadsPhase = .finished
            } catch {
                guard !Task.isCancelled else { return }
                learnAccess(from: error)
                downloadsPhase = .failed(Self.describe(error))
            }
        }
    }

    /// Lists large or long-unopened files from the last scan of the current scope.
    public func refreshLargeFiles() {
        largeTask?.cancel()
        largeCancellation?.cancel()
        guard let tree = report?.tree else {
            largePhase = .idle
            largeFindings = []
            return
        }
        largePhase = .scanning
        let finder = makeFinder()
        let criteria = largeCriteria
        let cancellation = CancellationFlag()
        largeCancellation = cancellation
        largeTask = Task {
            let findings = await Task.detached(priority: .userInitiated) {
                finder.largeFiles(in: tree, criteria: criteria, cancellation: cancellation)
            }.value
            guard !Task.isCancelled else { return }
            largeFindings = findings
            // Items the new criteria leave out stay staged: the person chose them.
            restage(from: .largeAndOld, keepingOnly: nil, updating: findings)
            largePhase = .finished
        }
    }

    public func cancelPersonalScan(_ list: PersonalList) {
        switch list {
        case .downloads:
            downloadsTask?.cancel()
            downloadsCancellation?.cancel()
            downloadsPhase = downloadsFindings.isEmpty ? .idle : .finished
        case .largeAndOld:
            largeTask?.cancel()
            largeCancellation?.cancel()
            largePhase = largeFindings.isEmpty ? .idle : .finished
        }
    }

    public func findings(for list: PersonalList) -> [Finding] {
        list == .downloads ? downloadsFindings : largeFindings
    }

    /// Selects installers whose app is already installed, the safest things to remove from
    /// Downloads, adding to what's chosen. Never app data, whatever its name.
    public func selectInstallersOfInstalledApps() {
        downloadsSelection = BulkSelection.adding(downloadsFindings, where: { finding in
            finding.evidence.contains { if case .appInstalled = $0 { true } else { false } }
        }, to: downloadsSelection, keptCopies: keptCopyPaths)
    }

    // MARK: Bulk selection

    /// Downloads or Large & Old in groups by kind, the largest group first.
    public func findingGroups(for list: PersonalList) -> [FindingGroup] {
        BulkSelection.groups(findings(for: list), by: list == .downloads ? downloadsKind(of:) : largeFileKind(of:))
    }

    /// Chooses every item of a kind (`group`, or every kind when nil) not opened for `days`, or
    /// opened any time when nil, adding to what's chosen. Synced items, data apps manage and the
    /// copies of duplicates that stay are never chosen this way.
    public func selectFindings(in list: PersonalList, group: String? = nil, notOpenedForDays days: Int? = nil) {
        let listed = group.map { id in findingGroups(for: list).first { $0.id == id }?.findings ?? [] } ?? findings(for: list)
        let now = Date()
        setSelection(of: list, to: BulkSelection.adding(listed, where: { finding in
            days.map { BulkSelection.isUnused(finding, forDays: $0, now: now) } ?? true
        }, to: selection(of: list), keptCopies: keptCopyPaths))
    }

    /// Chooses or clears a whole group, leaving what can't be chosen in bulk as it is.
    public func setGroup(_ group: FindingGroup, selected: Bool, in list: PersonalList) {
        let current = selection(of: list)
        setSelection(of: list, to: selected
            ? BulkSelection.adding(group.findings, where: { _ in true }, to: current, keptCopies: keptCopyPaths)
            : BulkSelection.removing(group.findings, from: current, keptCopies: keptCopyPaths))
    }

    /// Chooses every item that isn't chosen and clears every one that is, except what can't be
    /// chosen in bulk, which keeps its state.
    public func invertSelection(in list: PersonalList) {
        setSelection(of: list, to: BulkSelection.inverting(selection(of: list), in: findings(for: list),
                                                           keptCopies: keptCopyPaths))
    }

    /// Whether a bulk choice may take the item: not synced, not data an app manages, and not the
    /// copy of a duplicate that stays.
    public func isBulkSelectable(_ finding: Finding) -> Bool {
        BulkSelection.isSelectable(finding, keptCopies: keptCopyPaths)
    }

    /// Paths of the copies that stay in the duplicate sets found. Staging one from another list
    /// would leave its set with nothing kept, so bulk choices anywhere leave them out.
    private var keptCopyPaths: Set<String> {
        Set(duplicateSets.map { keeper(of: $0).path })
    }

    private func selection(of list: PersonalList) -> Set<String> {
        list == .downloads ? downloadsSelection : largeSelection
    }

    private func setSelection(of list: PersonalList, to selection: Set<String>) {
        switch list {
        case .downloads: downloadsSelection = selection
        case .largeAndOld: largeSelection = selection
        }
    }

    // MARK: Duplicates

    /// Compares files in the last scan of the current scope. Reads file contents, on this Mac.
    public func findDuplicates() {
        guard let tree = report?.tree else { return }
        duplicatesTask?.cancel()
        duplicatesPhase = .scanning
        duplicateProgress = nil
        let finder = DuplicateFinder(options: .init(exclusions: userRules.exclusions, managedData: managedData), cloudFiles: cloudFiles)
        duplicatesTask = Task {
            let sets = await finder.find(in: tree) { progress in
                Task { @MainActor in self.duplicateProgress = progress }
            }
            guard !Task.isCancelled else { return }
            duplicateSets = sets
            keeperOverrides = [:]
            // Copies staged before stay staged, now naming this comparison's kept copy.
            stageDuplicates(duplicatesSelection)
            duplicatesPhase = .finished
        }
    }

    public func cancelDuplicates() {
        duplicatesTask?.cancel()
        duplicatesPhase = .idle
    }

    /// The copy that stays: a locked original if there is one, then a copy an app manages,
    /// otherwise the user's choice, otherwise the copy in the highest-ranked preferred folder,
    /// otherwise the strategy's suggestion.
    public func keeper(of set: DuplicateSet) -> DuplicateFile {
        if !set.files.contains(where: { isLocked($0.path) || $0.isProtected }),
           let path = keeperOverrides[set.id], let file = set.files.first(where: { $0.path == path }) {
            return file
        }
        return duplicateStrategy.keeper(in: set, locked: userRules.lockedOriginals,
                                        preferred: preferredFolders.map(\.path))
    }

    /// Keeps this copy instead, and makes sure it isn't selected for removal.
    public func keep(_ file: DuplicateFile, in set: DuplicateSet) {
        keeperOverrides[set.id] = file.path
        duplicatesSelection.remove(file.path)
    }

    /// Selects every copy except the one that stays in each set, and copies apps manage, which
    /// always stay.
    public func selectAllDuplicates() {
        duplicatesSelection = Set(duplicateSets.flatMap { set in
            let keeper = keeper(of: set).path
            return set.files.filter { $0.path != keeper && !$0.isProtected }.map(\.path)
        })
    }

    private func makeFinder() -> PersonalFileFinder {
        PersonalFileFinder(metadata: metadata, installedAppNames: ApplicationsFolder.installedAppNames(),
                           exclusions: userRules.exclusions, lockedOriginals: userRules.lockedOriginals,
                           managedData: managedData, cloudFiles: cloudFiles)
    }

    // MARK: Preferred folders

    /// Adds a folder whose duplicates stay, ranked below the others, and moves each set's star.
    public func addPreferredFolder(_ path: String) {
        guard !preferredFolders.contains(where: { $0.path == path }) else { return }
        try? database?.userRules.add(UserRule(path: path, kind: .preferFolder))
        preferredFoldersChanged()
    }

    public func removePreferredFolder(_ rule: UserRule) {
        try? database?.userRules.remove(id: rule.id)
        preferredFoldersChanged()
    }

    /// Moves a preferred folder up (a negative offset) or down the ranking.
    public func movePreferredFolder(_ rule: UserRule, by offset: Int) {
        var ids = preferredFolders.map(\.id)
        guard let from = ids.firstIndex(of: rule.id) else { return }
        let to = min(max(from + offset, 0), ids.count - 1)
        guard to != from else { return }
        ids.insert(ids.remove(at: from), at: to)
        try? database?.userRules.rank(ids)
        preferredFoldersChanged()
    }

    /// Staged copies name their set's new kept copy, and a staged copy that's now kept leaves
    /// the Tray.
    private func preferredFoldersChanged() {
        refreshUserRules()
        stageDuplicates(duplicatesSelection)
    }

    /// The file or folder in focus in Largest Items: the selected row, or the folder shown.
    public var inspectedLocation: SizeTree.Index? {
        guard let tree = report?.tree else { return nil }
        return largestSelection.first ?? browsedIndex ?? tree.root
    }

    /// Whether a duplicate is a copy of its set that stays: the kept copy, or one an app manages.
    public func isKeptCopy(_ finding: Finding) -> Bool {
        guard finding.category == "duplicates",
              let set = duplicateSets.first(where: { $0.files.contains { $0.path == finding.path } })
        else { return false }
        return keeper(of: set).path == finding.path || set.files.contains { $0.path == finding.path && $0.isProtected }
    }

    /// Stages or unstages the location in focus in Largest Items. Staging app data asks first.
    func toggleExplorerStaging(_ finding: Finding) {
        if tray.contains(finding.id) {
            updateTray { $0.unstage(finding.id) }
        } else if canStageFromExplorer(finding) {
            stageAsking([TrayItem(finding: markingHeldAppData(finding, at: inspectedLocation), source: .largest)])
        }
    }

    /// Whether something found while exploring may go in the Tray, as the Tray itself checks
    /// (`mayStage(_:)`): only what the safety policy lets a person choose, never synced items,
    /// and never a folder holding something the person excluded or locked, which removing the
    /// folder would take along. Device backups stay too, with the folders holding them and
    /// anything in one, which removing alone would break the backup: a backup goes only whole,
    /// from Clean › Device Backups, after a question that names its device.
    public func canStageFromExplorer(_ finding: Finding) -> Bool {
        mayStage(finding) && DeviceBackups.locationOnDisk(of: finding.path) == nil
    }

    /// Stages or unstages several rows of Largest Items at once. Staging app data asks first.
    public func setStaged(_ indices: Set<SizeTree.Index>, _ staged: Bool) {
        guard let tree = report?.tree else { return }
        let findings = indices.compactMap { index in
            makeExplorerFinding(tree: tree, index: index, explanation: explain(tree.path(of: index)))
                .map { markingHeldAppData($0, at: index) }
        }
        guard staged else {
            updateTray { tray in
                for finding in findings { tray.unstage(finding.id) }
            }
            return
        }
        stageAsking(findings.filter(canStageFromExplorer).map { TrayItem(finding: $0, source: .largest) })
    }

    /// The finding, marked as app data when the folder it is holds a library package an app
    /// manages, such as a Photos library moved into it. Only the scan's tree tells that.
    private func markingHeldAppData(_ finding: Finding, at index: SizeTree.Index?) -> Finding {
        guard finding.managingApp == nil, let tree = report?.tree, let index, tree.path(of: index) == finding.path,
              tree.kind(of: index) == .directory, let managed = userRulePolicy.managedLocation(of: index, in: tree)
        else { return finding }
        var marked = finding
        marked.constraints.append(managed.constraint)
        return marked
    }

    /// Explains the location in focus in Largest Items and prepares it for staging.
    func inspectLocation() {
        guard selection == .largest, let tree = report?.tree, let index = inspectedLocation else {
            locationExplanation = nil
            explorerFinding = nil
            return
        }
        let path = tree.path(of: index)
        if locationExplanation?.path != path {
            locationExplanation = explain(path)
        }
        explorerFinding = makeExplorerFinding(tree: tree, index: index, explanation: locationExplanation)
        loadThumbnail()
    }

    /// The answer to "what is this?", without measuring: the tree already has the sizes.
    private func explain(_ path: String) -> LocationExplanation? {
        guard case .success(let pack) = rulePack else { return nil }
        return LocationExplainer(pack: pack, apps: apps).explain(path, measuring: false)
    }

    /// A finding for something chosen while exploring. It's the person's own choice, so it
    /// always goes to the Trash, and the executor checks the policy allows choosing it.
    private func makeExplorerFinding(tree: SizeTree, index: SizeTree.Index, explanation: LocationExplanation?) -> Finding? {
        let path = tree.path(of: index)
        guard let status = try? FileStatus.of(path), !status.isSymlink else { return nil }
        var evidence: [Evidence] = []
        if let owner = explanation?.owner {
            switch owner.status {
            case .installed: evidence.append(.owner(name: owner.name, bundleID: owner.bundleID))
            case .notInstalled: evidence.append(.ownerNotInstalled(bundleID: owner.bundleID ?? owner.name))
            case .system, .unknown: break
            }
        }
        let managed = userRulePolicy.managedLocation(of: path)
        var constraints: [Constraint] = managed.map { [$0.constraint] } ?? []
        if tree.flags(of: index).contains(.dataless) || userRulePolicy.evaluate(path) == .selectionOnly(.syncedFolder)
            || cloudFiles.mayBeSynced(path) {
            constraints.append(.synced(provider: "cloud"))
        }
        let description: String
        if let managed {
            description = managed.findingExplanation
        } else if let rule = explanation?.rule {
            description = "\(rule.title). \(rule.explanation)"
        } else if let known = explanation?.knownLocation, explanation?.knownLocationIsExact == true {
            description = "\(known.title). \(known.explanation)"
        } else {
            description = "You chose it in Largest Items."
        }
        return Finding(
            id: "largest:\(path)",
            subject: .file(FileRef(path: path, identity: status.identity)),
            category: "explore",
            safety: .review,
            size: tree.size(of: index),
            evidence: evidence,
            explanation: description,
            constraints: constraints
        )
    }

    /// A finding for one copy in a duplicate set, as staging it would create.
    fileprivate func duplicateFinding(at path: String) -> Finding? {
        guard let set = duplicateSets.first(where: { $0.files.contains { $0.path == path } }),
              let file = set.files.first(where: { $0.path == path })
        else { return nil }
        let keeper = keeper(of: set)
        if let staged = set.findings(removing: [path], keeping: keeper).first {
            return staged
        }
        if let managed = file.managedBy {
            return Finding(
                id: "duplicates:\(path)",
                subject: .file(FileRef(path: path, identity: file.identity)),
                category: "duplicates",
                safety: .review,
                size: SizeEstimate(logical: set.size, allocated: set.allocatedPerCopy, reclaimable: file.reclaimable),
                explanation: "\(managed.findingExplanation) This copy always stays.",
                constraints: [managed.constraint]
            )
        }
        return Finding(
            id: "duplicates:\(path)",
            subject: .file(FileRef(path: path, identity: file.identity)),
            category: "duplicates",
            safety: .review,
            size: SizeEstimate(logical: set.size, allocated: set.allocatedPerCopy, reclaimable: file.reclaimable),
            explanation: "The copy that stays. Its \(set.files.count - 1) other cop\(set.files.count == 2 ? "y is" : "ies are") identical."
        )
    }

    public var downloadsSelection: Set<String> {
        get { tray.ids(from: .downloads) }
        set { stage(newValue, from: .downloads, among: downloadsFindings) }
    }

    public var largeSelection: Set<String> {
        get { tray.ids(from: .largeAndOld) }
        set { stage(newValue, from: .largeAndOld, among: largeFindings) }
    }

    /// Paths of copies staged for removal. A set's kept copy is never among them.
    public var duplicatesSelection: Set<String> {
        get { Set(tray.items(from: .duplicates).map(\.finding.path)) }
        set { stageDuplicates(newValue) }
    }

    /// Stages the chosen copies of the sets on screen, each naming its set's current kept
    /// copy, which is never staged itself. Copies staged from earlier comparisons stay.
    func stageDuplicates(_ paths: Set<String>) {
        var onScreen = Set<String>()
        var staged: [Finding] = []
        for set in duplicateSets {
            onScreen.formUnion(set.files.map(\.path))
            staged += set.findings(removing: paths, keeping: keeper(of: set))
        }
        let stagedIDs = Set(staged.map(\.id))
        updateTray { tray in
            tray.unstage { $0.source == .duplicates && onScreen.contains($0.finding.path) && !stagedIDs.contains($0.id) }
            for finding in staged {
                tray.stage(TrayItem(finding: finding, source: .duplicates))
            }
        }
    }
}

// MARK: - Screenshots & Media

extension AppModel {
    /// Screenshots by month, and what Music, TV and Podcasts keep downloaded.
    public var screenshots: ScreenshotsModel { featureModel { ScreenshotsModel() } }

    /// Looks for screenshots and measures downloaded media. Reading the screenshot folder is
    /// what makes macOS ask about it, at the moment the person wants it; screenshots Spotlight
    /// knows of elsewhere are read only where macOS already lets Raker in, so a search never
    /// makes macOS ask about another folder.
    public func findScreenshots() {
        let model = screenshots
        let home = model.home
        let (spotlight, flag, metadata, cloudFiles, managedData) = (model.spotlight, model.flag, metadata, cloudFiles, managedData)
        let (exclusions, lockedOriginals, access) = (userRules.exclusions, userRules.lockedOriginals, access)
        model.find(prepare: { location in
            let finder = ScreenshotFinder(
                home: home, location: location, spotlight: spotlight, flag: flag, metadata: metadata, exclusions: exclusions,
                lockedOriginals: lockedOriginals, managedData: managedData, cloudFiles: cloudFiles)
            return (finder, Self.readGate(home: home, asking: location.folder, access: access))
        }, found: { [weak self] report in
            self?.screenshotsFound(report, home: home)
        })
    }

    /// Screenshots staged from Screenshots & Media. Setting it stages and unstages listed items to match.
    public var screenshotsSelection: Set<String> {
        get { tray.ids(from: .screenshots) }
        set { stage(newValue, from: .screenshots, among: screenshots.findings) }
    }

    /// Chooses or clears a month's screenshots, leaving synced ones and data apps manage as they are.
    public func setScreenshotMonth(_ month: FindingGroup, selected: Bool) {
        screenshotsSelection = selected
            ? BulkSelection.adding(month.findings, where: { _ in true }, to: screenshotsSelection, keptCopies: keptCopyPaths)
            : BulkSelection.removing(month.findings, from: screenshotsSelection, keptCopies: keptCopyPaths)
    }

    /// Chooses every screenshot that isn't chosen and clears every one that is, except what can't
    /// be chosen in bulk, which keeps its state.
    public func invertScreenshotSelection() {
        screenshotsSelection = BulkSelection.inverting(screenshotsSelection, in: screenshots.findings, keptCopies: keptCopyPaths)
    }

    /// The Tray keeps what's still there and lets go of what isn't, and the Access Center learns
    /// whether macOS let Raker into the screenshot folder's area: only for the person's own home
    /// folder, which is the one it describes.
    private func screenshotsFound(_ report: ScreenshotFinder.Report, home: String) {
        restage(from: .screenshots, keepingOnly: report.findings)
        guard home == NSHomeDirectory() else { return }
        let folder = report.location.folder
        guard let area = ReadGate.filesAndFolders.first(where: { area in
            let path = Paths.join(home, area.homeRelativePaths[0])
            return folder == path || folder.hasPrefix(path + "/")
        }) else { return }
        learnAccess { $0[area] = report.folderRefused ? .denied : .granted }
    }

    /// The folders a search leaves alone because reading them would make macOS ask: Desktop,
    /// Documents and Downloads until macOS lets Raker in, unless Full Disk Access covers them,
    /// and other apps' group containers until it lets Raker read other apps' data. The folder
    /// `asking` is in is read anyway: the person asked for it.
    nonisolated static func readGate(home: String, asking folder: String, access: AccessMap) -> ReadGate {
        let fullDiskAccess = access.coverage(of: .fullDiskAccess) == .all
        var closed: [String] = []
        for area in ReadGate.filesAndFolders where !fullDiskAccess && access[area] != .granted {
            let path = Paths.join(home, area.homeRelativePaths[0])
            if folder == path || folder.hasPrefix(path + "/") { continue }
            closed.append(path)
        }
        if !fullDiskAccess, access[.otherAppsData] != .granted {
            closed.append(Paths.join(home, "Library/Group Containers"))
        }
        return ReadGate(closed: closed)
    }
}

/// Folders Raker doesn't read yet, because reading them would make macOS ask.
struct ReadGate: Sendable, Equatable {
    /// The Files & Folders areas: macOS asks the first time an app reads each.
    static let filesAndFolders: [ProtectedArea] = [.desktop, .documents, .downloads]

    let closed: [String]

    /// Whether `path` is outside every closed folder.
    func mayRead(_ path: String) -> Bool {
        !closed.contains { path == $0 || path.hasPrefix($0 + "/") }
    }
}

// MARK: - Explore's part in what happens across the app

extension AppModel {
    /// After a cleanup: Downloads, Large & Old, Screenshots and Duplicates stop listing what it
    /// removed. A screenshot staged from another list, such as Largest Items, leaves by its path.
    fileprivate func exploreCleaned(_ cleaned: CleanedItems) {
        downloadsFindings.removeAll { cleaned.ids.contains($0.id) }
        largeFindings.removeAll { cleaned.ids.contains($0.id) }
        screenshots.findings.removeAll { cleaned.ids.contains($0.id) || cleaned.paths.contains($0.path) }
        duplicateSets = duplicateSets.compactMap { set in
            let files = set.files.filter { !cleaned.paths.contains($0.path) }
            return files.count > 1 ? DuplicateSet(id: set.id, size: set.size, allocatedPerCopy: set.allocatedPerCopy, files: files) : nil
        }
    }

    /// The person's rules changed: their excluded and locked items leave Downloads and Large &
    /// Old. Excluded copies leave their sets; locked copies stay, as the copy that's kept, and
    /// the other copies staged from a set now name it as the copy that stays.
    fileprivate func exploreRulesChanged() {
        let policy = userRulePolicy
        downloadsFindings.removeAll { Self.isBlocked($0.path, by: policy) }
        largeFindings.removeAll { Self.isBlocked($0.path, by: policy) }
        screenshots.findings.removeAll { Self.isBlocked($0.path, by: policy) }
        duplicateSets = duplicateSets.compactMap { set in
            let files = set.files.filter { policy.evaluate($0.path) != .denied(.userExcluded) }
            return files.count > 1 ? DuplicateSet(id: set.id, size: set.size, allocatedPerCopy: set.allocatedPerCopy, files: files) : nil
        }
        stageDuplicates(duplicatesSelection)
    }

    /// A row of Downloads or Large & Old dropped on the Tray stages as checking it would, and an
    /// item of Largest Items or Space Lens as Add to Tray would, asking first for data an app
    /// manages. A synced item never does.
    fileprivate func exploreStageDropped(_ id: String) -> Bool {
        if id.hasPrefix("largest:") {
            return stageDroppedLocation(String(id.dropFirst("largest:".count)))
        }
        if let finding = downloadsFindings.first(where: { $0.id == id }), !finding.isSynced {
            downloadsSelection.insert(id)
            return true
        }
        if let finding = largeFindings.first(where: { $0.id == id }), !finding.isSynced {
            largeSelection.insert(id)
            return true
        }
        if let finding = screenshots.findings.first(where: { $0.id == id }), !finding.isSynced {
            screenshotsSelection.insert(id)
            return true
        }
        return false
    }

    /// Stages an item of the scan shown, dropped on the Tray from Space Lens or its list, after
    /// checking it again as staging from Largest Items does. Already in the Tray counts as taken.
    private func stageDroppedLocation(_ path: String) -> Bool {
        guard let tree = report?.tree, let index = tree.index(ofPath: path),
              let finding = makeExplorerFinding(tree: tree, index: index, explanation: explain(path))
                .map({ markingHeldAppData($0, at: index) }),
              canStageFromExplorer(finding)
        else { return false }
        if !tray.contains(finding.id) {
            stageAsking([TrayItem(finding: finding, source: .largest)])
        }
        return true
    }
}
