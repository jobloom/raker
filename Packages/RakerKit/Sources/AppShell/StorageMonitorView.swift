import AppKit
import Charts
import DesignSystem
import RakerFoundation
import RakerModel
import SwiftUI
import SystemKit
import VisualizationKit

/// Settings → Storage Monitor.
struct StorageMonitorSettings: View {
    @Bindable var model: StorageMonitorModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.xl) {
                PanelHeading(
                    title: "Storage Monitor", symbol: "menubar.rectangle",
                    detail: "See how much space is free from the menu bar, and get a notification when it runs low. "
                        + "Raker only reads how full the disk is: it doesn't scan folders or remove anything in the background.",
                    tint: Palette.lagoon)
                menuBar
                notifications
                history
            }
            .padding(Spacing.xl)
        }
        .onAppear { model.refreshLoginItem() }
        // Opening at login can be changed in System Settings while this stays open.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshLoginItem()
        }
    }

    private var menuBar: some View {
        AccessSection(
            title: "Menu Bar",
            detail: "Raker checks the disk that holds your home folder every 5 minutes while it's open."
        ) {
            VStack(alignment: .leading, spacing: Spacing.s) {
                Toggle(
                    "Show free space in the menu bar",
                    isOn: Binding(
                        get: { model.isEnabled },
                        set: { enabled in
                            model.setEnabled(enabled)
                            if !enabled { MenuBarMode.monitorTurnedOff() }
                        })
                )
                Text(
                    "With this on, closing Raker's window keeps Raker in the menu bar; choose Quit Raker there to stop it."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                Toggle(
                    "Open Raker in the menu bar when you log in",
                    isOn: Binding(get: { model.launchAtLogin != .off }, set: { model.setLaunchAtLogin($0) })
                )
                // Turning it off always works, also when it was left on without the menu bar.
                .disabled(!model.isEnabled && model.launchAtLogin == .off)
                Text(
                    model.isEnabled
                        ? "Raker then starts without a window, in the menu bar only. It's listed under Open at Login in "
                            + "System Settings → General → Login Items, where you can also remove it."
                        : "Turn on free space in the menu bar first: opened at login, Raker shows only that, without a window."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                if model.launchAtLogin == .needsApproval {
                    HStack {
                        ProblemLabel("macOS needs your OK in Login Items before Raker can open at login.")
                        Button("Open Login Items…") { model.openLoginItemSettings() }
                    }
                }
                if let problem = model.loginItemProblem {
                    ProblemLabel(problem)
                }
            }
        }
    }

    private var notifications: some View {
        AccessSection(title: "Notifications", detail: "macOS asks once whether Raker may notify you.") {
            VStack(alignment: .leading, spacing: Spacing.s) {
                Toggle(
                    "Notify me when space runs low",
                    isOn: Binding(
                        get: { model.alertsEnabled },
                        set: { enabled in Task { await model.setAlertsEnabled(enabled) } })
                )
                .disabled(!model.isEnabled || model.isRequestingPermission)
                Picker(
                    "When less than",
                    selection: Binding(get: { model.threshold }, set: { model.setThreshold($0) })
                ) {
                    ForEach(LowSpaceAlerts.thresholds, id: \.self) { bytes in
                        Text("\(ByteCount(bytes).formatted) is available").tag(bytes)
                    }
                }
                .fixedSize()
                .disabled(model.isRequestingPermission)
                Text(
                    "This counts space macOS can free up by itself, like the figure in the menu bar. You're notified once "
                        + "when space drops below this amount, and again only after it has risen well above it and dropped "
                        + "again, at most once a day."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                if model.isRequestingPermission {
                    ProgressView("Waiting for your answer about notifications…")
                        .controlSize(.small)
                }
                if let problem = model.alertProblem {
                    ProblemLabel(problem)
                }
            }
        }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text(
                "To show how free space changed, Raker keeps one reading an hour for 7 days, on this Mac only."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            if let problem = model.historyProblem {
                ProblemLabel(problem)
            }
        }
    }
}

/// The menu bar item: the space available. SwiftUI draws it as soon as Raker opens, also at
/// login, when Raker has no window. So it's what gives the model a way to open one there:
/// clicking a low-space notification then opens Raker's window before the menu was ever opened.
struct StorageMenuBarLabel: View {
    let app: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let monitor = app.storageMonitor
        Label(monitor.menuBarTitle, systemImage: "internaldrive")
            .labelStyle(.titleAndIcon)
            .accessibilityLabel("Space available, from Raker")
            .accessibilityValue(monitor.readingProblem == nil && monitor.latest != nil ? monitor.menuBarTitle : "Unknown")
            .onAppear { app.openMainWindow = { openWindow(id: "main") } }
    }
}

/// What the menu bar item opens.
struct StorageMenuView: View {
    @Bindable var app: AppModel
    @Bindable var model: StorageMonitorModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            if let reading = model.latest {
                details(of: reading)
            } else if model.readingProblem == nil {
                HStack(spacing: Spacing.s) {
                    ProgressView().controlSize(.small)
                    Text("Checking free space…").foregroundStyle(.secondary)
                }
            }
            if let problem = model.readingProblem {
                ProblemLabel(problem)
            }
            if let problem = model.alertProblem {
                ProblemLabel(problem)
            }
            TrashMenuRow(app: app, model: app.trash)
            if !model.otherVolumes.isEmpty {
                otherDisks
            }
            alerts
            Divider()
            LiveCards(model: app.performance)
            Divider()
            HStack {
                Button("Open Raker") { app.showMainWindow() }
                Spacer()
                Button("Scan Now") { scanNow() }
                    .keyboardShortcut("r")
                    .help(app.isShowingFirstRun ? "Opens Raker's welcome" : "Opens Raker and scans \(app.scope.title)")
            }
            VStack(alignment: .leading, spacing: Spacing.s) {
                Button("Review Downloads") {
                    app.selection = .downloads
                    app.showMainWindow()
                }
                Button("Storage Monitor Settings…") {
                    app.settingsTab = .storageMonitor
                    NSApp.setActivationPolicy(.regular)
                    openSettings()
                    NSApp.activate()
                }
                .keyboardShortcut(",")
            }
            Divider()
            Button("Quit Raker") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        }
        .buttonStyle(.borderless)
        .padding(Spacing.l)
        .frame(width: 300, alignment: .leading)
        .tint(Palette.accent)
        .onAppear { app.openMainWindow = { openWindow(id: "main") } }
        .background(PanelVisibilityReader { open in if model.isMenuOpen != open { model.isMenuOpen = open } })
        .task { await model.refresh() }
        .task(id: model.isMenuOpen) {
            // A question left open when the panel closed isn't asked again later.
            app.trash.dismissMessages(for: .menuBar)
            guard model.isMenuOpen else { return }
            await model.refresh()
            await model.refreshOtherVolumes()
        }
        // The Trash's size, read when the panel opens, never in the background.
        .task(id: model.isMenuOpen) {
            guard model.isMenuOpen else { return }
            await app.refreshTrash(includingMail: false)
        }
        // Sampled only while the panel is open: the task ends when it closes.
        .task(id: model.isMenuOpen) {
            guard model.isMenuOpen else { return }
            await app.performance.watch()
        }
    }

    /// Opens Raker on the Overview and scans what's chosen there, as its Scan button does. A
    /// scan under way goes on; while the welcome shows, it only opens the window.
    private func scanNow() {
        app.selection = .overview
        app.showMainWindow()
        if !app.isScanning, !app.isShowingFirstRun { app.startScan() }
    }

    private var otherDisks: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            ForEach(model.otherVolumes, id: \.volumeID) { volume in
                let available = ByteCount(volume.space.availableIncludingPurgeable).formatted
                HStack {
                    Label(volume.volumeName, systemImage: "externaldrive")
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text("\(available) available")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
                .help("\(available) available of \(ByteCount(volume.space.total).formatted)")
                .accessibilityElement(children: .combine)
            }
        }
    }

    /// Low-space notifications and their threshold: the same settings as in Settings. Turning
    /// them on here asks macOS for permission the first time, as it does there.
    private var alerts: some View {
        HStack(spacing: Spacing.s) {
            Toggle(
                "Notify me below",
                isOn: Binding(get: { model.alertsEnabled }, set: { enabled in Task { await model.setAlertsEnabled(enabled) } })
            )
            .toggleStyle(.checkbox)
            .disabled(model.isRequestingPermission)
            Picker("Notify me below", selection: Binding(get: { model.threshold }, set: { model.setThreshold($0) })) {
                ForEach(LowSpaceAlerts.thresholds, id: \.self) { bytes in
                    Text(ByteCount(bytes).formatted).tag(bytes)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
            .disabled(model.isRequestingPermission)
            if model.isRequestingPermission {
                ProgressView().controlSize(.small)
            }
        }
        .help("A notification when less than this is available on this disk, counting space macOS can free up")
    }

    private func details(of reading: VolumeReading) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack {
                Label(reading.volumeName, systemImage: "internaldrive")
                    .font(.headline)
                Spacer()
                Button {
                    Task {
                        await model.refresh()
                        await model.refreshOtherVolumes()
                    }
                } label: {
                    Label("Check Again", systemImage: "arrow.clockwise")
                }
                .labelStyle(.iconOnly)
                .help("Check the free space again")
                .disabled(model.isReading)
            }
            HStack(alignment: .center, spacing: Spacing.m) {
                MiniRing(space: reading.space, isLow: reading.space.availableIncludingPurgeable < model.threshold)
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text("\(ByteCount(reading.space.availableIncludingPurgeable).formatted) available")
                        .font(.title2.weight(.semibold))
                        .monospacedDigit()
                    if !model.history.isEmpty {
                        Sparkline(samples: model.history, summary: model.trend.map(Self.describe))
                    }
                }
            }
            Group {
                if reading.space.purgeableEstimate > 0 {
                    Text(
                        "Includes about \(ByteCount(reading.space.purgeableEstimate).formatted) that macOS frees up when it needs the space."
                    )
                }
                if let trend = model.trend {
                    Text(Self.describe(trend))
                }
                Text("Checked at \(reading.observedAt.formatted(date: .omitted, time: .shortened)).")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// "Down 2.8 GB since Dec 5 at 2:29 AM.": how the space available changed in the last days.
    static func describe(_ trend: StorageTrend) -> String {
        let since = trend.since.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        if trend.now == trend.earlier { return "No change since \(since)." }
        let change = ByteCount(trend.now > trend.earlier ? trend.now - trend.earlier : trend.earlier - trend.now)
        return "\(trend.now > trend.earlier ? "Up" : "Down") \(change.formatted) since \(since)."
    }
}

/// The menu's Trash row: what every Trash holds, and Empty, which asks first, in the panel
/// itself, naming the count and the size and saying it's permanent.
private struct TrashMenuRow: View {
    @Bindable var app: AppModel
    @Bindable var model: TrashModel

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if let request = model.request, request.origin == .menuBar {
                question(request)
            } else if model.isEmptying, model.emptyingOrigin == .menuBar {
                EmptyingProgressView(progress: model.progress)
            } else {
                summary
            }
            if let notice = model.notice, notice.origin == .menuBar {
                Text(notice.text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let outcome = model.lastOutcome, outcome.origin == .menuBar {
                Text(TrashMenuRow.describe(outcome))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var summary: some View {
        HStack {
            Label("Trash", systemImage: model.totalItemCount > 0 ? "trash.fill" : "trash")
            Spacer()
            Group {
                if model.listedAt == nil {
                    Text(model.isListing ? "Measuring…" : "—")
                } else if model.rows.allSatisfy({ $0.listing == nil }) {
                    Text("Needs Full Disk Access")
                } else if model.totalItemCount == 0 {
                    Text("Empty")
                } else {
                    Text(ByteCount(model.totalBytes).formatted).monospacedDigit()
                }
            }
            .foregroundStyle(.secondary)
            if model.totalItemCount > 0 {
                Button("Empty…") { Task { await app.askToEmptyTrash(from: .menuBar) } }
                    .disabled(app.isCleaning || app.isRestoring || model.isEmptying)
                    .help("Deletes everything in the Trash permanently, after asking")
            }
        }
        .font(.callout)
        .help(help)
        .accessibilityElement(children: .combine)
    }

    private var help: String {
        guard model.listedAt != nil else { return "The Trash's size, read when this menu opens" }
        var text = "\(TrashText.items(model.totalItemCount)) in the Trash"
        let disks = model.rows.filter { $0.itemCount > 0 }.map(\.location.volumeName)
        if disks.count > 1 { text += ", on " + TrashText.list(disks) }
        if model.hasUnreadableTrash { text += ". Raker can't read every Trash: Full Disk Access lets it." }
        return text
    }

    private func question(_ request: TrashModel.Request) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Label(request.title, systemImage: "trash")
                .font(.callout.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            Text(request.message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { model.cancel() }
                    .keyboardShortcut(.cancelAction)
                Button(request.confirmTitle, role: .destructive) { Task { await app.emptyConfirmedTrash() } }
                    .disabled(app.isCleaning || model.isEmptying)
            }
            .buttonStyle(.bordered)
        }
        .padding(Spacing.s)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    static func describe(_ outcome: TrashModel.Outcome) -> String {
        if let refused = outcome.reports.first(where: { $0.refusal != nil }), outcome.deletedCount == 0, let refusal = refused.refusal {
            return TrashText.describe(refusal) + " Nothing was deleted."
        }
        return "Emptied: \(TrashText.items(outcome.deletedCount)) deleted permanently, "
            + "\(ByteCount(outcome.freedBytes).formatted) released."
    }
}

/// The disk's used and available space as a small ring, with the share used in its center.
/// The used part turns ochre once less than the notification threshold is available.
private struct MiniRing: View {
    let space: VolumeSpace
    let isLow: Bool

    var body: some View {
        let available = min(space.availableIncludingPurgeable, space.total)
        let used = space.total - available
        let share = space.total > 0 ? PerformanceText.percent(Double(used) / Double(space.total)) : nil
        DiskRingView(
            segments: [
                RingSegment(id: "used", value: Double(used), color: isLow ? Palette.ochre : Palette.lagoon, label: "Used"),
                RingSegment(id: "available", value: Double(available), color: Palette.moss, label: "Available"),
            ],
            lineWidth: 7
        ) {
            Text(share ?? "")
                .font(.caption2.weight(.medium))
                .monospacedDigit()
        }
        .frame(width: 58, height: 58)
        // One element for VoiceOver: the ring's parts say nothing the figures beside it don't.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Disk use")
        .accessibilityValue(share.map { "\($0) used, \(ByteCount(available).formatted) available" } ?? "Unknown")
    }
}

/// The space available over the kept readings, up to 7 days, as a line without axes.
private struct Sparkline: View {
    let samples: [StorageSample]
    let summary: String?

    var body: some View {
        Chart(samples, id: \.observedAt) { sample in
            AreaMark(x: .value("Time", sample.observedAt), y: .value("Available", Double(sample.space.availableIncludingPurgeable)))
                .foregroundStyle(Palette.lagoon.opacity(0.18))
            LineMark(x: .value("Time", sample.observedAt), y: .value("Available", Double(sample.space.availableIncludingPurgeable)))
                .foregroundStyle(Palette.lagoon)
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartYScale(domain: .automatic(includesZero: false))
        .frame(height: 30)
        .accessibilityElement()
        .accessibilityLabel(
            samples.first.map { "Space available since \($0.observedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute()))" }
                ?? "Space available")
        .accessibilityValue(summary ?? "")
    }
}

/// CPU, memory pressure, network and battery, read every two seconds while the panel is open.
/// A Mac without a battery shows no battery card.
private struct LiveCards: View {
    let model: PerformanceModel

    var body: some View {
        let snapshot = model.snapshot
        LazyVGrid(columns: [GridItem(.flexible(), spacing: Spacing.s), GridItem(.flexible())], spacing: Spacing.s) {
            card("CPU", symbol: "cpu", tint: Palette.lagoon, value: snapshot?.cpuUsage.map(PerformanceText.percent) ?? pendingRate)
            card(
                "Memory", symbol: "memorychip", tint: snapshot?.memory?.pressure?.tint ?? Palette.lagoon,
                value: snapshot?.memory?.pressure?.title ?? missing, detail: "pressure")
            card(
                "Network", symbol: "network", tint: Palette.iris,
                value: snapshot?.network.map { "↓ " + PerformanceText.rate($0.receivedBytesPerSecond) } ?? pendingRate,
                detail: snapshot?.network.map { "↑ " + PerformanceText.rate($0.sentBytesPerSecond) })
            if let battery = snapshot?.battery {
                card(
                    "Battery", symbol: battery.symbol, tint: Palette.ochre, value: PerformanceText.percent(battery.charge),
                    detail: battery.isCharging ? "charging" : battery.isOnACPower ? "on power" : "on battery")
            }
        }
    }

    /// A value macOS hasn't given: still measuring before the first reading, unavailable after.
    private var missing: String { model.snapshot == nil ? "Measuring…" : "Unavailable" }
    /// CPU use and network rates need two readings since the panel opened.
    private var pendingRate: String { model.history.count < 2 ? "Measuring…" : "Unavailable" }

    private func card(_ title: String, symbol: String, tint: Color, value: String, detail: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(title, systemImage: symbol).font(.caption.weight(.medium)).foregroundStyle(tint)
            Text(value).font(.callout.weight(.semibold)).monospacedDigit().lineLimit(1)
            if let detail {
                Text(detail).font(.caption2).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Spacing.s)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}

/// Reports whether the window that shows a view is on screen. The menu bar's panel stays in
/// memory between openings, so its views can't rely on appearing and disappearing.
private struct PanelVisibilityReader: NSViewRepresentable {
    let changed: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> NSView { VisibilityView(changed: changed) }

    func updateNSView(_ view: NSView, context: Context) {}

    private final class VisibilityView: NSView {
        let changed: @MainActor (Bool) -> Void
        private var observer: (any NSObjectProtocol)?

        init(changed: @escaping @MainActor (Bool) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { return nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            if let window {
                observer = NotificationCenter.default.addObserver(
                    forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.report() }
                }
            }
            report()
        }

        private func report() {
            let visible = window.map { $0.isVisible && $0.occlusionState.contains(.visible) } ?? false
            // Not while SwiftUI is updating the view that holds this one.
            DispatchQueue.main.async { [changed] in changed(visible) }
        }
    }
}

/// A problem in the storage monitor, in words and with a symbol, never by color alone.
private struct ProblemLabel: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(.caption)
            .foregroundStyle(Palette.ochre)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Raker without its window, in the menu bar only.
@MainActor
enum MenuBarMode {
    /// After the storage monitor is turned off: Raker shows in the Dock again, or quits when
    /// no window is open, so it never keeps running with nothing on screen.
    static func monitorTurnedOff() {
        if NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) {
            NSApp.setActivationPolicy(.regular)
        } else {
            NSApp.terminate(nil)
        }
    }
}
