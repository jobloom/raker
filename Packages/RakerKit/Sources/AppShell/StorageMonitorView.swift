import AppKit
import DesignSystem
import RakerFoundation
import RakerModel
import SwiftUI

struct StorageMonitorSettings: View {
    @Bindable var model: StorageMonitorModel

    var body: some View {
        Form {
            Section {
                Toggle(
                    "Show storage in the menu bar",
                    isOn: Binding(
                        get: { model.state.enabled },
                        set: {
                            model.setEnabled($0)
                            if !$0 { NSApp.setActivationPolicy(.regular) }
                        })
                )
                .disabled(!model.isAvailable || model.isRequestingPermission)
                Text(
                    "Checks the volume containing your home folder once a minute while Raker is running. Closing the main window keeps the enabled monitor running; Quit Raker stops it."
                )
                .font(.caption).foregroundStyle(.secondary)
            }
            Section("Low-space alerts") {
                Toggle(
                    "Notify when available space is low",
                    isOn: Binding(
                        get: { model.state.alertsEnabled },
                        set: { value in Task { await model.setAlertsEnabled(value) } })
                )
                .disabled(!model.isAvailable || !model.state.enabled || model.isRequestingPermission)
                Picker(
                    "Alert below", selection: Binding(get: { model.state.threshold }, set: { model.setThreshold($0) })
                ) {
                    ForEach(StorageMonitorState.thresholds, id: \.self) { bytes in
                        Text("\(bytes / StorageMonitorState.gibibyte) GiB").tag(bytes)
                    }
                }.disabled(!model.isAvailable || model.isRequestingPermission)
                Text(
                    "Uses the space macOS makes available for important usage, including purgeable data. One alert per low-space episode, at most once a day. It rearms after 1 GiB of headroom above the threshold."
                )
                .font(.caption).foregroundStyle(.secondary)
                if model.isRequestingPermission { ProgressView("Waiting for notification permission…") }
            }
            if let problem = model.problem {
                Section { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(Palette.expert) }
            }
            Section {
                Text(
                    "No folder scan or cleanup runs in the background. Up to seven days of hourly capacity observations stay in Raker's local database. Launch at login is a separate roadmap item."
                )
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

struct StorageMenuView: View {
    @Bindable var app: AppModel
    @Bindable var model: StorageMonitorModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Label("Storage", systemImage: "internaldrive").font(.headline)
            if let sample = model.latest {
                Text(sample.name).font(.subheadline)
                Text(ByteCount(sample.space.availableIncludingPurgeable).formatted + " available")
                    .font(.title2.weight(.semibold)).monospacedDigit()
                Text(
                    "\(ByteCount(sample.space.free).formatted) free · \(ByteCount(sample.space.purgeableEstimate).formatted) purgeable estimate"
                )
                .font(.caption).foregroundStyle(.secondary)
                if let first = model.state.history.first, first.date < sample.date,
                    sample.date.timeIntervalSince(first.date) >= 3600
                {
                    let old = first.space.availableIncludingPurgeable
                    let new = sample.space.availableIncludingPurgeable
                    let difference = new >= old ? new - old : old - new
                    Text(
                        "\(new >= old ? "+" : "−")\(ByteCount(difference).formatted) available since \(first.date.formatted(date: .abbreviated, time: .shortened))"
                    )
                    .font(.caption).foregroundStyle(.secondary)
                }
                Text("Updated \(sample.date.formatted(date: .abbreviated, time: .standard))")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Waiting for a volume reading…").foregroundStyle(.secondary)
            }
            if let problem = model.problem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Palette.expert)
            }
            Divider()
            HStack {
                Button("Open Raker") { showWindow() }
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await model.refresh() } }
                    .labelStyle(.iconOnly).disabled(model.isRefreshing || !model.isAvailable)
            }
            Button("Review Downloads") {
                app.selection = .downloads
                showWindow()
            }
            HStack {
                Button("Monitor Settings…") {
                    app.settingsTab = .storageMonitor
                    NSApp.setActivationPolicy(.regular)
                    openSettings()
                    NSApp.activate()
                }
                Spacer()
                Button("Quit Raker") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
        }
        .padding(Spacing.l)
        .frame(width: 350, alignment: .leading)
        .tint(Palette.accent)
        .task { await model.refresh() }
    }

    private func showWindow() {
        NSApp.setActivationPolicy(.regular)
        openWindow(id: "main")
        NSApp.activate()
    }
}
