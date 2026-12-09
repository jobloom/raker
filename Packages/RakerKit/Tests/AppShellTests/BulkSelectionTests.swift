import FileSystemKit
import Foundation
import Persistence
import RakerModel
import Testing
@testable import AppShell

private struct TimedOut: Error {}

private struct SyncedFiles: CloudFileChecking {
    let paths: Set<String>
    func status(of path: String) -> CloudStatus { paths.contains(path) ? .synced : .local }
}

@MainActor
private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw TimedOut() }
        try await Task.sleep(for: .milliseconds(20))
    }
}

/// A finding in Downloads, made up: nothing on disk.
private func download(_ name: String, kind: String, bytes: UInt64 = 1_000, opened: Date? = nil, changed: Date = Date(),
                      constraints: [Constraint] = []) -> Finding {
    let path = "/Users/alex/Downloads/" + name
    let identity = FileIdentity(device: 1, inode: UInt64(abs(name.hashValue % 100_000)), size: bytes,
                                modificationTime: Int64(changed.timeIntervalSince1970 * 1_000_000_000))
    return Finding(
        id: "downloads:" + path, subject: .file(FileRef(path: path, identity: identity)),
        category: CategoryID(rawValue: "downloads." + kind), safety: .review,
        size: SizeEstimate(logical: bytes, allocated: bytes, reclaimable: bytes),
        evidence: opened.map { [.lastOpened($0)] } ?? [], explanation: "Test item", constraints: constraints
    )
}

@Suite("Bulk selection")
struct BulkSelectionTests {
    let now = Date()
    var daysAgo: (Double) -> Date { { now.addingTimeInterval(-$0 * 86_400) } }

    @Test("Chooses by kind and age, and inverts, never taking synced items, app data or kept copies")
    func helpers() {
        let old = download("old.zip", kind: "archives", bytes: 5_000, opened: daysAgo(800))
        let recent = download("recent.zip", kind: "archives", bytes: 4_000, opened: daysAgo(10))
        // Never opened as far as macOS knows: its last change counts.
        let untouched = download("untouched.zip", kind: "archives", bytes: 3_000, changed: daysAgo(1_200))
        let synced = download("synced.zip", kind: "archives", opened: daysAgo(900), constraints: [.synced(provider: "cloud")])
        let appData = download("Library.zip", kind: "archives", opened: daysAgo(900),
                               constraints: [.managedByApp(name: "Example", bundleIDs: ["com.example"])])
        let kept = download("kept.zip", kind: "archives", opened: daysAgo(900))
        let installer = download("tool.dmg", kind: "installers", bytes: 9_000, opened: daysAgo(400))
        let all = [old, recent, untouched, synced, appData, kept, installer]
        let keptCopies: Set<String> = [kept.path]

        #expect(BulkSelection.lastUsed(untouched) < daysAgo(1_000))
        #expect(BulkSelection.isUnused(old, forDays: 365, now: now))
        #expect(!BulkSelection.isUnused(recent, forDays: 365, now: now))
        for finding in [synced, appData, kept] {
            #expect(!BulkSelection.isSelectable(finding, keptCopies: keptCopies))
        }

        // Archives not opened for a year: the old and the untouched one, adding to what's chosen.
        let archives = all.filter { $0.category.rawValue == "downloads.archives" }
        let chosen = BulkSelection.adding(archives, where: { BulkSelection.isUnused($0, forDays: 365, now: now) },
                                          to: [installer.id], keptCopies: keptCopies)
        #expect(chosen == [installer.id, old.id, untouched.id])

        // Inverting flips what may be chosen in bulk; app data the person staged stays staged.
        let inverted = BulkSelection.inverting(chosen.union([appData.id]), in: all, keptCopies: keptCopies)
        #expect(inverted == [recent.id, appData.id])
        #expect(BulkSelection.inverting(inverted, in: all, keptCopies: keptCopies) == chosen.union([appData.id]))

        // Clearing a group leaves what a bulk choice may not take.
        #expect(BulkSelection.removing(archives, from: [old.id, appData.id, installer.id], keptCopies: keptCopies)
            == [appData.id, installer.id])

        // Groups by kind, the largest first, with app data on its own.
        let groups = BulkSelection.groups(all, by: downloadsKind(of:))
        #expect(groups.map(\.id) == ["archives", "installers", "managed"])
        #expect(groups.first?.findings.map(\.id).prefix(3) == [old.id, recent.id, untouched.id])
        #expect(groups.first?.title == "Archives")
    }
}

@Suite("Bulk selection in the app model", .serialized)
@MainActor
struct BulkSelectionModelTests {
    @Test("Large & Old groups by kind; choosing, inverting and dropping leave kept copies and synced files alone")
    func largeAndOld() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-bulk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let folder = try FileStatus.resolvedPath(base.path)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        func write(_ name: String, _ bytes: Int, byte: UInt8 = 0x42, daysOld: Double = 0) throws {
            let path = folder + "/" + name
            try Data(repeating: byte, count: bytes).write(to: URL(fileURLWithPath: path))
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-daysOld * 86_400)],
                                                  ofItemAtPath: path)
        }
        try write("old.zip", 300_000, byte: 1, daysOld: 500)
        try write("new.zip", 250_000, byte: 2)
        try write("synced.zip", 200_000, byte: 3, daysOld: 500)
        try write("clip.mov", 400_000, byte: 4, daysOld: 500)
        try write("clip copy.mov", 400_000, byte: 4, daysOld: 500)
        let model = AppModel(database: try AppDatabase.inMemory(), cloudFiles: SyncedFiles(paths: [folder + "/synced.zip"]))
        model.scope = .folder(URL(fileURLWithPath: folder))
        model.largeCriteria = .init(minimumSize: 1)
        model.startScan()
        try await waitUntil { model.phase == .finished }
        try await waitUntil { model.largePhase == .finished && model.largeFindings.count == 5 }
        model.findDuplicates()
        try await waitUntil { model.duplicatesPhase == .finished }
        let set = try #require(model.duplicateSets.first)
        #expect(model.keeper(of: set).path == folder + "/clip.mov")
        func id(_ name: String) -> String { "large:" + folder + "/" + name }

        let groups = model.findingGroups(for: .largeAndOld)
        #expect(groups.map(\.id) == ["video", "archives"])
        #expect(groups.last?.findings.map(\.id) == [id("old.zip"), id("new.zip"), id("synced.zip")])

        // Archives not opened for a year: not the new one, and never the synced one.
        model.selectFindings(in: .largeAndOld, group: "archives", notOpenedForDays: 365)
        #expect(model.largeSelection == [id("old.zip")])
        #expect(model.tray.items.map(\.id) == [id("old.zip")])

        // Inverting takes the rest, except the synced file and the copy of the video that stays.
        model.invertSelection(in: .largeAndOld)
        #expect(model.largeSelection == [id("new.zip"), id("clip copy.mov")])

        // A whole kind at once, and off again.
        let video = try #require(model.findingGroups(for: .largeAndOld).first)
        model.setGroup(video, selected: false, in: .largeAndOld)
        #expect(model.largeSelection == [id("new.zip")])
        model.selectFindings(in: .largeAndOld)
        #expect(model.largeSelection == [id("old.zip"), id("new.zip"), id("clip copy.mov")])

        // Dropping a row on the Tray stages it as checking it would; other text stages nothing.
        model.largeSelection = []
        let old = try #require(model.largeFindings.first { $0.id == id("old.zip") })
        let synced = try #require(model.largeFindings.first { $0.id == id("synced.zip") })
        #expect(model.stageDropped([AppModel.dragPayload(for: old)]))
        #expect(model.largeSelection == [id("old.zip")])
        #expect(!model.stageDropped([AppModel.dragPayload(for: synced)]))
        #expect(!model.largeSelection.contains(id("synced.zip")))
        #expect(!model.stageDropped([id("new.zip"), "raker-item:large:/nowhere"]))
        #expect(model.largeSelection == [id("old.zip")])
    }
}
