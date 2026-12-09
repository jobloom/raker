import DesignSystem
import SwiftUI

extension AppModel.Section {
    /// Caches, temporary files and logs, found by the rule pack.
    public static let cleanup = Self(rawValue: "cleanup")
}

extension SidebarArea {
    /// Clean: what Raker's rules find to remove.
    static let clean = SidebarArea(heading: "Clean", screens: [
        SectionScreen(
            section: .cleanup, title: "Caches & Temporary Files", symbol: "sparkles", tint: Palette.moss,
            stagesItems: true,
            content: { AnyView(CleanupView(model: $0)) },
            hasInspector: { $0.hasResults($0.cleanupPhase) && $0.cleanupReport?.groups.isEmpty == false },
            inspectedFinding: { app in
                app.inspectedIDs[.cleanup].flatMap { id in app.cleanupReport?.findings.first { $0.id == id } }
            },
            toggleStaged: { app, finding in app.cleanupSelection.formSymmetricDifference([finding.id]) }),
    ], traySources: [.cleanup: "Caches & Temporary Files"])
}
