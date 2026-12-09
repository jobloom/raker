import RakerModel
import Testing
@testable import AppShell

@Suite("Sidebar areas")
@MainActor
struct SidebarAreaTests {
    @Test("Each section is declared once, by one area, with its screen")
    func sectionsDeclaredOnce() {
        let declared = Sidebar.areas.flatMap(\.screens).map(\.section)
        #expect(declared.count == Set(declared).count)
        #expect(declared == AppModel.Section.allCases)
        for section in AppModel.Section.allCases {
            #expect(section.screen.section == section)
        }
    }

    @Test("Screens keep their names, the Tray shows where items can be staged, and Largest Items has its own inspector")
    func screens() {
        #expect(AppModel.Section.allCases.map(\.title) == [
            "Overview", "Largest Items", "Downloads & Installers", "Large & Old", "Duplicates", "Caches & Temporary Files",
            "Applications", "Leftovers", "Monitor", "What Grew", "Receipts",
        ])
        #expect(AppModel.Section.allCases.filter(\.screen.stagesItems)
            == [.downloads, .largeAndOld, .duplicates, .cleanup, .applications, .leftovers])
        #expect(AppModel.Section.allCases.filter { $0.screen.inspector != nil } == [.largest])
    }

    @Test("Each Tray source has the name its area gives it, and one area declares it")
    func traySources() {
        let declared = Sidebar.areas.flatMap(\.traySources.keys)
        #expect(declared.count == Set(declared).count)
        let sources: [TrayItem.Source] = [.cleanup, .downloads, .largeAndOld, .duplicates, .largest, .apps, .leftovers]
        #expect(sources.map(\.title) == [
            "Caches & Temporary Files", "Downloads", "Large & Old", "Duplicate", "Largest Items", "Applications", "Leftovers",
        ])
        // A source no area declares, such as one a newer Raker staged from, shows its stored name.
        #expect(TrayItem.Source("trash").title == "trash")
    }

    @Test("Evidence an area adds reads as the area says, and a kind no area knows is left out")
    func evidenceLines() {
        let homebrew = SidebarArea(heading: "Apps", screens: [], evidenceLines: [
            "homebrew.cask": { values in values.first.map { ("Homebrew", "The \($0) cask lists it") } },
        ])
        let other = SidebarArea(heading: "Clean", screens: [], evidenceLines: [
            "homebrew.cask": { _ in ("Other", "Declared second") },
        ])
        let lines = Sidebar.lines(declaredBy: [homebrew, other])
        #expect(lines["homebrew.cask"]?(["slack"])?.value == "The slack cask lists it")
        #expect(Sidebar.evidenceLine(kind: "no.such.kind", values: ["x"]) == nil)
    }
}
