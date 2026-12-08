import AppKit
import Charts
import DesignSystem
import RakerFoundation
import RakerModel
import SwiftUI

struct PerformanceView: View {
    let model: PerformanceModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.xl) {
                HStack(alignment: .top) {
                    PanelHeading(title: "Your Mac, right now", symbol: "waveform.path.ecg",
                                 detail: "Live readings from macOS. Updated every two seconds.", tint: Palette.lagoon)
                    Label(model.isMonitoring ? "Live" : "Paused",
                          systemImage: model.isMonitoring ? "circle.fill" : "pause.circle")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(model.isMonitoring ? Palette.moss : Palette.ochre)
                        .fixedSize()
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: Spacing.l)], spacing: Spacing.l) {
                    cpuCard
                    memoryCard
                    networkCard
                    diskCard
                    // Desktop Macs have no battery, so there's nothing to show for one.
                    if let battery = model.snapshot?.battery {
                        batteryCard(battery)
                    }
                }
                processes
                Text("Readings are taken while this view is on screen, even when you’re using another app, and stop when you leave it, minimize the window or hide Raker. Nothing is saved. macOS manages memory automatically; memory pressure is a better guide than how much RAM is free.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Spacing.xl)
            .frame(maxWidth: 1080)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Monitor")
        .task(id: scenePhase) {
            // A minimized or hidden window's scene isn't active. Another app being frontmost
            // doesn't change a visible window's phase, so the readings keep coming then.
            guard scenePhase == .active else { return }
            await model.watch()
        }
    }

    private var cpuCard: some View {
        metricCard("CPU", symbol: "cpu", tint: Palette.lagoon) {
            metric(model.snapshot?.cpuUsage.map(percent) ?? pendingRate)
            Text("of total processor capacity").foregroundStyle(.secondary)
            historyChart(\.cpuUsage, tint: Palette.lagoon, label: "CPU usage")
            Text("Averaged across all \(ProcessInfo.processInfo.activeProcessorCount) active cores.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var memoryCard: some View {
        metricCard("Memory", symbol: "memorychip", tint: pressureTint) {
            let memory = model.snapshot?.memory
            metric(memory.map { ByteCount($0.used).memoryFormatted } ?? missing)
            Text(memory.map { "of \(ByteCount($0.total).memoryFormatted) physical memory" }
                 ?? (model.snapshot == nil ? "Reading memory use…" : "macOS couldn’t read memory usage."))
                .foregroundStyle(.secondary)
            historyChart(\.memoryFraction, tint: pressureTint, label: "Memory usage")
            LabeledContent("Memory pressure") {
                Text(pressureTitle).foregroundStyle(pressureTint).fontWeight(.medium)
            }
            LabeledContent("Compressed", value: memoryBytes(memory?.compressed))
            LabeledContent("Swap used", value: memoryBytes(memory?.swapUsed))
        }
    }

    private var networkCard: some View {
        metricCard("Network", symbol: "network", tint: Palette.iris) {
            let network = model.snapshot?.network
            metric(network.map { rate($0.receivedBytesPerSecond) } ?? pendingRate)
            Text("receiving").foregroundStyle(.secondary)
            Divider().padding(.vertical, Spacing.s)
            LabeledContent("Sending", value: network.map { rate($0.sentBytesPerSecond) } ?? pendingRate)
            Text("Combined Wi-Fi and Ethernet traffic. Includes local transfers; excludes loopback and VPN tunnel counters.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var diskCard: some View {
        metricCard("Startup disk", symbol: "internaldrive", tint: Palette.moss) {
            let volume = model.volume
            metric(bytes(volume?.availableIncludingPurgeable))
            Text("available, including purgeable space").foregroundStyle(.secondary)
            if let volume {
                SizeBar(fraction: volume.total > 0 ? Double(volume.used) / Double(volume.total) : 0, tint: Palette.moss)
                    .padding(.vertical, Spacing.s)
                LabeledContent("Capacity", value: bytes(volume.total))
                LabeledContent("Free now", value: bytes(volume.free))
            }
            Text("Available space can include data macOS can remove on demand.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func batteryCard(_ battery: BatteryStatus) -> some View {
        metricCard("Battery", symbol: battery.symbol, tint: Palette.ochre) {
            metric(percent(battery.charge))
            Text(battery.isCharging ? "Charging" : battery.isOnACPower ? "Connected to power" : "On battery power")
                .foregroundStyle(.secondary)
            SizeBar(fraction: battery.charge, tint: Palette.ochre).padding(.vertical, Spacing.s)
            LabeledContent("Cycle count", value: battery.cycleCount.map { $0.formatted() } ?? "Unavailable")
            LabeledContent("Maximum capacity", value: battery.maximumCapacity.map(percent) ?? "Unavailable")
            LabeledContent("Condition") {
                switch battery.condition {
                case .normal: Text("Normal")
                case .serviceRecommended: Text("Service recommended").foregroundStyle(Palette.ochre).fontWeight(.medium)
                case nil: Text("Unavailable")
                }
            }
            Text("Charge, power source and health reported by macOS, as in System Information.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var processes: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack {
                PanelHeading(title: "Largest memory consumers", symbol: "square.stack.3d.up",
                             detail: "Up to eight readable processes, ranked by physical footprint.", tint: Palette.iris)
                Button("Activity Monitor", systemImage: "arrow.up.forward.app") {
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") {
                        NSWorkspace.shared.openApplication(at: url, configuration: .init())
                    }
                }
                .fixedSize()
            }
            if let snapshot = model.snapshot, !snapshot.processes.isEmpty {
                ForEach(snapshot.processes) { process in
                    HStack(spacing: Spacing.m) {
                        Image(nsImage: model.icons.icon(for: process.id))
                            .resizable()
                            .frame(width: 18, height: 18)
                            .accessibilityHidden(true)
                        Text(process.name).lineLimit(1).truncationMode(.middle)
                        Text("PID \(process.id.formatted(.number.grouping(.never)))")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Spacer()
                        Text(ByteCount(process.bytes).memoryFormatted)
                            .monospacedDigit()
                            .contentTransition(.numericText(value: Double(process.bytes)))
                            .fontWeight(.medium)
                    }
                    .padding(.vertical, Spacing.xs)
                    .accessibilityElement(children: .combine)
                }
                Text("Helpers appear separately. Processes macOS restricts are omitted; these values do not add up to total memory used.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(model.snapshot == nil ? "Reading processes…" : "macOS did not provide any process readings.")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(Spacing.l)
        .surfaceCard()
    }

    private func metricCard<Content: View>(_ title: String, symbol: String, tint: Color,
                                          @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Label(title, systemImage: symbol).font(.headline).foregroundStyle(tint)
                .accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(Spacing.l)
        .surfaceCard()
    }

    private func metric(_ value: String) -> some View {
        Text(value).font(.rakerMetric).monospacedDigit()
    }

    private func historyChart(_ keyPath: KeyPath<PerformanceSnapshot, Double?>, tint: Color, label: String) -> some View {
        Chart {
            ForEach(Array(model.history.enumerated()), id: \.offset) { index, sample in
                if let value = sample[keyPath: keyPath] {
                    LineMark(x: .value("Sample", index), y: .value(label, value * 100))
                        .foregroundStyle(tint)
                }
            }
        }
        .chartXScale(domain: 0...59)
        .chartYScale(domain: 0...100)
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(values: [0, 50, 100]) { _ in AxisGridLine(); AxisValueLabel() }
        }
        .frame(height: 70)
        .padding(.vertical, Spacing.s)
        .accessibilityLabel("\(label), recent history, zero to one hundred percent")
        .accessibilityValue(model.snapshot.flatMap { $0[keyPath: keyPath] }.map(percent) ?? "Waiting for a reading")
    }

    private var pressureTitle: String { model.snapshot?.memory?.pressure?.title ?? missing }
    private var pressureTint: Color { model.snapshot?.memory?.pressure?.tint ?? Palette.lagoon }

    /// A value macOS hasn't given: still measuring before the first reading, unavailable after.
    private var missing: String { model.snapshot == nil ? "Measuring…" : "Unavailable" }
    /// Rates need two readings from the current run of the loop.
    private var pendingRate: String { model.history.count < 2 ? "Measuring…" : "Unavailable" }

    private func percent(_ value: Double) -> String { PerformanceText.percent(value) }
    private func bytes(_ value: UInt64?) -> String { value.map { ByteCount($0).formatted } ?? missing }
    /// Memory in binary units, so the numbers match Activity Monitor's.
    private func memoryBytes(_ value: UInt64?) -> String { value.map { ByteCount($0).memoryFormatted } ?? missing }
    private func rate(_ value: Double) -> String { PerformanceText.rate(value) }
}

/// How the Monitor and the menu bar's cards write readings.
enum PerformanceText {
    static func percent(_ value: Double) -> String { value.formatted(.percent.precision(.fractionLength(0))) }
    static func rate(_ value: Double) -> String { "\(ByteCount(UInt64(max(0, value))).formatted)/s" }
}

extension BatteryStatus {
    /// The battery symbol for the charge, with a bolt while charging.
    var symbol: String {
        if isCharging { return "battery.100percent.bolt" }
        switch charge {
        case ..<0.13: return "battery.0percent"
        case ..<0.38: return "battery.25percent"
        case ..<0.63: return "battery.50percent"
        case ..<0.88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }
}

extension MemoryUsage.Pressure {
    var title: String {
        switch self {
        case .normal: "Normal"
        case .warning: "Elevated"
        case .critical: "High"
        }
    }

    var tint: Color {
        switch self {
        case .normal: Palette.moss
        case .warning: Palette.ochre
        case .critical: Color(nsColor: .systemRed)
        }
    }
}

private extension PerformanceSnapshot {
    var memoryFraction: Double? {
        guard let memory, memory.total > 0 else { return nil }
        return Double(memory.used) / Double(memory.total)
    }
}
