import CleanEngine
import DesignSystem
import SwiftUI

extension AppModel.Section {
    /// What System Settings counts as System Data, and what it's made of.
    public static let systemData = Self(rawValue: "systemData")
    /// The startup disk's local snapshots and purgeable space.
    public static let snapshots = Self(rawValue: "snapshots")
    /// The system monitor: CPU, memory, network, disk and battery readings.
    public static let performance = Self(rawValue: "performance")
}

extension SidebarArea {
    /// System: the Mac itself.
    static let system = SidebarArea(
        heading: "System",
        screens: [
            SectionScreen(
                section: .systemData, title: "System Data", symbol: "internaldrive", tint: Palette.iris,
                content: { AnyView(SystemDataView(app: $0, model: $0.systemData)) }),
            SectionScreen(
                section: .snapshots, title: "Snapshots", symbol: "clock.arrow.trianglehead.counterclockwise.rotate.90",
                tint: Palette.iris,
                content: { AnyView(SnapshotsView(app: $0, model: $0.localSnapshots)) }),
            SectionScreen(
                section: .performance, title: "Monitor", symbol: "waveform.path.ecg", tint: Palette.lagoon,
                content: { AnyView(PerformanceView(model: $0.performance)) }),
        ])
}

// MARK: - System's feature models

extension AppModel {
    /// The Monitor's readings, shared by its window and the menu bar's cards.
    var performance: PerformanceModel { featureModel { PerformanceModel() } }

    /// System Data explained: measured as the person when the screen first appears, and the
    /// folders only root can read measured after an administrator's password, when the person asks.
    public var systemData: SystemDataModel { featureModel { SystemDataModel() } }

    /// The startup disk's local snapshots and purgeable space, for System › Snapshots and the
    /// receipt's note about snapshots.
    public var localSnapshots: LocalSnapshotsModel { featureModel { LocalSnapshotsModel() } }
}

// MARK: - Root commands through macOS's administrator prompt

/// Runs one `raker root …` command as root, after macOS asks for an administrator's password, and
/// returns what it printed: what System Data's measuring and putting back from system folders need.
/// The app uses `AdministratorPrompt`; tests use fakes that run `RootOperations` in a folder
/// standing in for the disk.
public protocol RootCommandRunning: Sendable {
    /// The `raker` that runs, for showing the person the exact command.
    var executable: String { get }
    func runCommand(_ arguments: [String], prompt: String) -> (run: AdministratorRun, output: String)
}

extension AdministratorPrompt: RootCommandRunning {}

extension RootJob {
    /// A command line as Terminal would take it, each argument quoted only when it needs to be,
    /// for showing exactly what runs.
    static func commandLine(_ arguments: [String]) -> String {
        arguments.map { argument in
            let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:=+@%,")
            if !argument.isEmpty, argument.unicodeScalars.allSatisfy(plain.contains) { return argument }
            return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }
}
