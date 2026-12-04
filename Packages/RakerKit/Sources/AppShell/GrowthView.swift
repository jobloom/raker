import Charts
import DesignSystem
import RakerFoundation
import RakerModel
import SpaceIndex
import SwiftUI

struct GrowthView: View {
    @Bindable var app: AppModel
    @Bindable var model: ScanHistoryModel

    var body: some View {
        List {
            Section {
                PanelHeading(
                    title: "What grew?", symbol: "chart.line.uptrend.xyaxis",
                    detail:
                        "Compare saved observations of the same folder. Historical entries are never cleanup selections.",
                    tint: Palette.lagoon
                )
                .padding(.vertical, Spacing.s)
                HStack {
                    Picker("Save items above", selection: $model.minimumBytes) {
                        Text("1 MiB").tag(UInt64(1_048_576))
                        Text("10 MiB").tag(UInt64(10_485_760))
                        Text("100 MiB").tag(UInt64(104_857_600))
                    }.frame(maxWidth: 240)
                    Button("Save Current Scan", systemImage: "square.and.arrow.down") {
                        if let report = app.report { Task { await model.save(report) } }
                    }.disabled(app.report == nil || model.busy || !model.isAvailable)
                    if model.busy { ProgressView().controlSize(.small) }
                }
                if let report = app.report {
                    Text("Current scan: \(report.tree.rootPath) · \(report.finishedAt.formatted())").font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                } else {
                    Text("Complete a folder scan in Overview, then save it here as a baseline.").foregroundStyle(
                        .secondary)
                }
                if let problem = model.problem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(Palette.expert)
                        .accessibilityLabel("History error: \(problem)")
                }
            }
            if !model.summaries.isEmpty {
                Section("Compare observations") {
                    Picker("Folder", selection: Binding(get: { model.rootPath }, set: { model.pickRoot($0) })) {
                        ForEach(model.roots, id: \.self) { path in Text(path).tag(Optional(path)) }
                    }.disabled(model.busy)
                    HStack {
                        snapshotPicker("Baseline", selection: $model.olderID)
                        snapshotPicker("Compare with", selection: $model.newerID)
                        Button("Compare") { Task { await model.compare() } }
                            .disabled(
                                model.busy || model.olderID == nil || model.newerID == nil
                                    || model.olderID == model.newerID)
                    }
                    if model.scoped.count >= 2 { timeline }
                    Text(
                        "Allocated bytes recorded at each scan, not free-space savings. Skipped or unmeasured scopes are omitted from the timeline."
                    )
                    .font(.caption).foregroundStyle(.secondary)
                }
                if let comparison = model.comparison {
                    Section("Measured change") {
                        if let change = comparison.rootChange {
                            Label(changeText(change), systemImage: "chart.bar.xaxis")
                                .font(.title2.weight(.semibold)).monospacedDigit()
                            Text("Change in this folder's measured allocated bytes.").foregroundStyle(.secondary)
                        }
                        if comparison.hasAccessGaps {
                            Label(
                                "Access gaps prevent a complete total. Affected paths have no exact change estimate.",
                                systemImage: "eye.slash"
                            )
                            .foregroundStyle(.secondary)
                        }
                        if comparison.changes.isEmpty { Text("No recorded allocated-size changes.") }
                        ForEach(comparison.changes.prefix(500)) { row in growthRow(row, comparison: comparison) }
                        if comparison.changes.count > 500 {
                            Text("Showing the 500 highest-ranked changes of \(comparison.changes.count.formatted()).")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Text(
                            "Not recorded can mean below the threshold, removed, or unreadable. Nested folder changes overlap; they are not added together."
                        )
                        .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Saved scans") {
                    ForEach(model.scoped) { summary in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(summary.capturedAt.formatted(date: .abbreviated, time: .standard))
                                Text(
                                    "\(summary.retainedItemCount) recorded items · \(summary.skipped.count + summary.unmeasuredPaths.count) access gaps"
                                )
                                .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            SizeText(summary.rootSize.allocated)
                            Button("Remove Baseline", systemImage: "trash", role: .destructive) {
                                model.pendingRemoval = summary
                            }
                            .labelStyle(.iconOnly).disabled(model.busy)
                        }
                    }
                }
            } else if !model.busy {
                Section {
                    Text("No saved scans yet. Save a complete scan now, then compare it with a later observation.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("What grew")
        .toolbar {
            Button("Refresh History", systemImage: "arrow.clockwise") { Task { await model.refresh() } }.disabled(
                model.busy)
        }
        .task { await model.refresh() }
        .confirmationDialog(
            "Remove this saved baseline?",
            isPresented: Binding(
                get: { model.pendingRemoval != nil }, set: { if !$0 { model.pendingRemoval = nil } }
            )
        ) {
            if let snapshot = model.pendingRemoval {
                Button("Remove Baseline", role: .destructive) {
                    model.pendingRemoval = nil
                    Task { await model.remove(snapshot.id) }
                }
            }
            Button("Cancel", role: .cancel) { model.pendingRemoval = nil }
        } message: {
            Text("Only Raker's historical observation is removed. Source files stay where they are.")
        }
    }

    private func snapshotPicker(_ title: String, selection: Binding<UUID?>) -> some View {
        Picker(title, selection: selection) {
            Text("Choose a scan").tag(Optional<UUID>.none)
            ForEach(model.scoped) { summary in
                Text(summary.capturedAt.formatted(date: .abbreviated, time: .standard)).tag(Optional(summary.id))
            }
        }.disabled(model.busy)
    }

    private var timeline: some View {
        Chart(timelineRecords) { snapshot in
            LineMark(
                x: .value("Scan date", snapshot.capturedAt),
                y: .value("Allocated bytes", Double(snapshot.rootSize.allocated))
            )
            .foregroundStyle(Palette.lagoon)
            .symbol(.circle)
        }
        .frame(height: 140)
        .chartYAxis {
            AxisMarks { value in
                AxisGridLine()
                AxisValueLabel {
                    if let bytes = value.as(Double.self), bytes.isFinite, bytes >= 0, bytes < Double(UInt64.max) {
                        Text(ByteCount(UInt64(bytes)).formatted)
                    }
                }
            }
        }
        .accessibilityLabel("Historical allocated storage for \(model.rootPath ?? "this folder")")
    }

    private var timelineRecords: [ScanSnapshotSummary] {
        guard let selected = model.scoped.first(where: { $0.id == model.newerID }), let volume = selected.volumeID
        else { return [] }
        return model.scoped.filter {
            $0.volumeID?.lowercased() == volume.lowercased() && $0.crossesMountPoints == selected.crossesMountPoints
                && $0.skipped.isEmpty && $0.unmeasuredPaths.isEmpty
        }.sorted { $0.capturedAt < $1.capturedAt }
    }

    private func growthRow(_ row: EntryGrowth, comparison: SnapshotComparison) -> some View {
        HStack {
            Image(systemName: row.kind == .folder ? "folder" : "doc").foregroundStyle(Palette.lagoon)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.relativePath).lineLimit(2).textSelection(.enabled)
                Text(
                    "\(row.before.map { ByteCount($0.size.allocated).formatted } ?? "Not recorded") → \(row.after.map { ByteCount($0.size.allocated).formatted } ?? "Not recorded")"
                )
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let change = row.change {
                Text(changeText(change)).monospacedDigit()
            } else {
                Text(row.measurement == .incomplete ? "Incomplete measurement" : "Not recorded in both").font(.caption)
                    .foregroundStyle(.secondary)
            }
            if row.kind == .folder, row.after != nil {
                Button("Scan Folder", systemImage: "magnifyingglass") {
                    let root = URL(fileURLWithPath: comparison.after.rootPath)
                    app.scope = .folder(root.appendingPathComponent(row.relativePath))
                    app.selection = .largest
                    app.startScan()
                }.buttonStyle(.borderless)
            }
        }.padding(.vertical, 4)
    }

    private func changeText(_ change: ByteChange) -> String {
        switch change {
        case .increased(let bytes): "+" + ByteCount(bytes).formatted
        case .decreased(let bytes): "−" + ByteCount(bytes).formatted
        case .unchanged: "No allocated-size change"
        }
    }
}
