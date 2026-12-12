import DesignSystem
import Foundation
import RakerFoundation
import SwiftUI

/// What Grew's reminders and scheduled scans: how often, and of which folder.
struct ScheduleSection: View {
    @Bindable var app: AppModel
    @Bindable var scheduler: Scheduler
    /// The folders with saved scans, which scheduled scans can read too.
    let folders: [String]

    var body: some View {
        Section("Reminders and scheduled scans") {
            Picker("Remind me to scan", selection: reminder) {
                Text("Never").tag(ScanFrequency?.none)
                ForEach(ScanFrequency.allCases, id: \.self) { frequency in
                    Text(frequency.title).tag(ScanFrequency?.some(frequency))
                }
            }
            Picker("Scan on a schedule", selection: scanFrequency) {
                Text("Never").tag(ScanFrequency?.none)
                ForEach(ScanFrequency.allCases, id: \.self) { frequency in
                    Text(frequency.title).tag(ScanFrequency?.some(frequency))
                }
            }
            Picker("Folder", selection: folder) {
                ForEach(choices, id: \.self) { path in
                    Text(Scheduler.name(of: path)).tag(path)
                }
            }
            .help("What scheduled scans read, and what a reminder offers to scan")
            if let next = nextText {
                Text(next).monospacedDigit()
            }
            if let problem = scheduler.problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Palette.ochre)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("A scheduled scan reads sizes only, at low priority, saves the scan here and tells you what grew. It waits "
                + "while you scan or clean, or while the Mac is in Low Power Mode or warm, and it never removes anything. "
                + "Both run while Raker is open, in its window or the menu bar.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(scheduler.isRequestingPermission)
    }

    /// Home, Downloads, the whole disk and every folder with saved scans, each once, the
    /// schedule's own folder included.
    private var choices: [String] {
        var paths = [NSHomeDirectory(), ScanScopeChoice.downloads.path]
        if app.startupDisk != nil { paths.append("/") }
        paths += folders
        paths.append(scheduler.folder)
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }

    private var nextText: String? {
        if scheduler.isScanning { return "Scanning \(Scheduler.name(of: scheduler.folder)) on its schedule…" }
        if scheduler.isWaiting { return "Due, and waiting for the Mac to leave Low Power Mode, cool down, or finish your scan or cleanup." }
        var lines: [String] = []
        if let next = scheduler.nextScan {
            lines.append("Next scheduled scan of \(Scheduler.name(of: scheduler.folder)): \(Self.date(next)).")
        }
        if let next = scheduler.nextReminder {
            lines.append("Next reminder: \(Self.date(next)), unless Raker scans before then.")
        }
        return lines.isEmpty ? nil : lines.joined(separator: " ")
    }

    private var reminder: Binding<ScanFrequency?> {
        Binding(get: { scheduler.reminder }, set: { value in Task { await scheduler.setReminder(value) } })
    }

    private var scanFrequency: Binding<ScanFrequency?> {
        Binding(get: { scheduler.scanFrequency }, set: { value in Task { await scheduler.setScanFrequency(value) } })
    }

    private var folder: Binding<String> {
        Binding(get: { scheduler.folder }, set: { scheduler.setFolder($0) })
    }

    static func date(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day().hour().minute())
    }
}

/// The folders the person asked to hear about if they grow again, with what the last scheduled
/// scan found.
struct GrowthAlertsSection: View {
    @Bindable var scheduler: Scheduler

    var body: some View {
        if !scheduler.limits.isEmpty {
            Section("Growth alerts") {
                ForEach(scheduler.limits) { limit in
                    HStack(spacing: Spacing.m) {
                        Image(systemName: limit.isPast ? "bell.badge.fill" : "bell.fill")
                            .foregroundStyle(limit.isPast ? Palette.ochre : Palette.lagoon)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: Spacing.xxs) {
                            Text(Scheduler.name(of: limit.folder))
                            Text(WhatGrewView.abbreviated(limit.folder))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(Self.status(limit))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Spacer()
                        Button {
                            scheduler.removeLimit(for: limit.folder)
                        } label: {
                            Image(systemName: "bell.slash")
                        }
                        .buttonStyle(.borderless)
                        .help("Stop telling me about this folder")
                        .accessibilityLabel("Stop the growth alert for \(Scheduler.name(of: limit.folder))")
                    }
                }
                if scheduler.scanFrequency == nil {
                    HStack {
                        Text("Scheduled scans check these, and they're off.")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Scan Every Week") {
                            Task { await scheduler.setScanFrequency(.weekly) }
                        }
                    }
                } else {
                    Text("Each scheduled scan checks them, and tells you once when a folder grows past its limit; "
                        + "again only after it has been back under.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    static func status(_ limit: GrowthLimit) -> String {
        let bound = ByteCount(limit.limit).formatted
        guard let size = limit.lastSize, let checked = limit.checkedAt else {
            return "Tells you past \(bound), from \(ByteCount(limit.sizeWhenSet).formatted) on "
                + "\(limit.setAt.formatted(date: .abbreviated, time: .omitted)); not checked yet"
        }
        let when = checked.formatted(date: .abbreviated, time: .omitted)
        guard size > limit.limit else { return "\(ByteCount(size).formatted) of its \(bound) limit, checked \(when)" }
        let told = limit.notifiedAt.map { ", told you \($0.formatted(date: .abbreviated, time: .omitted))" } ?? ""
        return "\(ByteCount(size).formatted), past its \(bound) limit, checked \(when)\(told)"
    }
}

/// How much of what a cleanup removed has come back, under its receipt in History.
struct GrowBackRow: View {
    let growBack: SavedScansModel.GrowBack

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(headline)
                    .monospacedDigit()
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } icon: {
            Image(systemName: "arrow.clockwise.circle")
                .foregroundStyle(Palette.lagoon)
        }
        .padding(.vertical, Spacing.xxs)
        .accessibilityElement(children: .combine)
    }

    var headline: String {
        guard growBack.coveredItems > 0 else { return "What came back isn't known yet" }
        let removed = ByteCount(growBack.removedBytes).formatted
        let back = ByteCount(growBack.cameBack).formatted
        if growBack.cameBack == 0 { return "None of the \(removed) it removed has come back" }
        if growBack.cameBack > growBack.removedBytes { return "More has come back than it removed: \(back) where its \(removed) was" }
        return "\(back) of the \(removed) it removed has come back"
    }

    var detail: String {
        guard growBack.coveredItems > 0, let asOf = growBack.asOf else {
            return "No saved scan since this cleanup holds what it removed. Save a scan of the folder in What Grew, or "
                + "scan it on a schedule, to see what grows back."
        }
        let scan = growBack.folder.map { "the saved scan of \(Scheduler.name(of: $0))" } ?? "the newest saved scans"
        var parts = ["Where each item was, as of \(scan) on \(asOf.formatted(date: .abbreviated, time: .shortened))"]
        if growBack.notRecorded > 0 {
            let count = growBack.notRecorded
            parts.append("\(count.formatted()) item\(count == 1 ? " isn't" : "s aren't") there, or "
                + "\(count == 1 ? "is" : "are") under the \(ByteCount(growBack.threshold).formatted) saved scans keep")
        }
        let uncovered = growBack.removedItems - growBack.coveredItems
        if uncovered > 0 {
            parts.append("\(uncovered.formatted()) item\(uncovered == 1 ? " isn't" : "s aren't") in a later saved scan")
        }
        return parts.joined(separator: ". ") + "."
    }
}
