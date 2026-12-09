import DesignSystem
import SwiftUI

extension AppModel.Section {
    /// Saved scans compared, to see what grew.
    public static let growth = Self(rawValue: "growth")
    /// Past cleanups, with their receipts.
    public static let history = Self(rawValue: "history")
}

extension SidebarArea {
    /// History: what changed on the disk over time, and what Raker cleaned.
    static let history = SidebarArea(heading: "History", screens: [
        SectionScreen(
            section: .growth, title: "What Grew", symbol: "chart.line.uptrend.xyaxis", tint: Palette.lagoon,
            content: { AnyView(WhatGrewView(app: $0, model: $0.savedScans)) }),
        SectionScreen(
            section: .history, title: "Receipts", symbol: "clock.arrow.circlepath", tint: Palette.lagoon,
            content: { AnyView(HistoryView(model: $0)) }),
    ])
}
