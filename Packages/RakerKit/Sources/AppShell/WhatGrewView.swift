import Accessibility
import Charts
import DesignSystem
import Persistence
import RakerFoundation
import RakerModel
import ScanEngine
import SpaceIndex
import SwiftUI

/// Saving the last scan, and comparing two saved scans of a folder to see what grew. Nothing
/// on this screen can be staged or removed; it only offers to scan a folder again.
struct WhatGrewView: View {
    @Bindable var app: AppModel
    @Bindable var model: SavedScansModel

    /// The most items each list shows; the rest are counted.
    private static let shownItems = SavedScansModel.listedItems
    /// The most marks listed under the timeline, the newest.
    private static let shownMarks = 6
    private static let thresholds: [UInt64] = [1_000_000, 10_000_000, 100_000_000]

    var body: some View {
        Group {
            if model.isAvailable {
                list
            } else {
                WorkspaceState(
                    title: "Saved scans aren't available", symbol: "chart.line.uptrend.xyaxis",
                    detail: "Raker couldn't open its database, so it can't save or compare scans.",
                    tint: Palette.lagoon)
            }
        }
        .navigationTitle("What Grew")
        .toolbar {
            ToolbarItem {
                Button {
                    Task { await model.refresh() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("List the saved scans again")
                .disabled(!model.isAvailable || model.isWorking)
            }
        }
        .task { await model.refresh() }
        .confirmationDialog(
            removalTitle, isPresented: isConfirmingRemoval, titleVisibility: .visible,
            presenting: model.pendingRemoval
        ) { removal in
            Button(Self.isAll(removal) ? "Remove All" : "Remove", role: .destructive) {
                Task { await model.remove(removal) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { removal in
            Text(Self.removalMessage(removal))
        }
    }

    private var list: some View {
        List {
            Section {
                PanelHeading(
                    title: "What Grew", symbol: "chart.line.uptrend.xyaxis",
                    detail: "Save a scan of a folder now and then, and compare two of them to see what grew or shrank "
                        + "in between. A saved scan is only a record of sizes: nothing here removes files.",
                    tint: Palette.lagoon)
                    .padding(.vertical, Spacing.s)
            }
            saveSection
            if model.hasLoaded, model.scans.isEmpty, model.unreadable.isEmpty {
                Section {
                    Text("No saved scans yet. Save one now and another later, such as next week, to see what grew.")
                        .foregroundStyle(.secondary)
                }
            }
            if !model.scans.isEmpty {
                compareSection
            }
            if let comparison = model.comparison {
                resultSections(comparison)
            }
            GrowthAlertsSection(scheduler: app.scheduler)
            if model.hasLoaded {
                ScheduleSection(app: app, scheduler: app.scheduler, folders: model.folders)
            }
            if !model.folderScans.isEmpty {
                savedScansSection
            }
            if !model.unreadable.isEmpty {
                unreadableSection
            }
            if model.hasLoaded {
                retentionSection
            }
            if !model.scans.isEmpty || !model.unreadable.isEmpty {
                Section {
                    Button("Remove All Saved Scans…", role: .destructive) {
                        model.pendingRemoval = .all(count: model.scans.count + model.unreadable.count)
                    }
                    .disabled(model.isWorking)
                }
            }
        }
    }

    // MARK: Saving

    private var saveSection: some View {
        Section("Save the last scan") {
            if let report = app.report {
                HStack(alignment: .center, spacing: Spacing.m) {
                    VStack(alignment: .leading, spacing: Spacing.xxs) {
                        Text(Paths.lastComponent(report.tree.rootPath)).font(.body.weight(.medium))
                        Text("\(Self.abbreviated(report.tree.rootPath)), finished \(Self.date(report.finishedAt))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Picker("Keep items of at least", selection: $model.minimumBytes) {
                        ForEach(Self.thresholds, id: \.self) { bytes in
                            Text(ByteCount(bytes).formatted).tag(bytes)
                        }
                    }
                    .pickerStyle(.menu)
                    .fixedSize()
                    .disabled(model.isSaved(report))
                    if model.isWorking { ProgressView().controlSize(.small) }
                    if model.isSaved(report) {
                        Label("Saved", systemImage: "checkmark.circle")
                            .foregroundStyle(.secondary)
                    } else {
                        Button("Save Scan") { Task { await model.save(report) } }
                            .prominentActionStyle()
                            .disabled(!model.hasLoaded || model.isWorking)
                    }
                }
            } else {
                HStack {
                    Text("Scan a folder in Overview, then save the scan here.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Go to Overview") { app.selection = .overview }
                }
            }
            if let notice = model.notice {
                Label(notice, systemImage: "info.circle").foregroundStyle(.secondary)
            }
            if let problem = model.problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(Palette.ochre)
            }
            Text(
                "A saved scan keeps the names and sizes of the files and folders of at least the size you choose, "
                    + "on this Mac only. How long saved scans stay is set under Keep Saved Scans."
                    + (app.savesScansAutomatically
                        ? " Each full scan is saved here as it finishes; Settings › Saved Scans turns that off." : "")
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    // MARK: Comparing

    private var compareSection: some View {
        Section("Compare") {
            if model.folders.count > 1 {
                Picker("Folder", selection: folderSelection) {
                    ForEach(model.folders, id: \.self) { path in
                        Text(Self.abbreviated(path)).tag(Optional(path))
                    }
                }
            } else if let folder = model.folder {
                LabeledContent("Folder", value: Self.abbreviated(folder))
            }
            if model.laterChoices.isEmpty {
                Text("Raker couldn't tell which disk these scans were on, so it can't compare them.")
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: Spacing.l) {
                    Picker("Earlier scan", selection: earlierSelection) {
                        if model.earlierChoices.isEmpty { Text("None").tag(UUID?.none) }
                        ForEach(model.earlierChoices) { scan in
                            Text(Self.date(scan.capturedAt)).tag(Optional(scan.id))
                        }
                    }
                    Picker("Later scan", selection: laterSelection) {
                        ForEach(model.laterChoices) { scan in
                            Text(Self.date(scan.capturedAt)).tag(Optional(scan.id))
                        }
                    }
                }
                if model.earlierChoices.isEmpty {
                    Text("Save another scan of this folder later to see what changed.")
                        .foregroundStyle(.secondary)
                }
            }
            if model.timeline.count >= 2 {
                timeline
            }
            if model.isComparing {
                HStack(spacing: Spacing.s) {
                    ProgressView().controlSize(.small)
                    Text("Comparing…").foregroundStyle(.secondary)
                }
            }
            if let problem = model.comparisonProblem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(Palette.ochre)
            }
        }
    }

    // Binding's setter is an @isolated(any) closure. Swift 6.2 crashes converting a method
    // reference such as model.selectFolder to one, so each setter is a closure.
    private var folderSelection: Binding<String?> {
        Binding(get: { model.folder }, set: { model.selectFolder($0) })
    }

    private var earlierSelection: Binding<UUID?> {
        Binding(get: { model.earlierID }, set: { model.selectEarlier($0) })
    }

    private var laterSelection: Binding<UUID?> {
        Binding(get: { model.laterID }, set: { model.selectLater($0) })
    }

    private var timeline: some View {
        let scans = model.timeline
        let marks = model.marks
        let incomplete = scans.contains { $0.gapCount + $0.unmeasuredCount > 0 }
        return VStack(alignment: .leading, spacing: Spacing.xs) {
            Chart {
                ForEach(scans) { scan in
                    let complete = scan.gapCount + scan.unmeasuredCount == 0
                    let x = PlottableValue.value("Finished", scan.capturedAt)
                    let y = PlottableValue.value("Space used", Double(scan.rootSize.allocated))
                    LineMark(x: x, y: y)
                        .foregroundStyle(Palette.lagoon)
                    PointMark(x: x, y: y)
                        .foregroundStyle(Palette.lagoon)
                        .symbol(complete ? .circle : .cross)
                        .accessibilityLabel(Self.date(scan.capturedAt))
                        .accessibilityValue(
                            ByteCount(scan.rootSize.allocated).formatted
                                + (complete ? "" : ", some locations couldn't be read"))
                }
                ForEach(marks) { mark in
                    if case .suddenGrowth(_, let size, _, _) = mark.kind {
                        PointMark(x: .value("Finished", mark.date), y: .value("Space used", Double(size)))
                            .foregroundStyle(Palette.ochre)
                            .symbol(.triangle)
                            .symbolSize(90)
                            .accessibilityLabel(Self.markText(mark))
                    } else {
                        RuleMark(x: .value("Cleanup", mark.date))
                            .foregroundStyle(Palette.moss)
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                            .accessibilityLabel(Self.markText(mark))
                    }
                }
            }
            .chartYScale(domain: Self.sizeDomain(scans.map(\.rootSize.allocated)))
            .chartYAxis {
                AxisMarks { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let bytes = value.as(Double.self) { Text(ByteCount(Self.bytes(bytes)).formatted) }
                    }
                }
            }
            .frame(height: 160)
            .accessibilityLabel("Space used by \(Paths.lastComponent(model.folder ?? "")) at each saved scan")
            .accessibilityChartDescriptor(TimelineDescriptor(scans: scans, folder: model.folder ?? ""))
            HStack(spacing: Spacing.xs) {
                Text("Space the folder used at each saved scan.")
                if incomplete {
                    Image(systemName: "plus")
                        .rotationEffect(.degrees(45))
                        .foregroundStyle(Palette.lagoon)
                        .accessibilityHidden(true)
                    Text("marks a scan that couldn't read some locations.")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if !marks.isEmpty {
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    ForEach(marks.suffix(Self.shownMarks).reversed()) { mark in
                        if case .suddenGrowth = mark.kind {
                            Label(Self.markText(mark), systemImage: "arrowtriangle.up.fill")
                                .foregroundStyle(Palette.ochre)
                        } else {
                            Label(Self.markText(mark), systemImage: "trash")
                                .foregroundStyle(Palette.moss)
                        }
                    }
                    if marks.count > Self.shownMarks {
                        Text("And \(Self.count(marks.count - Self.shownMarks, "earlier mark", "earlier marks")).")
                            .foregroundStyle(.secondary)
                    }
                    Text(
                        "A dashed line marks a cleanup that removed items from this folder, a triangle growth of "
                            + "\(ByteCount(SavedScansModel.suddenGrowthPerDay).formatted) or more a day."
                    )
                    .foregroundStyle(.secondary)
                }
                .font(.caption)
            }
        }
        .padding(.vertical, Spacing.xs)
    }

    /// One mark in words, for the list under the timeline and for VoiceOver.
    static func markText(_ mark: SavedScansModel.TimelineMark) -> String {
        switch mark.kind {
        case .cleanup(let bytes, let items):
            "Cleanup on \(date(mark.date)): removed \(ByteCount(bytes).formatted) from this folder, "
                + count(items, "item", "items")
        case .suddenGrowth(let bytes, _, let since, let isExact):
            "Grew by \(ByteCount(bytes).formatted) between \(date(since)) and \(date(mark.date))"
                + (isExact ? "" : ", as measured: one of these scans couldn't read some locations")
        }
    }

    // MARK: Results

    @ViewBuilder
    private func resultSections(_ comparison: SnapshotComparison) -> some View {
        let earlier = Self.date(comparison.earlier.capturedAt)
        Section("Between \(earlier) and \(Self.date(comparison.later.capturedAt))") {
            total(comparison)
            if comparison.grew.isEmpty, comparison.shrank.isEmpty, comparison.uncertain.isEmpty {
                Text("Nothing of at least \(ByteCount(comparison.threshold).formatted) changed size.")
                    .foregroundStyle(.secondary)
            }
        }
        let kinds = model.kindChanges.filter { !$0.isUnchanged }
        if !kinds.isEmpty {
            Section("By kind") {
                ForEach(kinds) { change in
                    KindChangeRow(change: change)
                }
                Text(
                    "The change on the right is exact: it counts only items both scans recorded, with nothing "
                        + "unreadable in them. Items only one scan recorded, such as new files, are counted apart, "
                        + "with the least they changed. Apps and developer folders such as node_modules count as one "
                        + "item each, other folders through the items saved inside them, so the kinds don't add up to "
                        + "the folder's change."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        if !comparison.grew.isEmpty {
            Section("Grew") {
                changes(comparison.grew, sign: "+", in: comparison)
            }
        }
        if !comparison.shrank.isEmpty {
            Section("Shrank") {
                changes(comparison.shrank, sign: "−", in: comparison)
            }
        }
        if !comparison.uncertain.isEmpty {
            Section {
                DisclosureGroup {
                    changes(comparison.uncertain, sign: nil, in: comparison)
                } label: {
                    let count = comparison.uncertain.count
                    Text(
                        "\(Self.count(count, "item", "items")) couldn't be compared, because part of "
                            + "\(count == 1 ? "it" : "each") couldn't be read in one of the scans")
                }
            }
        }
        Section {
            Text(footnote(comparison))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func total(_ comparison: SnapshotComparison) -> some View {
        let total = comparison.total
        let sizes = "\(ByteCount(total.before).formatted) → \(ByteCount(total.after).formatted)"
        let headline: String
        let detail: String
        if !total.isExact {
            headline = sizes
            detail =
                "\(Self.count(comparison.unreadableCount, "location or item", "locations or items")) couldn't be "
                + "read in one or both scans, so the folder's exact change isn't known."
        } else if total.after > total.before {
            headline = "Grew by \(ByteCount(total.after - total.before).formatted)"
            detail = sizes
        } else if total.before > total.after {
            headline = "Shrank by \(ByteCount(total.before - total.after).formatted)"
            detail = sizes
        } else {
            headline = "No change in size"
            detail = ByteCount(total.after).formatted
        }
        return VStack(alignment: .leading, spacing: Spacing.xxs) {
            Text(headline)
                .font(.title2.weight(.semibold))
                .monospacedDigit()
            Text(detail).foregroundStyle(.secondary)
        }
        .padding(.vertical, Spacing.xs)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func changes(
        _ items: [SnapshotComparison.ItemChange], sign: String?, in comparison: SnapshotComparison
    ) -> some View {
        let history = model.history
        let scheduler = app.scheduler
        ForEach(items.prefix(Self.shownItems)) { item in
            let path = Paths.join(comparison.later.rootPath, item.relativePath)
            ChangeRow(item: item, sign: sign, dates: history?.dates ?? [], sizes: history?.sizes[item.id],
                      limit: scheduler.limit(for: path), onLimit: limitAction(for: item, at: path, in: comparison)) {
                rescan(item, in: comparison)
            }
        }
        if items.count > Self.shownItems {
            Text("Showing the \(Self.shownItems) largest of \(items.count.formatted()).")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func footnote(_ comparison: SnapshotComparison) -> String {
        Self.thresholdNote(comparison)
            + " A folder's change includes the changes inside it. A moved or renamed item shows up twice: where it "
            + "was, and where it is now."
    }

    /// What the two thresholds leave out, in one sentence.
    static func thresholdNote(_ comparison: SnapshotComparison) -> String {
        let earlier = comparison.earlier.minimumBytes
        let later = comparison.later.minimumBytes
        guard earlier != later else {
            return "Items under \(ByteCount(earlier).formatted) aren't saved, so they aren't compared."
        }
        return "The earlier scan kept items of \(ByteCount(earlier).formatted) and up, the later one of "
            + "\(ByteCount(later).formatted) and up, so an item under \(ByteCount(comparison.threshold).formatted) "
            + "that only one of them kept isn't compared."
    }

    /// "Tell me if this grows again", for a folder the later scan recorded: a growth limit a given
    /// amount over its size there, or none to stop. Nil for a file, or a folder the later scan
    /// didn't record.
    private func limitAction(
        for item: SnapshotComparison.ItemChange, at path: String, in comparison: SnapshotComparison
    ) -> ((UInt64?) -> Void)? {
        guard item.kind == .folder, case .recorded(let size) = item.after else { return nil }
        let scheduler = app.scheduler
        let scanFolder = comparison.later.rootPath
        return { allowance in
            guard let allowance else {
                scheduler.removeLimit(for: path)
                return
            }
            Task { await scheduler.setLimit(folder: path, allowance: allowance, size: size, scanFolder: scanFolder) }
        }
    }

    /// Scans the folder again, live. The saved scans themselves never become a selection.
    private func rescan(_ item: SnapshotComparison.ItemChange, in comparison: SnapshotComparison) {
        let path = Paths.join(comparison.later.rootPath, item.relativePath)
        app.scope = .folder(URL(fileURLWithPath: path, isDirectory: true))
        app.selection = .largest
        app.startScan()
    }

    // MARK: Saved scans

    private var savedScansSection: some View {
        Section("Saved scans of \(Paths.lastComponent(model.folder ?? ""))") {
            ForEach(model.folderScans) { scan in
                HStack(spacing: Spacing.m) {
                    VStack(alignment: .leading, spacing: Spacing.xxs) {
                        Text(Self.date(scan.capturedAt))
                        Text(details(scan))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    SizeText(scan.rootSize.allocated)
                        .foregroundStyle(.secondary)
                    Button {
                        model.pendingRemoval = .scan(scan)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove this saved scan")
                    .accessibilityLabel("Remove the saved scan from \(Self.date(scan.capturedAt))")
                    .disabled(model.isWorking)
                }
            }
        }
    }

    private func details(_ scan: ScanSnapshotSummary) -> String {
        // The folder itself is always kept; count what's inside it.
        let items = max(0, scan.retainedItemCount - 1)
        var parts = ["\(Self.count(items, "item", "items")) of \(ByteCount(scan.minimumBytes).formatted) and up"]
        let unread = scan.gapCount + scan.unmeasuredCount
        if unread > 0 {
            parts.append("\(Self.count(unread, "location", "locations")) couldn't be read")
        }
        if scan.volumeID == nil {
            parts.append("disk not identified, so it can't be compared")
        }
        return parts.joined(separator: " · ")
    }

    private var unreadableSection: some View {
        Section("Saved scans Raker can't read") {
            ForEach(model.unreadable) { scan in
                HStack(spacing: Spacing.m) {
                    VStack(alignment: .leading, spacing: Spacing.xxs) {
                        Text(scan.rootPath.map(Self.abbreviated) ?? "Unknown folder")
                        Text(
                            (scan.capturedAt.map { "Saved \(Self.date($0)). " } ?? "")
                                + "This version of Raker can't read it, but it can remove it.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        model.pendingRemoval = .unreadable(scan)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove this saved scan")
                    .accessibilityLabel("Remove this saved scan Raker can't read")
                    .disabled(model.isWorking)
                }
            }
        }
    }

    // MARK: Keeping

    private var retentionSection: some View {
        Section("Keep saved scans") {
            Picker("Every scan for", selection: retentionBinding(\.everyScanDays)) {
                ForEach(Self.choices([1, 2, 3, 7, 14], current: model.retention.everyScanDays), id: \.self) { days in
                    Text(Self.count(days, "day", "days")).tag(days)
                }
            }
            Picker("Then the newest of each day for", selection: retentionBinding(\.dailyDays)) {
                ForEach(Self.choices([7, 14, 30, 60, 90], current: model.retention.dailyDays), id: \.self) { days in
                    Text(Self.count(days, "day", "days")).tag(days)
                }
            }
            Picker("Then the newest of each week for", selection: retentionBinding(\.weeklyMonths)) {
                ForEach(Self.choices([1, 3, 6, 12, 24], current: model.retention.weeklyMonths), id: \.self) { months in
                    Text(Self.count(months, "month", "months")).tag(months)
                }
            }
            Text(
                model.retention.summary + " Periods that would remove saved scans ask first, and they apply to "
                    + "raker snapshots capture too."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .disabled(model.isWorking)
    }

    /// One period of the retention. Changing it asks first when saved scans would go.
    private func retentionBinding(_ period: WritableKeyPath<SnapshotRetention, Int>) -> Binding<Int> {
        Binding(
            get: { model.retention[keyPath: period] },
            set: { value in
                var retention = model.retention
                retention[keyPath: period] = value
                Task { await model.changeRetention(retention) }
            })
    }

    /// The offered periods, with the current one added when it isn't among them.
    static func choices(_ offered: [Int], current: Int) -> [Int] {
        offered.contains(current) ? offered : (offered + [current]).sorted()
    }

    // MARK: Removing

    private var isConfirmingRemoval: Binding<Bool> {
        Binding(get: { model.pendingRemoval != nil }, set: { if !$0 { model.pendingRemoval = nil } })
    }

    private var removalTitle: String {
        switch model.pendingRemoval {
        case .scan(let scan): "Remove the saved scan from \(Self.date(scan.capturedAt))?"
        case .unreadable: "Remove this saved scan?"
        case .all(let count): count == 1 ? "Remove the saved scan?" : "Remove all \(count.formatted()) saved scans?"
        case .expired(_, let count):
            count == 1
                ? "Remove 1 saved scan the new periods don't keep?"
                : "Remove \(count.formatted()) saved scans the new periods don't keep?"
        case nil: ""
        }
    }

    private static func isAll(_ removal: SavedScansModel.Removal) -> Bool {
        if case .all = removal { true } else { false }
    }

    /// What confirming does: for new periods, what they keep and what goes.
    static func removalMessage(_ removal: SavedScansModel.Removal) -> String {
        guard case .expired(let retention, let count) = removal else {
            return "Raker forgets \(isPlural(removal) ? "them" : "it"). The scanned files aren't touched."
        }
        return retention.summary + " Raker forgets the "
            + (count == 1 ? "saved scan" : "\(count.formatted()) saved scans")
            + " these periods don't keep, and the scanned files aren't touched. Cancel keeps the current periods."
    }

    private static func isPlural(_ removal: SavedScansModel.Removal) -> Bool {
        switch removal {
        case .scan, .unreadable: false
        case .all(let count), .expired(_, let count): count != 1
        }
    }

    // MARK: Text

    static func date(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    static func count(_ count: Int, _ one: String, _ many: String) -> String {
        count == 1 ? "1 \(one)" : "\(count.formatted()) \(many)"
    }

    static func abbreviated(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path == home || path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// The timeline's range of sizes: around the folder's sizes rather than from zero, so a few
    /// gigabytes of growth in a large folder show, but at least 5% of the largest size high, so
    /// a tiny change doesn't look like a cliff and the axis labels stay apart. Never below zero.
    nonisolated static func sizeDomain(_ sizes: [UInt64]) -> ClosedRange<Double> {
        // Converted one by one: `Double.init` on its own could mean `Double(bitPattern:)`.
        guard let low = sizes.min().map({ Double($0) }), let high = sizes.max().map({ Double($0) }), high > 0 else {
            return 0...1
        }
        let span = max(high - low, high * 0.05)
        let middle = (low + high) / 2
        var lower = middle - span * 0.6
        var upper = middle + span * 0.6
        if lower < 0 {
            upper -= lower
            lower = 0
        }
        return lower...upper
    }

    /// A chart value back in bytes, kept in range.
    nonisolated static func bytes(_ value: Double) -> UInt64 {
        guard value.isFinite, value > 0 else { return 0 }
        return value >= 18_446_744_073_709_549_568 ? .max : UInt64(value)
    }
}

/// One kind's change: how many of its items grew and shrank, and by how much in all.
private struct KindChangeRow: View {
    let change: StorageKindChange

    var body: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: change.kind.symbol)
                .foregroundStyle(change.kind.color)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(change.kind.title)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(net)
                .monospacedDigit()
                .foregroundStyle(change.hasExactChange ? .primary : .secondary)
                .accessibilityLabel(change.hasExactChange ? net : "No exactly known change")
        }
        .padding(.vertical, Spacing.xxs)
        .accessibilityElement(children: .combine)
    }

    /// The exact net change, or a dash when no item both scans recorded changed.
    private var net: String {
        guard change.hasExactChange else { return "—" }
        let bytes = change.changeBytes
        if bytes > 0 { return "+" + ByteCount(UInt64(bytes)).formatted }
        if bytes < 0 { return "−" + ByteCount(bytes.magnitude).formatted }
        return "No net change"
    }

    private var detail: String {
        var parts: [String] = []
        if change.grewCount > 0 {
            parts.append(
                "\(WhatGrewView.count(change.grewCount, "item", "items")) grew by \(ByteCount(change.grewBytes).formatted)")
        }
        if change.shrankCount > 0 {
            parts.append(
                "\(WhatGrewView.count(change.shrankCount, "item", "items")) shrank by "
                    + ByteCount(change.shrankBytes).formatted)
        }
        if change.onlyLaterCount > 0 {
            parts.append(
                "\(WhatGrewView.count(change.onlyLaterCount, "item", "items")) only in the later scan, at least "
                    + ByteCount(change.onlyLaterBytes).formatted)
        }
        if change.onlyEarlierCount > 0 {
            parts.append(
                "\(WhatGrewView.count(change.onlyEarlierCount, "item", "items")) only in the earlier scan, at least "
                    + ByteCount(change.onlyEarlierBytes).formatted)
        }
        return parts.joined(separator: ", ")
    }
}

/// One item that changed: its name and path, its size in each scan, and the change.
private struct ChangeRow: View {
    let item: SnapshotComparison.ItemChange
    /// "+" or "−"; nil for an item whose change isn't known.
    let sign: String?
    /// For a folder's sparkline: when each saved scan of the timeline finished, and the
    /// folder's size in each, nil where a scan didn't record it.
    let dates: [Date]
    let sizes: [UInt64?]?
    /// The folder's growth alert, if the person set one.
    let limit: GrowthLimit?
    /// Sets a growth alert a given amount over the folder's size, or stops it with nil; nil
    /// where none can be set.
    let onLimit: ((UInt64?) -> Void)?
    let onScan: () -> Void

    var body: some View {
        HStack(spacing: Spacing.s) {
            HStack(spacing: Spacing.s) {
                Image(systemName: item.kind == .folder ? "folder" : "doc")
                    .foregroundStyle(Palette.lagoon)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 0) {
                    Text(name)
                    if let folder {
                        Text("In \(folder)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Text(sizeText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let sizes, sizes.compactMap({ $0 }).count >= 2 {
                    Sparkline(dates: dates, sizes: sizes)
                        .frame(width: 64, height: 20)
                        .help("The folder's size at the timeline's saved scans")
                }
                Text(change)
                    .monospacedDigit()
                    .foregroundStyle(sign == nil ? .secondary : .primary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(item.relativePath), \(item.kind == .folder ? "folder" : "file")")
            .accessibilityValue(spokenChange + spokenHistory)
            if let onLimit {
                Menu {
                    ForEach(Scheduler.allowances, id: \.self) { allowance in
                        Button("If It Grows by \(ByteCount(allowance).formatted)") { onLimit(allowance) }
                    }
                    if limit != nil {
                        Divider()
                        Button("Stop Telling Me") { onLimit(nil) }
                    }
                } label: {
                    Image(systemName: limit == nil ? "bell" : "bell.fill")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(limit.map { "Tells you once if it grows past \(ByteCount($0.limit).formatted)" } ?? "Tell me if this grows again")
                .accessibilityLabel(limit == nil ? "Tell me if \(name) grows again" : "Change the growth alert for \(name)")
            } else {
                // Keeps the change column in line with rows that have the menu.
                Image(systemName: "bell").hidden().accessibilityHidden(true)
            }
            if item.kind == .folder, case .recorded = item.after {
                Button(action: onScan) {
                    Image(systemName: "magnifyingglass")
                }
                .buttonStyle(.borderless)
                .help("Scan this folder now")
                .accessibilityLabel("Scan \(name) now")
            } else {
                // Keeps the change column in line with rows that have the button.
                Image(systemName: "magnifyingglass").hidden().accessibilityHidden(true)
            }
        }
        .padding(.vertical, Spacing.xxs)
    }

    /// The item's name and the folder it's in, split at the last "/" byte, so a name that
    /// starts with a combining mark keeps it.
    private var name: String {
        let path = item.relativePath.utf8
        guard let slash = path.lastIndex(of: UInt8(ascii: "/")) else { return item.relativePath }
        return String(decoding: path[path.index(after: slash)...], as: UTF8.self)
    }

    private var folder: String? {
        let path = item.relativePath.utf8
        return path.lastIndex(of: UInt8(ascii: "/")).map { String(decoding: path[..<$0], as: UTF8.self) }
    }

    private var change: String {
        guard let sign else { return "Change not known" }
        return sign + ByteCount(item.bytes).formatted + (item.isExact ? "" : " or more")
    }

    private var sizeText: String {
        let text = "\(Self.text(item.before, later: false, uncertain: sign == nil)) → "
            + Self.text(item.after, later: true, uncertain: sign == nil)
        return sign == nil ? text + ", as measured" : text
    }

    private var spokenChange: String {
        let from = Self.text(item.before, later: false, uncertain: sign == nil)
        let to = Self.text(item.after, later: true, uncertain: sign == nil)
        let amount = ByteCount(item.bytes).formatted
        switch sign {
        case "+": return "grew by \(item.isExact ? "" : "at least ")\(amount), from \(from) to \(to)"
        case "−": return "shrank by \(item.isExact ? "" : "at least ")\(amount), from \(from) to \(to)"
        default: return "change not known: part of it couldn't be read. As measured, from \(from) to \(to)"
        }
    }

    /// The sparkline in words: how many saved scans recorded the folder, and its range.
    private var spokenHistory: String {
        guard let sizes else { return "" }
        let recorded = sizes.compactMap { $0 }
        guard recorded.count >= 2, let low = recorded.min(), let high = recorded.max() else { return "" }
        return ". Recorded in \(recorded.count) of \(sizes.count) saved scans, from \(ByteCount(low).formatted) "
            + "to \(ByteCount(high).formatted)"
    }

    /// One scan's size: recorded, or what not being recorded can mean.
    private static func text(_ size: SnapshotComparison.ItemChange.Size, later: Bool, uncertain: Bool) -> String {
        switch size {
        case .recorded(let bytes): ByteCount(bytes).formatted
        case .notRecorded(let threshold) where threshold > 0 && !uncertain:
            "under \(ByteCount(threshold).formatted) or \(later ? "gone" : "not there")"
        case .notRecorded: uncertain ? "not recorded" : (later ? "gone" : "not there")
        }
    }
}

/// A folder's size at each saved scan of the timeline, as a small line placed by time like the
/// timeline above it. Where a scan didn't record the folder, the line breaks.
private struct Sparkline: View {
    let dates: [Date]
    let sizes: [UInt64?]

    var body: some View {
        Canvas { context, size in
            let recorded = sizes.compactMap { $0 }
            guard dates.count == sizes.count, let low = recorded.min(), let high = recorded.max(),
                let first = dates.first, let last = dates.last
            else { return }
            let span = max(last.timeIntervalSince(first), 1)
            let range = Double(high - low)
            let inset = 2.0
            func point(_ index: Int, _ bytes: UInt64) -> CGPoint {
                let x = inset + dates[index].timeIntervalSince(first) / span * (size.width - 2 * inset)
                let height = range == 0 ? 0.5 : Double(bytes - low) / range
                return CGPoint(x: x, y: inset + (1 - height) * (size.height - 2 * inset))
            }
            var line = Path()
            var drawing = false
            for (index, bytes) in sizes.enumerated() {
                guard let bytes else {
                    drawing = false
                    continue
                }
                if drawing { line.addLine(to: point(index, bytes)) } else { line.move(to: point(index, bytes)) }
                drawing = true
            }
            context.stroke(line, with: .color(Palette.lagoon), lineWidth: 1.5)
            if let index = sizes.lastIndex(where: { $0 != nil }), let bytes = sizes[index] {
                let end = point(index, bytes)
                let dot = CGRect(x: end.x - inset, y: end.y - inset, width: 2 * inset, height: 2 * inset)
                context.fill(Path(ellipseIn: dot), with: .color(Palette.lagoon))
            }
        }
        .accessibilityHidden(true)
    }
}

/// The timeline for VoiceOver's audio graphs.
private struct TimelineDescriptor: AXChartDescriptorRepresentable {
    let scans: [ScanSnapshotSummary]
    let folder: String

    func makeChartDescriptor() -> AXChartDescriptor {
        let times = scans.map(\.capturedAt.timeIntervalSince1970)
        let sizes = scans.map { Double($0.rootSize.allocated) }
        let xAxis = AXNumericDataAxisDescriptor(
            title: "Finished", range: (times.min() ?? 0)...(times.max() ?? 0), gridlinePositions: []
        ) { Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .shortened) }
        let yAxis = AXNumericDataAxisDescriptor(
            title: "Space used", range: 0...(sizes.max() ?? 0), gridlinePositions: []
        ) { ByteCount(WhatGrewView.bytes($0)).formatted }
        let series = AXDataSeriesDescriptor(
            name: Paths.lastComponent(folder), isContinuous: true,
            dataPoints: zip(times, sizes).map { AXDataPoint(x: $0, y: $1) })
        return AXChartDescriptor(
            title: "Space used by \(Paths.lastComponent(folder))", summary: nil, xAxis: xAxis, yAxis: yAxis,
            additionalAxes: [], series: [series])
    }
}
