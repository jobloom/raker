import Testing
@testable import AppShell

@Suite("Sidebar")
@MainActor
struct SidebarTests {
    @Test("Every section appears in the sidebar exactly once")
    func everySectionOnce() {
        let shown = SidebarGroup.all.flatMap(\.sections)
        #expect(shown.count == AppModel.Section.allCases.count)
        #expect(Set(shown) == Set(AppModel.Section.allCases))
    }

    @Test("System Data, Snapshots and the monitor sit under System, between Apps and History")
    func monitorUnderSystem() throws {
        #expect(SidebarGroup.all.map(\.heading) == [nil, "Explore", "Clean", "Apps", "System", "History"])
        let system = try #require(SidebarGroup.all.first { $0.heading == "System" })
        #expect(system.sections == [.systemData, .snapshots, .performance])
        #expect(AppModel.Section.systemData.title == "System Data")
        #expect(AppModel.Section.snapshots.title == "Snapshots")
        #expect(AppModel.Section.performance.title == "Monitor")
    }
}
