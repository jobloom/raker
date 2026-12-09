import AppKit
import DesignSystem
import FileSystemKit
import QuickLook
import RakerFoundation
import ScanEngine
import SpaceIndex
import SwiftUI
import UniformTypeIdentifiers
import VisualizationKit

/// One row of Largest Items.
struct LargestItemRow: Identifiable {
    let id: SizeTree.Index
    let name: String
    let path: String
    let isFolder: Bool
    let bytes: UInt64
    let fraction: Double
    let items: Int
    let modified: Date
    /// The app that manages it, such as the one whose library it is.
    let managedBy: String?
    /// What Finder calls it: "Disk Image", "Application", "Folder" and so on.
    let kind: String
    let lastOpened: Date?
    /// Where it was downloaded from, such as "docker.com".
    let source: String?
    /// The folder it's in, below the one shown, when the filters list items from deeper down.
    let location: String?

    /// Items never opened, or not known to have been, sort as the oldest.
    var lastOpenedOrder: Date { lastOpened ?? .distantPast }
    var sourceOrder: String { source ?? "" }
}

/// The size tree as a ranked, drillable list.
struct LargestItemsView: View {
    @Bindable var model: AppModel

    /// Reloads details when the rows change, in this scan or the next.
    private struct RowsKey: Hashable {
        let scan: Date?
        let rows: [SizeTree.Index]
    }

    var body: some View {
        Group {
            if let tree = model.report?.tree {
                content(tree: tree, folder: model.browsedIndex ?? tree.root)
            } else {
                FolderScanPrompt(section: .largest, detail: "Scan a folder to see what's taking up space, largest first.", model: model)
            }
        }
        .navigationTitle("Largest Items")
        .toolbar {
            ToolbarItem {
                Picker("View", selection: $model.largestMode) {
                    Label("List", systemImage: "list.bullet").tag(AppModel.LargestMode.list)
                    Label("Space Lens", systemImage: "circle.circle").tag(AppModel.LargestMode.lens)
                }
                .pickerStyle(.segmented)
                .help("Show the folder as a list or as Space Lens (⌘L)")
                .disabled(model.report == nil)
            }
            if model.largestMode == .lens {
                ToolbarItem {
                    Picker("Color", selection: $model.lensColoring) {
                        Text("By Folder").tag(AppModel.LensColoring.folder)
                        Text("By Age").tag(AppModel.LensColoring.age)
                    }
                    .help("Color segments by top-level folder, or by how long ago they changed")
                }
            }
        }
    }

    private func content(tree: SizeTree, folder: SizeTree.Index) -> some View {
        // Worked out once: a folder can hold many thousands of items.
        let listed = model.largestMode == .list ? model.largestRows : []
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Spacing.s) {
                breadcrumbs(tree: tree, folder: folder)
                if model.largestMode == .list {
                    filterBar(tree: tree, folder: folder, listed: listed.count)
                }
            }
            .padding(.horizontal, Spacing.l)
            .padding(.vertical, Spacing.m)
            .background(Palette.paper)
            Divider()
            switch model.largestMode {
            case .list:
                table(tree: tree, folder: folder, listed: listed)
            case .lens:
                lens(tree: tree, folder: folder)
            }
        }
    }

    private func table(tree: SizeTree, folder: SizeTree.Index, listed: [SizeTree.Index]) -> some View {
        let rows = makeRows(tree: tree, folder: folder, listed: listed)
        return Table(rows, selection: $model.largestSelection, sortOrder: $model.largestSortOrder) {
            TableColumn("Name", value: \.name) { row in
                HStack(spacing: Spacing.s) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: row.path))
                        .resizable()
                        .frame(width: 18, height: 18)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(row.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let location = row.location {
                            Text(location)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    if let app = row.managedBy {
                        Badge(text: "Managed by \(app)", tint: Palette.ochre)
                            .help("\(app) keeps its own record of this. Remove it inside \(app).")
                    }
                    if model.tray.contains("largest:\(row.path)") {
                        Image(systemName: "tray.full.fill")
                            .font(.caption)
                            .foregroundStyle(.tint)
                            .help("In the Tray")
                    }
                }
            }
            .width(min: 220, ideal: 360)
            TableColumn("Size", value: \.bytes) { row in
                HStack(spacing: Spacing.s) {
                    SizeBar(fraction: row.fraction, tint: row.isFolder ? Palette.documents : Palette.installers)
                        .frame(width: 70)
                    SizeText(row.bytes)
                        .frame(minWidth: 64, alignment: .trailing)
                }
            }
            .width(min: 150, ideal: 170)
            TableColumn("Kind", value: \.kind) { row in
                Text(row.kind)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(row.kind)
            }
            .width(min: 70, ideal: 110)
            TableColumn("Items", value: \.items) { row in
                Text(row.isFolder ? row.items.formatted() : "")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 80)
            TableColumn("Modified", value: \.modified) { row in
                Text(row.modified, format: .dateTime.year().month(.abbreviated).day())
                    .foregroundStyle(.secondary)
            }
            .width(min: 90, ideal: 110)
            TableColumn("Last Opened", value: \.lastOpenedOrder) { row in
                Text(row.lastOpened.map { $0.formatted(.relative(presentation: .named)) } ?? "")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .width(min: 80, ideal: 110)
            TableColumn("From", value: \.sourceOrder) { row in
                Text(row.source ?? "")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .width(min: 70, ideal: 120)
        }
        .task(id: RowsKey(scan: model.report?.finishedAt, rows: rows.map(\.id))) {
            await model.loadLargestDetails(for: rows.map(\.id))
        }
        .overlay {
            if rows.isEmpty {
                emptyState(tree: tree, folder: folder)
            }
        }
        .contextMenu(forSelectionType: SizeTree.Index.self) { indices in
            Button("Reveal in Finder") { reveal(indices, in: tree) }
            if indices.count == 1, let index = indices.first, let app = model.managingAppName(atPath: tree.path(of: index)),
               model.canOpenManagingApp(for: tree.path(of: index)) {
                Button("Reveal in \(app)") { model.openManagingApp(for: tree.path(of: index)) }
            }
            Button("Quick Look") { preview(indices.first, in: tree) }
            if model.largestFilter.isSearching, indices.count == 1, let index = indices.first,
               let parent = tree.parent(of: index) {
                Button("Show in Enclosing Folder") {
                    model.clearLargestFilters()
                    open(parent)
                    model.largestSelection = [index]
                }
            }
            Divider()
            let staged = !indices.isEmpty && indices.allSatisfy { model.tray.contains("largest:\(tree.path(of: $0))") }
            Button(staged ? "Take Out of the Tray" : "Add to Tray") { model.setStaged(indices, !staged) }
                .disabled(indices.isEmpty)
            Button("Never Suggest This") {
                for index in indices { model.addUserRule(.exclude, for: tree.path(of: index)) }
            }
        } primaryAction: { indices in
            guard let index = indices.first else { return }
            // A package is one item: it opens in Quick Look, unless its contents are asked for.
            if tree.kind(of: index) == .directory, !model.largestFilter.isOneItem(index, in: tree) {
                // A folder a search found opens as itself, not searched again.
                if model.largestFilter.isSearching { model.clearLargestFilters() }
                open(index)
            } else {
                preview(index, in: tree)
            }
        }
        .environment(\.defaultMinListRowHeight, 32)
        .reviewKeyboard(model)
    }

    /// Why the list is empty, and the way out.
    @ViewBuilder
    private func emptyState(tree: SizeTree, folder: SizeTree.Index) -> some View {
        if model.largestFilter.isSearching {
            if model.isFilteringLargest {
                ProgressView("Searching \(name(of: folder, in: tree))…")
                    .controlSize(.small)
            } else {
                ContentUnavailableView {
                    Label("No Matches", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    Text("Nothing in \(name(of: folder, in: tree)) matches. Try another name, kind, size or age, or a folder further up.")
                } actions: {
                    Button("Clear Filters") { model.clearLargestFilters() }
                    if model.largestHiddenItems != nil {
                        Button("Include Hidden Items") { model.largestFilter.showsHidden = true }
                    }
                }
            }
        } else if model.largestHiddenItems != nil {
            ContentUnavailableView {
                Label("Only Hidden Items", systemImage: "eye.slash")
            } description: {
                Text("Everything in \(name(of: folder, in: tree)) is hidden, such as folders whose names start with a dot.")
            } actions: {
                Button("Show Hidden Items") { model.largestFilter.showsHidden = true }
            }
        } else {
            ContentUnavailableView("Empty Folder", systemImage: "folder",
                                   description: Text("\(name(of: folder, in: tree)) holds nothing."))
        }
    }

    // MARK: Space Lens

    private func lens(tree: SizeTree, folder: SizeTree.Index) -> some View {
        let total = max(Double(tree.allocatedSize(of: folder)), 1)
        return VStack(spacing: Spacing.m) {
            SunburstView(
                segments: model.lensSegments,
                highlighted: model.lensHighlight,
                color: { color(for: $0, tree: tree) },
                label: { label(for: $0, tree: tree, total: total) },
                onHover: { model.lensHovered = $0 },
                onSelect: { select($0, tree: tree) }
            ) {
                lensCenter(tree: tree, folder: folder)
            }
            .padding(.horizontal, Spacing.xl)
            .padding(.top, Spacing.l)
            caption(tree: tree, total: total)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                // Room for two lines whatever is hovered, so the lens above keeps its size
                // under the pointer.
                .frame(height: 34)
                .padding(.horizontal, Spacing.m)
                .padding(.vertical, Spacing.s)
                .surfaceCard()
            if model.lensColoring == .age {
                ageLegend
            }
        }
        .padding(.bottom, Spacing.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func lensCenter(tree: SizeTree, folder: SizeTree.Index) -> some View {
        VStack(spacing: Spacing.xxs) {
            Text(name(of: folder, in: tree))
                .font(.headline)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            SizeText(tree.allocatedSize(of: folder))
                .font(.rakerMetric)
            if folder != tree.root {
                Label("Up", systemImage: "arrow.up.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Circle())
        .onTapGesture {
            if let parent = tree.parent(of: folder) { open(parent) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(folder == tree.root ? [] : .isButton)
        .accessibilityHint(folder == tree.root ? "" : "Goes up one folder")
    }

    /// What's under the pointer, or how to use the lens.
    @ViewBuilder
    private func caption(tree: SizeTree, total: Double) -> some View {
        switch model.lensHovered {
        case .item(let index):
            HStack(spacing: Spacing.s) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: tree.path(of: index)))
                    .resizable()
                    .frame(width: 20, height: 20)
                Text(tree.name(of: index))
                    .font(.headline)
                    .lineLimit(1)
                SizeText(tree.allocatedSize(of: index))
                    .foregroundStyle(.secondary)
                Text(percent(Double(tree.allocatedSize(of: index)), of: total))
                    .foregroundStyle(.secondary)
            }
        case .smaller(let parent):
            let shown = Set(model.lensSegments.compactMap { if case .item(let index) = $0.key { index } else { nil } })
            let hidden = tree.children(of: parent).filter { !shown.contains($0) }
            Text("\(hidden.count.formatted()) smaller items in \(name(of: parent, in: tree))")
                .foregroundStyle(.secondary)
        case nil:
            Text("Click a folder to zoom in, a file to inspect it, and the center to go back up.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func select(_ segment: SunburstSegment<SizeTree.Index>, tree: SizeTree) {
        guard case .item(let index) = segment.key else { return }
        if tree.kind(of: index) == .directory, !tree.children(of: index).isEmpty {
            open(index)
        } else {
            model.largestSelection = [index]
        }
    }

    private func color(for segment: SunburstSegment<SizeTree.Index>, tree: SizeTree) -> Color {
        guard case .item(let index) = segment.key else { return Color.secondary.opacity(0.3) }
        switch model.lensColoring {
        case .folder:
            let palette = [Palette.documents, Palette.media, Palette.installers, Palette.developer,
                           Palette.archives, Palette.apps, Palette.caches, Palette.other]
            let base = palette[((segment.branch % palette.count) + palette.count) % palette.count]
            return base.opacity(1 - Double(segment.depth - 1) * 0.15)
        case .age:
            return AgeBand(date: tree.modificationDate(of: index)).color
        }
    }

    private func label(for segment: SunburstSegment<SizeTree.Index>, tree: SizeTree, total: Double) -> String {
        switch segment.key {
        case .item(let index):
            "\(tree.name(of: index)), \(ByteCount(tree.allocatedSize(of: index)).formatted), \(percent(segment.value, of: total))"
        case .smaller(let parent):
            "Smaller items in \(name(of: parent, in: tree)), \(ByteCount(UInt64(segment.value)).formatted)"
        }
    }

    private func percent(_ value: Double, of total: Double) -> String {
        (value / total).formatted(.percent.precision(.fractionLength(0 ... 1)))
    }

    private var ageLegend: some View {
        HStack(spacing: Spacing.l) {
            ForEach(AgeBand.allCases, id: \.self) { band in
                HStack(spacing: Spacing.xs) {
                    Circle()
                        .fill(band.color)
                        .frame(width: 8, height: 8)
                    Text(band.title)
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func makeRows(tree: SizeTree, folder: SizeTree.Index, listed: [SizeTree.Index]) -> [LargestItemRow] {
        let total = max(tree.allocatedSize(of: folder), 1)
        let searching = model.largestFilter.isSearching
        let folderPath = tree.path(of: folder)
        let rows = listed.map { index in
            let bytes = tree.allocatedSize(of: index)
            let path = tree.path(of: index)
            let details = model.largestDetails[path]
            let parent = (path as NSString).deletingLastPathComponent
            return LargestItemRow(
                id: index,
                name: tree.name(of: index),
                path: path,
                isFolder: tree.kind(of: index) == .directory,
                bytes: bytes,
                fraction: Double(bytes) / Double(total),
                items: tree.descendantCount(of: index),
                modified: tree.modificationDate(of: index),
                managedBy: model.managingAppName(atPath: path),
                kind: ItemKindName.of(index, in: tree),
                lastOpened: details?.lastOpened,
                source: details?.source,
                location: searching && parent != folderPath ? "in " + String(parent.dropFirst(folderPath.count + 1)) : nil
            )
        }
        return rows.sorted(using: model.largestSortOrder)
    }

    // MARK: Filters

    /// Name, kind, size and age, and whether hidden items and package contents show. Any of the
    /// first four lists matches from every folder below this one.
    private func filterBar(tree: SizeTree, folder: SizeTree.Index, listed: Int) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.s) {
                nameField
                filterPickers
                viewOptions
                Spacer(minLength: Spacing.s)
                filterStatus(tree: tree, folder: folder, listed: listed)
            }
            VStack(alignment: .leading, spacing: Spacing.s) {
                HStack(spacing: Spacing.s) {
                    nameField
                    viewOptions
                }
                HStack(spacing: Spacing.s) {
                    filterPickers
                }
                filterStatus(tree: tree, folder: folder, listed: listed)
            }
        }
        .controlSize(.small)
    }

    private var nameField: some View {
        SearchField(prompt: "Filter by name", text: $model.largestFilter.name, controlSize: .small)
            .frame(minWidth: 140, idealWidth: 200, maxWidth: 240)
            .help("Items whose names contain this, in every folder below this one")
    }

    @ViewBuilder
    private var filterPickers: some View {
        Picker("Kind", selection: $model.largestFilter.kind) {
            Text("Any Kind").tag(StorageKind?.none)
            Divider()
            ForEach(StorageKind.allCases, id: \.self) { kind in
                Text(kind.title).tag(StorageKind?.some(kind))
            }
        }
        .labelsHidden()
        .fixedSize()
        .help("Only items of one kind, as the Overview counts them: an app or a package as one item")
        Picker("Size", selection: $model.largestFilter.minimumSize) {
            Text("Any Size").tag(UInt64(0))
            Text("10 MB or More").tag(UInt64(10_000_000))
            Text("100 MB or More").tag(UInt64(100_000_000))
            Text("1 GB or More").tag(UInt64(1_000_000_000))
            Text("10 GB or More").tag(UInt64(10_000_000_000))
        }
        .labelsHidden()
        .fixedSize()
        .help("Only items at least this big on disk")
        Picker("Age", selection: $model.largestFilter.notOpenedForDays) {
            Text("Opened Any Time").tag(Int?.none)
            Text("Not Opened for 3 Months").tag(Int?.some(90))
            Text("Not Opened for a Year").tag(Int?.some(365))
            Text("Not Opened for 2 Years").tag(Int?.some(730))
        }
        .labelsHidden()
        .fixedSize()
        .help("Only items not opened for a while; when macOS doesn't know, when they last changed")
    }

    private var viewOptions: some View {
        Menu {
            Toggle("Show Hidden Items", isOn: $model.largestFilter.showsHidden)
            Toggle("Show Package Contents", isOn: $model.largestFilter.showsPackageContents)
        } label: {
            Label("View Options", systemImage: "eye")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Hidden items, such as Library and folders starting with a dot, and what's inside apps, libraries and other packages, show only when you ask")
    }

    /// What the list shows: how many matches, or that it's only the largest items, and how
    /// much hidden items take that it leaves out.
    @ViewBuilder
    private func filterStatus(tree: SizeTree, folder: SizeTree.Index, listed: Int) -> some View {
        HStack(spacing: Spacing.s) {
            if model.largestFilter.isSearching {
                if model.isFilteringLargest {
                    ProgressView().controlSize(.mini)
                    Text("Searching…")
                } else {
                    let count = model.largestMatches?.count ?? 0
                    Text("\(count == AppModel.largestRowLimit ? "The largest \(count.formatted())" : count.formatted()) in \(name(of: folder, in: tree))")
                        .monospacedDigit()
                }
                Button("Clear") { model.clearLargestFilters() }
                    .help("Show everything in this folder again")
            } else {
                let all = tree.children(of: folder).count - (model.largestHiddenItems?.count ?? 0)
                if all > listed {
                    Text("The largest \(listed.formatted()) of \(all.formatted())")
                        .monospacedDigit()
                }
            }
            if let hidden = model.largestHiddenItems {
                Button {
                    model.largestFilter.showsHidden = true
                } label: {
                    Label("\(hidden.count.formatted()) hidden, \(ByteCount(hidden.bytes).formatted)", systemImage: "eye.slash")
                        .monospacedDigit()
                }
                .buttonStyle(.borderless)
                .help(model.largestFilter.isSearching
                    ? "Hidden items here aren't searched, such as Library and folders starting with a dot. Click to include them."
                    : "Hidden items here aren't listed, such as Library and folders starting with a dot. Click to show them.")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize()
    }

    private func breadcrumbs(tree: SizeTree, folder: SizeTree.Index) -> some View {
        var chain: [SizeTree.Index] = []
        var current: SizeTree.Index? = folder
        while let index = current {
            chain.insert(index, at: 0)
            current = tree.parent(of: index)
        }
        return HStack(spacing: Spacing.xs) {
            SymbolTile("folder", tint: Palette.lagoon, size: 28)
            ForEach(chain, id: \.self) { index in
                if index != tree.root {
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Button(name(of: index, in: tree)) {
                    open(index)
                }
                .buttonStyle(.plain)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(tree.path(of: index))
                .foregroundStyle(index == folder ? .primary : .secondary)
            }
            Spacer()
            SizeText(tree.allocatedSize(of: folder))
                .font(.headline.monospacedDigit())
                .fixedSize()
        }
        .font(.callout)
    }

    /// The scanned folder goes by its own name, not its full path.
    private func name(of index: SizeTree.Index, in tree: SizeTree) -> String {
        index == tree.root ? Paths.lastComponent(tree.rootPath) : tree.name(of: index)
    }

    private func open(_ index: SizeTree.Index) {
        model.largestSelection = []
        model.lensHovered = nil
        withAnimation(Motion.snappy) { model.browsedIndex = index }
    }

    private func preview(_ index: SizeTree.Index?, in tree: SizeTree) {
        guard let index else { return }
        model.previewURL = URL(fileURLWithPath: tree.path(of: index))
    }

    private func reveal(_ indices: Set<SizeTree.Index>, in tree: SizeTree) {
        let urls = indices.map { URL(fileURLWithPath: tree.path(of: $0)) }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }
}

/// How long ago something changed, in the Age lens's colors: recent data is warm, long
/// untouched data cool.
enum AgeBand: CaseIterable {
    case month
    case halfYear
    case year
    case threeYears
    case older

    init(date: Date, now: Date = .now) {
        let days = now.timeIntervalSince(date) / 86_400
        self = days < 31 ? .month : days < 183 ? .halfYear : days < 366 ? .year : days < 3 * 366 ? .threeYears : .older
    }

    var title: String {
        switch self {
        case .month: "This month"
        case .halfYear: "6 months"
        case .year: "A year"
        case .threeYears: "3 years"
        case .older: "Older"
        }
    }

    var color: Color {
        switch self {
        case .month: Palette.installers
        case .halfYear: Color(nsColor: .systemYellow)
        case .year: Palette.caches
        case .threeYears: Palette.documents
        case .older: Palette.apps
        }
    }
}

/// What Finder calls an item, such as "Disk Image", "Application" or "Folder". Asked once per
/// extension: Launch Services knows the names, in the Mac's language.
@MainActor
enum ItemKindName {
    private static var names: [String: String] = [:]

    static func of(_ index: SizeTree.Index, in tree: SizeTree) -> String {
        let name = tree.name(of: index)
        switch tree.kind(of: index) {
        case .file:
            return described(Paths.pathExtension(name), conformingTo: .data) ?? "File"
        case .directory:
            if Packages.isPackage(named: name) {
                return described(Paths.pathExtension(name), conformingTo: .package) ?? "Package"
            }
            return StorageKindClassifier.kind(ofFolderNamed: name) == .developer ? "Developer Folder" : "Folder"
        case .symlink:
            return "Alias"
        case .other:
            return "Other"
        }
    }

    private static func described(_ pathExtension: String, conformingTo type: UTType) -> String? {
        guard !pathExtension.isEmpty else { return nil }
        let key = type.identifier + "/" + pathExtension
        if let known = names[key] { return known.isEmpty ? nil : known }
        let found = UTType(filenameExtension: pathExtension, conformingTo: type)?.localizedDescription ?? ""
        names[key] = found
        return found.isEmpty ? nil : found
    }
}
