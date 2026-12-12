import AppKit
import DesignSystem
import FileSystemKit
import RakerFoundation
import RakerModel
import ScanEngine
import SpaceIndex
import SwiftUI
import UniformTypeIdentifiers
import VisualizationKit

/// The live disk ring for the current scope, with what's inside it.
struct OverviewView: View {
    @Bindable var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.xl) {
                header
                VStack(alignment: .leading, spacing: Spacing.l) {
                    HStack {
                        Label("Folder breakdown", systemImage: "chart.pie")
                            .font(.title3.weight(.semibold))
                        Spacer()
                        scanButton
                    }
                    Divider()
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: Spacing.xxl) {
                            dial
                            legend.frame(minWidth: 220, maxWidth: .infinity, alignment: .leading)
                        }
                        VStack(spacing: Spacing.l) {
                            dial
                            legend
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .padding(Spacing.xl)
                .surfaceCard(cornerRadius: Radius.panel)
                cards
            }
            .padding(Spacing.xl)
            .frame(maxWidth: 1080)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Overview")
        .toolbar {
            ToolbarItem(placement: .principal) {
                scopePicker
            }
        }
        .fileImporter(isPresented: $model.isChoosingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result {
                model.scope = .folder(url)
                model.startScan()
            }
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Label(model.volumeName, systemImage: "internaldrive.fill")
                .font(.headline)
                .foregroundStyle(Palette.lichen)
            if let volume = model.volume {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                    SizeText(volume.availableIncludingPurgeable)
                        .font(.rakerHero)
                    Text("available").font(.title3)
                }
                .foregroundStyle(.white)
                VStack(alignment: .leading, spacing: Spacing.s) {
                    let used = volume.total - min(volume.total, volume.availableIncludingPurgeable)
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.20))
                            Capsule().fill(Palette.lichen)
                                .frame(width: proxy.size.width * (volume.total > 0 ? Double(used) / Double(volume.total) : 0))
                        }
                    }
                    .frame(maxWidth: 300)
                    .frame(height: 5)
                    .accessibilityHidden(true)
                    Text("\(ByteCount(used).formatted) used of \(ByteCount(volume.total).formatted)")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.83))
                    if let change = model.freeSpaceChange {
                        freeSpaceChange(change)
                    }
                }
            } else {
                Text("Volume capacity unavailable")
                    .font(.title2)
                    .foregroundStyle(.white)
            }
        }
        .padding(Spacing.xl)
        .frame(maxWidth: .infinity, minHeight: 162, alignment: .leading)
        .background {
            ZStack {
                Palette.forest
                Terrain(ink: Palette.lichen, center: UnitPoint(x: 0.86, y: 0.38))
                    .mask(LinearGradient(stops: [.init(color: .clear, location: 0.32),
                                                 .init(color: .black, location: 0.74)],
                                         startPoint: .leading, endPoint: .trailing))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Radius.panel))
    }

    /// How free space changed since the previous scan of this disk: what a cleanup won back, or
    /// what grew since.
    private func freeSpaceChange(_ change: (bytes: Int64, since: Date)) -> some View {
        let date = Calendar.current.isDateInToday(change.since)
            ? change.since.formatted(date: .omitted, time: .shortened)
            : change.since.formatted(.dateTime.month(.abbreviated).day())
        let amount = ByteCount(change.bytes.magnitude).formatted
        let unchanged = change.bytes.magnitude < 10_000_000
        let text = unchanged ? "About as much free as at the previous scan, \(date)"
            : change.bytes > 0 ? "\(amount) more free than at the previous scan, \(date)"
            : "\(amount) less free than at the previous scan, \(date)"
        return Label(text, systemImage: unchanged ? "equal" : change.bytes > 0 ? "arrow.up.right" : "arrow.down.right")
            .font(.callout.monospacedDigit())
            .foregroundStyle(.white.opacity(0.83))
            .help("Free space now, compared with the end of the previous scan of this disk")
    }

    private var scanButton: some View {
        Button {
            withAnimation(Motion.snappy) { model.toggleScan() }
        } label: {
            Label(model.isScanning ? "Stop" : "Scan \(model.scope.title)",
                  systemImage: model.isScanning ? "stop.fill" : "viewfinder")
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .prominentActionStyle()
        .controlSize(.large)
        .keyboardShortcut("r", modifiers: .command)
    }

    private var dial: some View {
        ring
            .padding(10)
            .background {
                Circle().strokeBorder(Palette.rule, style: StrokeStyle(lineWidth: 3, dash: [1, 7]))
                    .accessibilityHidden(true)
            }
            .frame(width: 218, height: 218)
    }

    private var scopePicker: some View {
        Menu {
            Button("Downloads") { choose(.downloads) }
            Button("Home Folder") { choose(.home) }
            if model.startupDisk != nil {
                Button {
                    choose(.startupDisk)
                } label: {
                    Label(ScanScopeChoice.startupDisk.title, systemImage: "internaldrive")
                }
                .help("Every folder on the disk once, with macOS and the disk's other volumes as one item each")
            }
            Divider()
            Button("Choose Folder…") { model.isChoosingFolder = true }
        } label: {
            Label(model.scope.title, systemImage: model.scope == .startupDisk ? "internaldrive" : "folder")
        }
        .help("Choose what to scan")
    }

    private func choose(_ scope: ScanScopeChoice) {
        model.scope = scope
        model.startScan()
    }

    // MARK: Ring

    @ViewBuilder
    private var ring: some View {
        switch model.phase {
        case .scanning:
            if liveSegments.isEmpty {
                ScanningRingView { scanningCenter }
            } else {
                // Segments fill in as folders are read.
                DiskRingView(segments: liveSegments) { scanningCenter }
            }
        case .finished:
            DiskRingView(segments: segments, highlighted: model.ringHovered,
                         onHover: { id in
                             model.isPointerOnRing = id != nil
                             model.ringHovered = id
                         },
                         onSelect: { open($0) }) {
                VStack(spacing: Spacing.xxs) {
                    SizeText(model.report.map { $0.tree.allocatedSize(of: $0.tree.root) } ?? 0)
                        .font(.system(size: 31, weight: .semibold, design: .rounded))
                        // The ring's hole is 146 points across; a total such as 123.45 GB
                        // would reach the arcs at full size.
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .frame(maxWidth: 136)
                    Text("in \(model.scope.title)")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 130)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        case .idle, .failed:
            DiskRingView(segments: []) {
                VStack(spacing: Spacing.s) {
                    Image(systemName: "sparkle.magnifyingglass")
                        .font(.system(size: 34, weight: .light))
                        .foregroundStyle(.tint)
                    Text("Ready to scan")
                        .font(.headline)
                }
            }
        }
    }

    private var scanningCenter: some View {
        VStack(spacing: Spacing.xs) {
            SizeText(model.progress?.counters.allocatedBytes ?? 0)
                .font(.rakerMetric)
            Text("\((model.progress?.counters.items ?? 0).formatted()) items")
                .monospacedDigit()
                .contentTransition(.numericText())
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .animation(Motion.snappy, value: model.progress)
    }

    private var sortedKinds: [(kind: StorageKind, bytes: UInt64)] {
        model.breakdown
            .filter { $0.value > 0 }
            .map { (kind: $0.key, bytes: $0.value) }
            .sorted { $0.bytes > $1.bytes }
    }

    /// Locations the last scan couldn't read.
    private var unreadable: [SkippedLocation] { model.report?.skipped ?? [] }

    /// The kinds, largest first, then a hatched sliver for what couldn't be read: its size is
    /// unknown, so it only shows that something is missing.
    private var segments: [RingSegment] {
        var segments = sortedKinds.map {
            RingSegment(id: $0.kind.rawValue, value: Double($0.bytes), color: $0.kind.color,
                        label: "\($0.kind.title), \(ByteCount($0.bytes).formatted). Shows them in Largest Items.")
        }
        if !unreadable.isEmpty {
            segments.append(RingSegment(id: AppModel.unreadableSegment, value: 1, color: Palette.expert,
                                        label: "\(unreadableTitle), size unknown", isHatched: true))
        }
        return segments
    }

    private var unreadableTitle: String {
        unreadable.count == 1 ? "1 location Raker couldn't read" : "\(unreadable.count.formatted()) locations Raker couldn't read"
    }

    /// While scanning: what's been read so far, in a fixed order so each kind grows in place.
    /// Scanning a folder again fills toward its last total, the rest of the ring left empty.
    private var liveSegments: [RingSegment] {
        let read = model.progress?.kindBytes ?? [:]
        var segments = StorageKind.allCases.compactMap { kind -> RingSegment? in
            guard let bytes = read[kind], bytes > 0 else { return nil }
            return RingSegment(id: kind.rawValue, value: Double(bytes), color: kind.color,
                               label: "\(kind.title), \(ByteCount(bytes).formatted) so far")
        }
        let total = read.values.reduce(0, &+)
        if !segments.isEmpty, let expected = model.expectedScanTotal, expected > total {
            segments.append(RingSegment(id: "pending", value: Double(expected - total), color: .clear,
                                        label: "Not read yet"))
        }
        return segments
    }

    /// A kind opens in Largest Items; what couldn't be read opens the list of those locations.
    private func open(_ segment: String) {
        if segment == AppModel.unreadableSegment {
            model.ringHovered = nil
            model.isShowingSkipped = true
        } else if let kind = StorageKind(rawValue: segment) {
            model.showLargest(of: kind)
        }
    }

    // MARK: Legend

    @ViewBuilder
    private var legend: some View {
        switch model.phase {
        case .finished:
            VStack(alignment: .leading, spacing: Spacing.xs) {
                if sortedKinds.isEmpty {
                    explainer(title: "No measurable files", text: "This folder has no file sizes to chart.")
                }
                ForEach(sortedKinds, id: \.kind) { entry in
                    legendRow(id: entry.kind.rawValue, help: "Show them in Largest Items") {
                        model.showLargest(of: entry.kind)
                    } label: {
                        Image(systemName: entry.kind.symbol)
                            .foregroundStyle(entry.kind.color)
                            .frame(width: 22)
                        Text(entry.kind.title)
                        Spacer(minLength: Spacing.l)
                        SizeText(entry.bytes)
                            .foregroundStyle(.secondary)
                    }
                }
                if !unreadable.isEmpty {
                    legendRow(id: AppModel.unreadableSegment, help: "See which locations, and how to allow them") {
                        open(AppModel.unreadableSegment)
                    } label: {
                        Hatching()
                            .stroke(Palette.expert, lineWidth: 1.5)
                            .background(Palette.expert.opacity(0.22))
                            .clipShape(RoundedRectangle(cornerRadius: 3))
                            .frame(width: 14, height: 14)
                            .frame(width: 22)
                        Text("Couldn't read")
                        Spacer(minLength: Spacing.l)
                        Text("\(unreadable.count.formatted()) location\(unreadable.count == 1 ? "" : "s")")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: 360)
            .overlay(alignment: .topLeading) {
                if model.isPointerOnRing, let hovered = model.ringHovered {
                    hoverCard(hovered)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(Motion.snappy, value: model.ringHovered)
            .transition(.opacity.combined(with: .move(edge: .trailing)))
        case .scanning:
            VStack(alignment: .leading, spacing: Spacing.m) {
                explainer(title: "Scanning \(model.scope.title)",
                          text: "Sizes appear as Raker reads each folder. Nothing is changed or removed.")
                ForEach(StorageKind.allCases.filter { (model.progress?.kindBytes[$0] ?? 0) > 0 }, id: \.self) { kind in
                    HStack(spacing: Spacing.m) {
                        Image(systemName: kind.symbol)
                            .foregroundStyle(kind.color)
                            .frame(width: 22)
                        Text(kind.title)
                        Spacer(minLength: Spacing.l)
                        SizeText(model.progress?.kindBytes[kind] ?? 0)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: 360, alignment: .leading)
        case .idle:
            explainer(title: "See what's taking up space",
                      text: "Raker reads file sizes only, on this Mac. Start with Downloads, or choose any folder from the toolbar.")
        case .failed(let message):
            if model.scope == .downloads, model.access[.downloads] == .denied {
                VStack(alignment: .leading, spacing: Spacing.l) {
                    explainer(title: "Raker can't open Downloads",
                              text: "macOS asked whether Raker may open Downloads, and the answer was no. You can change it in System Settings › Privacy & Security › Files & Folders.")
                    Button("Open Privacy Settings") { PrivacySettings.open(.filesAndFolders) }
                }
            } else {
                explainer(title: "Couldn't scan \(model.scope.title)", text: message)
            }
        }
    }

    /// A legend row: it opens what it stands for, and hovering it brings its segment forward.
    private func legendRow(id: String, help: String, action: @escaping () -> Void,
                           @ViewBuilder label: () -> some View) -> some View {
        Button(action: action) {
            HStack(spacing: Spacing.m) { label() }
                .font(.body)
                .padding(.horizontal, Spacing.s)
                .padding(.vertical, Spacing.xs)
                .background(RoundedRectangle(cornerRadius: Radius.control)
                    .fill(model.ringHovered == id ? Color.primary.opacity(0.07) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { inside in
            if inside {
                model.isPointerOnRing = false
                model.ringHovered = id
            } else if model.ringHovered == id {
                model.ringHovered = nil
            }
        }
    }

    /// The hovered segment's card: the kind's size and share, and its three largest items, or
    /// what couldn't be read.
    @ViewBuilder
    private func hoverCard(_ segment: String) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            if segment == AppModel.unreadableSegment {
                Label(unreadableTitle, systemImage: "lock")
                    .font(.headline)
                Text("Their size is unknown, so the ring can't show it. Click to see which, and how to allow them.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let kind = StorageKind(rawValue: segment), let tree = model.report?.tree {
                let bytes = model.breakdown[kind] ?? 0
                let total = max(model.breakdown.values.reduce(0, &+), 1)
                Label(kind.title, systemImage: kind.symbol)
                    .font(.headline)
                    .foregroundStyle(kind.color)
                Text("\(ByteCount(bytes).formatted) · \((Double(bytes) / Double(total)).formatted(.percent.precision(.fractionLength(0 ... 1)))) of \(model.scope.title)")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                ForEach(model.kindLeaders[kind] ?? [], id: \.self) { index in
                    HStack(spacing: Spacing.s) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: tree.path(of: index)))
                            .resizable()
                            .frame(width: 18, height: 18)
                        Text(tree.name(of: index))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: Spacing.m)
                        SizeText(tree.allocatedSize(of: index))
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout)
                }
                Text("Click to list them all in Largest Items.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(Spacing.m)
        .frame(width: 320, alignment: .leading)
        .glassPanel(cornerRadius: Radius.control)
    }

    private func explainer(title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text(title).font(.title3.weight(.semibold))
            Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 360, alignment: .leading)
    }

    // MARK: Cards

    @ViewBuilder
    private var cards: some View {
        if model.phase == .finished, let report = model.report {
            let tree = report.tree
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 176), spacing: Spacing.m, alignment: .top)], spacing: Spacing.m) {
                if let folder = tree.largestChildren(of: tree.root, limit: 1).first {
                    InsightCard(title: "Largest item", symbol: "arrow.up.right.circle", tint: Palette.installers,
                                value: ByteCount(tree.allocatedSize(of: folder)).formatted,
                                detail: tree.name(of: folder))
                }
                if let file = tree.largestFiles(limit: 1).first {
                    InsightCard(title: "Largest file", symbol: "doc.circle", tint: Palette.documents,
                                value: ByteCount(tree.allocatedSize(of: file)).formatted,
                                detail: tree.name(of: file))
                }
                InsightCard(title: "Items scanned", symbol: "checklist", tint: Palette.rebuildsAutomatically,
                            value: tree.descendantCount(of: tree.root).formatted(),
                            detail: "in \(report.duration.formatted(.units(allowed: [.seconds, .milliseconds], width: .abbreviated)))")
                if report.skipped.isEmpty {
                    InsightCard(title: "Skipped locations", symbol: "lock.open", tint: Palette.rebuildsAutomatically,
                                value: "0", detail: "All locations were readable")
                } else {
                    Button {
                        model.isShowingSkipped = true
                    } label: {
                        InsightCard(title: "Skipped", symbol: "lock", tint: Palette.expert,
                                    value: report.skipped.count.formatted(), detail: "locations Raker couldn't read · Details")
                    }
                    .buttonStyle(.plain)
                    .help("See what Raker couldn't read, and how to allow it")
                    .popover(isPresented: $model.isShowingSkipped, arrowEdge: .bottom) {
                        SkippedLocationsView(model: model, locations: report.skipped) { model.isShowingSkipped = false }
                    }
                }
                if let disk = model.diskAccounting {
                    diskCards(disk)
                }
            }
            .transition(.opacity.combined(with: .offset(y: 8)))
        }
    }

    /// For the whole startup disk: macOS, as one item, and how much of what macOS reports as used
    /// the scan accounts for.
    @ViewBuilder
    private func diskCards(_ disk: AppModel.DiskAccounting) -> some View {
        let volumes = disk.volumes.map { Paths.lastComponent($0.mountPath) }.formatted(.list(type: .and))
        let volumeBytes = disk.volumes.reduce(UInt64(0)) { $0 &+ $1.usedBytes }
        InsightCard(title: "macOS", symbol: "apple.logo", tint: Palette.system,
                    value: disk.system.map { ByteCount($0).formatted } ?? "Unknown",
                    detail: disk.volumes.isEmpty ? "The sealed system volume, as one item"
                        : "Sealed system volume; \(disk.volumes.count.formatted()) more volumes hold \(ByteCount(volumeBytes).formatted)")
            .help(disk.volumes.isEmpty
                ? "macOS itself, on a sealed volume only a macOS update changes. Raker counts it as one item, from what the volume reports."
                : "macOS itself, on a sealed volume only a macOS update changes, counted as one item. The disk's \(volumes) volumes hold what macOS needs to start up and recover, and memory it moved to disk; each is one item too.")
        InsightCard(title: "Accounted for", symbol: "checkmark.seal", tint: Palette.lagoon,
                    value: disk.share.formatted(.percent.precision(.fractionLength(1))),
                    detail: "\(ByteCount(disk.counted).formatted) of the \(ByteCount(disk.used).formatted) in use")
            .help(disk.counted > disk.used
                ? "The scan counts more than macOS reports as used: space macOS can free on its own, such as purgeable files, counts as available."
                : "What the scan counted, next to what macOS reports as used. The rest is in locations Raker couldn't read, local snapshots and the file system's own records.")
    }
}

struct InsightCard: View {
    let title: String
    let symbol: String
    let tint: Color
    let value: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(spacing: Spacing.s) {
                SymbolTile(symbol, tint: tint, size: 26)
                Text(title).font(.subheadline.weight(.semibold))
            }
            Text(value)
                .font(.rakerMetric)
                .monospacedDigit()
                .contentTransition(.numericText())
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                // Two lines even for a short detail, so cards in a row match in height.
                .lineLimit(2, reservesSpace: true)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(Spacing.l)
        .surfaceCard()
    }
}
