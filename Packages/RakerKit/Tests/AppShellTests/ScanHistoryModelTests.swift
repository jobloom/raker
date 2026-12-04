import Foundation
import Persistence
import RakerModel
import ScanEngine
import Testing

@testable import AppShell

@Suite("Saved scans in the app", .serialized)
@MainActor
struct ScanHistoryModelTests {
    @Test("Saving/comparing history leaves the live scan and source files intact")
    func appFlow() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "raker-growth-app-" + UUID().uuidString)
        let source = directory.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = source.appendingPathComponent("data.bin")
        try Data(repeating: 1, count: 50_000).write(to: file)
        let database = try AppDatabase.inMemory()
        let store = database.snapshots(directory: directory.appendingPathComponent("snapshots"))
        let app = AppModel(database: database, snapshotStore: store)
        app.scope = .folder(source)
        app.startScan()
        for _ in 0..<200 where app.phase == .scanning { try await Task.sleep(for: .milliseconds(10)) }
        let live = try #require(app.report)
        app.scanHistory.minimumBytes = 1
        await app.scanHistory.save(live)
        #expect(app.scanHistory.summaries.count == 1)
        try Data(repeating: 2, count: 90_000).write(to: file)
        let second = try await ScanEngine().scan(ScanScope(path: source.path))
        await app.scanHistory.save(second)
        await app.scanHistory.compare()
        #expect(app.scanHistory.problem == nil)
        #expect(app.scanHistory.comparison != nil)
        let chosen = app.scanHistory.olderID
        app.scanHistory.olderID = nil
        #expect(app.scanHistory.comparison == nil)
        app.scanHistory.olderID = chosen
        #expect(app.report?.tree.count == live.tree.count)
        #expect(app.report?.tree.size(of: live.tree.root) == live.tree.size(of: live.tree.root))
        #expect(app.tray.isEmpty)
        let id = try #require(app.scanHistory.newerID)
        await app.scanHistory.remove(id)
        #expect(app.scanHistory.summaries.count == 1)
        #expect(try Data(contentsOf: file) == Data(repeating: 2, count: 90_000))
    }

    @Test("A saved baseline keeps the observation time, not the later save time")
    func observationTime() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "raker-observation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let report = try await ScanEngine().scan(ScanScope(path: directory.path))
        let observed = Date(timeIntervalSince1970: 500)
        let oldReport = ScanReport(
            scope: report.scope, tree: report.tree, duration: report.duration, completed: true, finishedAt: observed,
            volumeID: report.volumeID)
        let snapshot = try SnapshotCapture.make(oldReport)
        #expect(snapshot.summary.capturedAt == observed)
        #expect(snapshot.summary.volumeID == report.volumeID)
        let unidentified = ScanReport(
            scope: report.scope, tree: report.tree, duration: report.duration, completed: true)
        // A currently accessible disk must not supply an identity missing from an older observation.
        #expect(try SnapshotCapture.make(unidentified).summary.volumeID == nil)
    }

    @Test("A missing local database is reported and does not pretend to save")
    func missingDatabase() async {
        let model = ScanHistoryModel(store: nil)
        await model.refresh()
        #expect(!model.isAvailable && model.problem != nil)
        #expect(model.summaries.isEmpty)
    }
}
