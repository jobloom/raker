import DesignSystem
import SwiftUI

extension AppModel.Section {
    /// The system monitor: CPU, memory, network, disk and battery readings.
    public static let performance = Self(rawValue: "performance")
}

extension SidebarArea {
    /// System: the Mac itself.
    static let system = SidebarArea(heading: "System", screens: [
        SectionScreen(
            section: .performance, title: "Monitor", symbol: "waveform.path.ecg", tint: Palette.lagoon,
            content: { AnyView(PerformanceView(model: $0.performance)) }),
    ])
}
