import DesignSystem
import RakerModel
import ScanEngine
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
/// of it:
///
/// - its sections, and for each one the screen, the inspector and how staging works;
/// - the Tray sources its lists stage from, and the inspector's lines for evidence it adds;
/// - its feature models: what its screens do, as `AppModel` extensions, and models of their
///   own for screens added later, made through `AppModel.featureModel(_:)`;
/// - its part in what happens across the app, through the hooks below, which do nothing
///   unless the area gives them something to do.
///
/// So a new screen, list, Tray source or kind of evidence is added in its area's file alone,
/// and the shared files (`AppModel.swift`, `RakerScenes.swift`, `TrayView.swift`,
/// `InspectorView.swift`, `RakerModel`'s `Tray.swift` and `Findings.swift`) stay as they are.
/// The command line lists its commands per area the same way (`RakerCLI/Areas`).
struct SidebarArea: Sendable {
    /// The heading over the area's sections; nil for the Overview, which has none.
    let heading: String?
    /// The area's sections, top to bottom, each with its screen.
    let screens: [SectionScreen]
    /// The Tray sources the area's lists stage from, with the name Tray rows show for each.
    var traySources: [TrayItem.Source: String] = [:]
    /// What the inspector shows for each kind of evidence the area adds, by the kind's name.
    var evidenceLines: [String: EvidenceLine] = [:]
    /// The checks of what the area's lists note about their items beyond their identity
    /// (`ItemWitness`), such as a device backup's Status.plist: cleaning checks each right before
    /// the item goes, and an item whose witness no area checks stays where it is.
    var witnesses: [ItemWitness] = []
    /// The app launched (`AppModel.live()`): start what runs from launch, such as a scheduler.
    var launched: @MainActor @Sendable (AppModel) -> Void = { _ in }
    /// A full scan from the Overview finished and is now the one shown.
    var scanFinished: @MainActor @Sendable (AppModel, ScanReport) -> Void = { _, _ in }
    /// A cleanup finished: take what it removed out of the area's lists.
    var cleaned: @MainActor @Sendable (AppModel, CleanedItems) -> Void = { _, _ in }
    /// The person's exclusions or locked originals changed, and the Tray lost what they block:
    /// take that out of the area's lists too.
    var userRulesChanged: @MainActor @Sendable (AppModel) -> Void = { _ in }
    /// A row dragged onto the Tray carries this finding ID: stage it as checking it would, if
    /// the area lists it, and say whether it did.
    var stageDropped: @MainActor @Sendable (AppModel, String) -> Bool = { _, _ in false }
    /// No window shows Raker any more, and it stays in the menu bar: let go of what only a
    /// window shows.
    var windowsClosed: @MainActor @Sendable (AppModel) -> Void = { _ in }
}

/// What a cleanup moved to the Trash or deleted, by finding ID and by path, and the sections
/// its items were staged from.
struct CleanedItems: Sendable {
    let ids: Set<String>
    let paths: Set<String>
    let sources: Set<TrayItem.Source>
}

extension CleanedItems {
    init(_ receipt: CleanupReceipt, stagedFrom sources: Set<TrayItem.Source>) {
        let removed = receipt.items.filter { item in
            if case .movedToTrash = item.outcome { return true }
            return item.outcome == .deleted
        }
        ids = Set(removed.map(\.findingID))
        paths = Set(removed.map(\.path))
        self.sources = sources
    }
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

    /// The witness checks every area declares, which cleaning runs right before each item goes.
    static let witnesses: [ItemWitness] = areas.flatMap(\.witnesses)
}
