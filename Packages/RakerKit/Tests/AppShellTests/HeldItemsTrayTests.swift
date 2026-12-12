import FileSystemKit
import Foundation
import Persistence
import RakerModel
import SpaceIndex
import Testing
@testable import AppShell

private struct TimedOut: Error {}

@MainActor
private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw TimedOut() }
        try await Task.sleep(for: .milliseconds(20))
    }
}

/// A scanned folder of projects: one folder holds a file the person will exclude, another an
/// original they'll lock deep inside, and a third nothing they keep. Nothing here is ever cleaned:
/// the Tray is checked, and the cleanup's own checks are tested on the executor.
@MainActor
private struct Projects {
    let folder: String
    let database: AppDatabase
    let model: AppModel

    init() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-held-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        folder = try FileStatus.resolvedPath(base.path)
        for relative in ["site/.env", "site/index.html", "scans/2019/receipt.pdf", "scans/2019/notes.txt", "plain/a.bin"] {
            let path = folder + "/" + relative
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data(repeating: 0x21, count: 50_000).write(to: URL(fileURLWithPath: path))
        }
        database = try AppDatabase.inMemory()
        model = AppModel(database: database)
        model.scope = .folder(URL(fileURLWithPath: folder))
        model.startScan()
        let model = model
        try await waitUntil { model.phase == .finished }
        model.selection = .largest
    }

    var excluded: String { folder + "/site/.env" }
    var locked: String { folder + "/scans/2019/receipt.pdf" }

    func index(_ relative: String) throws -> SizeTree.Index {
        try #require(model.report?.tree.index(ofPath: folder + "/" + relative))
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: folder)
    }
}

/// The Tray, every list's way into a cleanup: it never takes a folder holding what the person
/// keeps, lets one go when they keep something in it later, and says why it refuses.
@Suite("The Tray and folders holding what the person keeps", .serialized)
@MainActor
struct HeldItemsTrayTests {
    @Test("A folder holding an excluded file or a locked original never goes in the Tray, and the inspector says why")
    func refused() async throws {
        let projects = try await Projects()
        defer { projects.remove() }
        let model = projects.model
        model.addUserRule(.exclude, for: projects.excluded)
        model.addUserRule(.lockOriginal, for: projects.locked)

        model.setStaged([try projects.index("site"), try projects.index("scans"), try projects.index("plain")], true)
        #expect(model.tray.items.map(\.finding.path) == [projects.folder + "/plain"])

        // Add to Tray and the inspector say why.
        model.largestSelection = [try projects.index("site")]
        let site = try #require(model.inspectedFinding)
        #expect(!model.canStageFromExplorer(site))
        #expect(model.stagingRefusal(for: site) == "It holds “.env”, which you excluded")
        model.toggleStaged(site)
        #expect(model.tray.count == 1)
        model.largestSelection = [try projects.index("scans")]
        let scans = try #require(model.inspectedFinding)
        #expect(model.stagingRefusal(for: scans) == "It holds “receipt.pdf”, a locked original")
        // Dropping it on the Tray, from Space Lens or its list, is refused the same way.
        #expect(!model.stageDropped(["raker-item:largest:" + projects.folder + "/site"]))
        #expect(model.tray.count == 1)
        // What's beside the kept items can still go.
        model.largestSelection = [try projects.index("site/index.html")]
        let page = try #require(model.inspectedFinding)
        #expect(model.stagingRefusal(for: page) == nil)
        model.toggleStaged(page)
        #expect(model.tray.count == 2)
    }

    @Test("Excluding or locking something inside a staged folder takes the folder out of the Tray")
    func ruleAddedAfterStaging() async throws {
        let projects = try await Projects()
        defer { projects.remove() }
        let model = projects.model
        model.setStaged([try projects.index("site"), try projects.index("scans")], true)
        #expect(model.tray.count == 2)

        model.addUserRule(.exclude, for: projects.excluded)
        #expect(model.tray.items.map(\.finding.path) == [projects.folder + "/scans"])
        model.addUserRule(.lockOriginal, for: projects.locked)
        #expect(model.tray.isEmpty)
    }

    @Test("A rule added from elsewhere, such as raker exclude, takes the folder out at the next launch")
    func ruleAddedElsewhere() async throws {
        let projects = try await Projects()
        defer { projects.remove() }
        projects.model.setStaged([try projects.index("site"), try projects.index("plain")], true)
        #expect(projects.model.tray.count == 2)

        // Written straight to the database, as the command line does while the app isn't looking.
        try projects.database.userRules.add(UserRule(path: projects.excluded, kind: .exclude))
        let relaunched = AppModel(database: projects.database)
        #expect(relaunched.tray.count == 2)
        try await waitUntil { relaunched.tray.count == 1 }
        #expect(relaunched.tray.items.map(\.finding.path) == [projects.folder + "/plain"])
    }
}
