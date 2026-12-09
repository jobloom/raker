import DesignSystem
import SwiftUI

extension AppModel.Section {
    /// The disk ring for the folder scanned, and the scan itself.
    public static let overview = Self(rawValue: "overview")
}

extension SidebarArea {
    /// The Overview, at the top of the sidebar, without a heading. Its scan is the app's: the
    /// areas below read it, so it lives in `AppModel` itself.
    static let overview = SidebarArea(
        heading: nil,
        screens: [
            SectionScreen(
                section: .overview, title: "Overview", symbol: "gauge.with.dots.needle.33percent", tint: Palette.moss,
                content: { AnyView(OverviewView(model: $0)) }),
        ])
}
