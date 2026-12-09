import FileSystemKit
import Foundation
import Persistence
import ScanEngine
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

/// Settings kept in memory, never in the Mac's preferences.
private final class MemoryPreferences: PreferenceStore {
    private(set) var values: [String: Any] = [:]

    func object(forKey defaultName: String) -> Any? { values[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
}

/// A scanned folder and Raker's saved-scan files, in separate folders under the temporary directory.
private struct Workspace {
    let scanned: String
    let snapshots: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-autosave-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base.appendingPathComponent("folder/docs"), withIntermediateDirectories: true)
        scanned = try FileStatus.resolvedPath(base.appendingPathComponent("folder").path)
        snapshots = base.appendingPathComponent("state/Snapshots")
    }

    func write(_ name: String, bytes: Int, value: UInt8 = 1) throws {
        try Data(repeating: value, count: bytes).write(to: URL(fileURLWithPath: scanned + "/" + name))
    }

    func remove() {
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: scanned).deletingLastPathComponent())
    }
}

@Suite("Saving full scans automatically", .serialized)
@MainActor
struct AutoSaveTests {
    private func scan(_ app: AppModel, _ folder: String) async throws -> ScanReport {
        app.scope = .folder(URL(fileURLWithPath: folder))
        let previous = app.report?.finishedAt
        app.startScan()
        try await waitUntil { app.phase == .finished && app.report?.finishedAt != previous }
        return try #require(app.report)
    }

    @Test("On in the app until the person turns it off, which is kept; off for a model made otherwise")
    func setting() throws {
        let preferences = MemoryPreferences()
        let database = try AppDatabase.inMemory()
        #expect(!AppModel(database: database, preferences: preferences).savesScansAutomatically)
        let app = AppModel(database: database, preferences: preferences, savesScansByDefault: true)
        #expect(app.savesScansAutomatically)
        app.savesScansAutomatically = false
        #expect(preferences.values[AppModel.savesScansKey] as? Bool == false)
        #expect(!AppModel(database: database, preferences: preferences, savesScansByDefault: true).savesScansAutomatically)
    }

    @Test("Each full scan is saved once, and What Grew compares it when it next appears")
    func savesEachFullScanOnce() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        try workspace.write("docs/report.bin", bytes: 50_000)
        let app = AppModel(database: try AppDatabase.inMemory(), snapshotDirectory: workspace.snapshots,
                           preferences: MemoryPreferences(), savesScansByDefault: true)
        let model = app.savedScans
        model.minimumBytes = 1

        // The save is queued as the scan finishes, so waiting for the store's work waits for it.
        let first = try await scan(app, workspace.scanned)
        await model.operationsFinished()
        #expect(model.scans.count == 1 && model.isSaved(first) && model.problem == nil)
        // Saving it by hand as well adds nothing.
        await model.save(first)
        #expect(model.scans.count == 1)

        try workspace.write("docs/report.bin", bytes: 90_000, value: 2)
        let second = try await scan(app, workspace.scanned)
        await model.operationsFinished()
        #expect(model.scans.count == 2 && model.isSaved(second))
        // Away from What Grew, the newest pair is chosen, but nothing is read to compare it...
        #expect(model.folder == workspace.scanned)
        #expect(model.laterID == model.scans[0].id && model.earlierID == model.scans[1].id)
        #expect(model.comparison == nil && !model.isComparing)
        // ...until What Grew appears and lists the saved scans again.
        await model.refresh()
        await model.comparisonFinished()
        let grew = try #require(model.comparison?.grew.first { $0.relativePath == "docs/report.bin" })
        #expect(grew.isExact && grew.bytes > 0)
        // History only: nothing is staged, and the live scan is the last one.
        #expect(app.tray.isEmpty)
        #expect(app.report?.finishedAt == second.finishedAt)
    }

    @Test("While What Grew is shown, a scan saved automatically is compared at once")
    func comparesOnWhatGrew() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        try workspace.write("docs/report.bin", bytes: 50_000)
        let app = AppModel(database: try AppDatabase.inMemory(), snapshotDirectory: workspace.snapshots,
                           preferences: MemoryPreferences(), savesScansByDefault: true)
        app.savedScans.minimumBytes = 1
        app.selection = .growth
        _ = try await scan(app, workspace.scanned)
        try workspace.write("docs/report.bin", bytes: 90_000, value: 2)
        _ = try await scan(app, workspace.scanned)
        await app.savedScans.operationsFinished()
        await app.savedScans.comparisonFinished()
        #expect(app.savedScans.comparison?.grew.contains { $0.relativePath == "docs/report.bin" } == true)
    }

    @Test("Nothing is saved while the setting is off, or from a stopped scan")
    func offOrStopped() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        try workspace.write("docs/report.bin", bytes: 50_000)
        let app = AppModel(database: try AppDatabase.inMemory(), snapshotDirectory: workspace.snapshots,
                           preferences: MemoryPreferences())
        let model = app.savedScans
        _ = try await scan(app, workspace.scanned)
        await model.refresh()
        #expect(model.hasLoaded && model.scans.isEmpty)

        // On, a scan stopped before it reads everything is never saved.
        app.savesScansAutomatically = true
        app.startScan()
        app.cancelScan()
        try await waitUntil { app.phase != .scanning }
        await model.refresh()
        #expect(model.scans.isEmpty && model.problem == nil)
    }

    @Test("Without a folder for saved scans, a full scan saves nothing and leaves no problem to show")
    func unavailable() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        try workspace.write("docs/report.bin", bytes: 50_000)
        let app = AppModel(database: try AppDatabase.inMemory(), preferences: MemoryPreferences(), savesScansByDefault: true)
        _ = try await scan(app, workspace.scanned)
        await app.savedScans.operationsFinished()
        #expect(!app.savedScans.isAvailable && app.savedScans.problem == nil && app.savedScans.scans.isEmpty)
    }
}
