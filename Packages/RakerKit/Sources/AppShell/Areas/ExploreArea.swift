import DesignSystem
import SwiftUI

extension AppModel.Section {
    /// The scanned folder's items, largest first, as a list or as Space Lens.
    public static let largest = Self(rawValue: "largest")
    /// What's in Downloads, and what chat apps saved.
    public static let downloads = Self(rawValue: "downloads")
    /// Large files, and files not opened in a long time, in the folder scanned.
    public static let largeAndOld = Self(rawValue: "largeAndOld")
    /// Exact copies in the folder scanned, and which copy stays.
    public static let duplicates = Self(rawValue: "duplicates")
}

extension SidebarArea {
    /// Explore: what takes up space in the folder scanned, and files worth a second look.
    static let explore = SidebarArea(heading: "Explore", screens: [
        SectionScreen(
            section: .largest, title: "Largest Items", symbol: "chart.bar.doc.horizontal", tint: Palette.lagoon,
            content: { AnyView(LargestItemsView(model: $0)) },
            inspector: { AnyView(LocationInspectorView(model: $0)) },
            hasInspector: { $0.report != nil },
            inspectedFinding: { $0.explorerFinding },
            toggleStaged: { app, finding in app.toggleExplorerStaging(finding) }),
        SectionScreen(
            section: .downloads, title: "Downloads & Installers", symbol: "arrow.down.circle", tint: Palette.ochre,
            stagesItems: true,
            content: { AnyView(PersonalFilesView(model: $0, list: .downloads)) },
            hasInspector: { $0.hasResults($0.downloadsPhase) && !$0.downloadsFindings.isEmpty },
            inspectedFinding: { app in
                app.inspectedIDs[.downloads].flatMap { id in app.downloadsFindings.first { $0.id == id } }
            },
            toggleStaged: { app, finding in app.downloadsSelection.formSymmetricDifference([finding.id]) }),
        SectionScreen(
            section: .largeAndOld, title: "Large & Old", symbol: "clock.badge.exclamationmark", tint: Palette.lagoon,
            stagesItems: true,
            content: { AnyView(PersonalFilesView(model: $0, list: .largeAndOld)) },
            hasInspector: { $0.hasResults($0.largePhase) && !$0.largeFindings.isEmpty },
            inspectedFinding: { app in
                app.inspectedIDs[.largeAndOld].flatMap { id in app.largeFindings.first { $0.id == id } }
            },
            toggleStaged: { app, finding in app.largeSelection.formSymmetricDifference([finding.id]) }),
        SectionScreen(
            section: .duplicates, title: "Duplicates", symbol: "square.on.square", tint: Palette.iris,
            stagesItems: true,
            content: { AnyView(DuplicatesView(model: $0)) },
            hasInspector: { $0.hasResults($0.duplicatesPhase) && !$0.duplicateSets.isEmpty },
            inspectedFinding: { app in app.inspectedIDs[.duplicates].flatMap { app.duplicateFinding(at: $0) } },
            toggleStaged: { app, finding in app.duplicatesSelection.formSymmetricDifference([finding.path]) }),
    ], traySources: [
        .largest: "Largest Items", .downloads: "Downloads", .largeAndOld: "Large & Old", .duplicates: "Duplicate",
    ])
}

/// Explore's items in the View menu.
struct ExploreCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Button(model.largestMode == .lens ? "Show as List" : "Show Space Lens") {
                model.selection = .largest
                model.largestMode = model.largestMode == .lens ? .list : .lens
            }
            .keyboardShortcut("l", modifiers: .command)
            .disabled(model.report == nil)
        }
    }
}
