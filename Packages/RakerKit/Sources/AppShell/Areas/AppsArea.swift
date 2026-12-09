import DesignSystem
import SwiftUI

extension AppModel.Section {
    /// The apps on the Mac, to uninstall or reset.
    public static let applications = Self(rawValue: "applications")
    /// What removed apps left behind.
    public static let leftovers = Self(rawValue: "leftovers")
}

extension SidebarArea {
    /// Apps: the apps on the Mac and what removed ones left behind.
    static let apps = SidebarArea(heading: "Apps", screens: [
        SectionScreen(
            section: .applications, title: "Applications", symbol: "square.grid.2x2", tint: Palette.iris,
            stagesItems: true,
            content: { AnyView(AppsView(model: $0)) }),
        SectionScreen(
            section: .leftovers, title: "Leftovers", symbol: "app.dashed", tint: Palette.ochre,
            stagesItems: true,
            content: { AnyView(LeftoversView(model: $0)) }),
    ], traySources: [.apps: "Applications", .leftovers: "Leftovers"])
}
