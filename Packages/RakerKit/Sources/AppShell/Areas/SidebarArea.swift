import DesignSystem
import RakerModel
import SwiftUI

extension AppModel {
    /// A section of the sidebar, such as Largest Items. Each area's file declares its sections
    /// as static members, beside the screens they show (`SidebarArea`), so a new section never
    /// changes this type or the shell.
    public struct Section: RawRepresentable, Hashable, Identifiable, CaseIterable, Sendable {
        public let rawValue: String

        public init(rawValue: String) {
            self.rawValue = rawValue
        }

        public var id: Self { self }

        /// Every section, top to bottom.
        public static var allCases: [Section] { Sidebar.sections }
    }
}

extension AppModel.Section {
    /// What the section shows and how, as its area declares it.
    var screen: SectionScreen { Sidebar.screen(for: self) }
    var title: String { screen.title }
    var symbol: String { screen.symbol }
    var tint: Color { screen.tint }
}

/// One group of the sidebar: the Overview at the top, then the Explore, Clean, Apps, System and
/// History areas, each declared in a file of its own in this folder. An area's file holds all
/// of it, so a new screen, Tray source or kind of evidence is added there alone, and the
/// shared files (`AppModel.swift`, `RakerScenes.swift`, `TrayView.swift`, `InspectorView.swift`,
/// `RakerModel`'s `Tray.swift` and `Findings.swift`) stay as they are.
struct SidebarArea: Sendable {
    /// The heading over the area's sections; nil for the Overview, which has none.
    let heading: String?
    /// The area's sections, top to bottom, each with its screen.
    let screens: [SectionScreen]
    /// The Tray sources the area's lists stage from, with the name Tray rows show for each.
    var traySources: [TrayItem.Source: String] = [:]
    /// What the inspector shows for each kind of evidence the area adds, by the kind's name.
    var evidenceLines: [String: EvidenceLine] = [:]
}

/// How the inspector shows evidence of a kind an area adds (`Evidence.custom`): a label and a
/// value made from the evidence's values, or nil to leave it out.
typealias EvidenceLine = @Sendable (_ values: [String]) -> (label: String, value: String)?

/// A section in the sidebar and the screen it shows, as its area declares it.
struct SectionScreen: Sendable {
    let section: AppModel.Section
    let title: String
    let symbol: String
    let tint: Color
    /// Whether items can be staged from the screen, so the Tray shows there even while empty.
    var stagesItems = false
    /// The screen itself.
    let content: @MainActor @Sendable (AppModel) -> AnyView
    /// The inspector beside the screen; nil for the item inspector (`InspectorView`).
    var inspector: (@MainActor @Sendable (AppModel) -> AnyView)?
    /// Whether the screen has rows to inspect now. A screen refreshing its results keeps the
    /// inspector, so the window doesn't close and reopen the column.
    var hasInspector: @MainActor @Sendable (AppModel) -> Bool = { _ in false }
    /// The item in focus, which the inspector and the Item menu act on.
    var inspectedFinding: @MainActor @Sendable (AppModel) -> Finding? = { _ in nil }
    /// Stages the item in focus, or takes it out of the Tray if it's there. Never asked for a
    /// synced item.
    var toggleStaged: @MainActor @Sendable (AppModel, Finding) -> Void = { _, _ in }
}

/// The sidebar's groups, top to bottom (architecture §11.3), and what they declare.
enum Sidebar {
    static let areas: [SidebarArea] = [.overview, .explore, .clean, .apps, .system, .history]

    /// Every section, top to bottom, each once.
    static let sections: [AppModel.Section] = {
        var seen = Set<AppModel.Section>()
        return areas.flatMap(\.screens).map(\.section).filter { seen.insert($0).inserted }
    }()

    /// Each section's screen; a section two areas declare keeps the first.
    private static let screens = Dictionary(
        areas.flatMap(\.screens).map { ($0.section, $0) }, uniquingKeysWith: { first, _ in first })

    /// The name Tray rows show for each source the areas declare.
    static let traySourceNames = Dictionary(areas.flatMap(\.traySources), uniquingKeysWith: { first, _ in first })

    private static let evidenceLines = lines(declaredBy: areas)

    static func screen(for section: AppModel.Section) -> SectionScreen {
        screens[section] ?? SectionScreen(
            section: section, title: section.rawValue, symbol: "questionmark.square.dashed", tint: Palette.accent,
            content: { _ in AnyView(EmptyView()) })
    }

    /// The inspector's line for evidence of a kind an area adds; nil when no area knows the kind.
    static func evidenceLine(kind: String, values: [String]) -> (label: String, value: String)? {
        evidenceLines[kind].flatMap { $0(values) }
    }

    /// The evidence lines `areas` declare, by kind; a kind two areas declare keeps the first.
    static func lines(declaredBy areas: [SidebarArea]) -> [String: EvidenceLine] {
        Dictionary(areas.flatMap(\.evidenceLines), uniquingKeysWith: { first, _ in first })
    }
}
