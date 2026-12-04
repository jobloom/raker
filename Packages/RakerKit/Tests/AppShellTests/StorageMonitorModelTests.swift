import Foundation
import Persistence
import RakerModel
import SystemKit
import Testing

@testable import AppShell

private actor MonitorFixtures {
    var fails = false
    var sendFails = false
    var permission = true
    var requests = 0
    var sent = 0
    var sample = StorageObservation(
        volumeID: "11111111-2222-3333-4444-555555555555", name: "Fixture",
        space: VolumeSpace(total: 100_000_000_000, free: 1, availableIncludingPurgeable: 1_000_000_000))
    func read() throws -> StorageObservation {
        if fails { throw StorageMonitorError.invalidObservation }
        return sample
    }
    func setFailure(_ value: Bool) { fails = value }
    func setSendFailure(_ value: Bool) { sendFails = value }
    func denyPermission() { permission = false }
    func ask() -> Bool {
        requests += 1
        return permission
    }
    func send() throws {
        if sendFails { throw StorageMonitorError.notificationsDenied }
        sent += 1
    }
}

private struct MonitorNotifier: StorageNotifying {
    let fixture: MonitorFixtures
    func requestPermission() async throws -> Bool { await fixture.ask() }
    func sendLowSpace(_ sample: StorageObservation) async throws { try await fixture.send() }
}

private actor SuspendedCapacityReader {
    private var started = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var response: CheckedContinuation<StorageObservation, any Error>?
    func read() async throws -> StorageObservation {
        started = true
        for continuation in waiting { continuation.resume() }
        waiting = []
        return try await withCheckedThrowingContinuation { response = $0 }
    }
    func waitUntilReading() async {
        if started { return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func complete(_ sample: StorageObservation) {
        response?.resume(returning: sample)
        response = nil
    }
}

@Suite("Storage monitor in the app", .serialized)
@MainActor
struct StorageMonitorModelTests {
    private func make(_ fixture: MonitorFixtures, store: StorageMonitorStore) -> StorageMonitorModel {
        StorageMonitorModel(
            store: store, notifications: MonitorNotifier(fixture: fixture), interval: nil,
            reader: { try await fixture.read() })
    }

    @Test("Disabled monitoring reads nothing and never requests notification permission")
    func disabled() async throws {
        let fixture = MonitorFixtures()
        let db = try AppDatabase.inMemory()
        let model = make(fixture, store: db.storageMonitor)
        await model.refresh()
        #expect(model.latest == nil && model.state.history.isEmpty)
        #expect(await fixture.requests == 0)
        #expect(await fixture.sent == 0)
    }

    @Test("Turning the monitor off discards an in-flight reading and sends no alert")
    func disabledDuringRead() async throws {
        let fixture = MonitorFixtures()
        let reader = SuspendedCapacityReader()
        let db = try AppDatabase.inMemory()
        let model = StorageMonitorModel(
            store: db.storageMonitor, notifications: MonitorNotifier(fixture: fixture), interval: nil,
            reader: { try await reader.read() })
        model.setEnabled(true)
        await model.setAlertsEnabled(true)
        let reading = Task { await model.refresh() }
        await reader.waitUntilReading()
        model.setEnabled(false)
        await reader.complete(fixture.sample)
        await reading.value
        #expect(!model.state.enabled && model.latest == nil && model.state.history.isEmpty)
        #expect(try !db.storageMonitor.load().enabled)
        #expect(await fixture.sent == 0)
    }

    @Test("Explicit opt-in, one low-space alert, and no duplicate after reopening")
    func alertFlow() async throws {
        let fixture = MonitorFixtures()
        let db = try AppDatabase.inMemory()
        let model = make(fixture, store: db.storageMonitor)
        model.setEnabled(true)
        await model.refresh()
        #expect(model.latest != nil)
        #expect(await fixture.requests == 0)
        await model.setAlertsEnabled(true)
        await model.refresh()
        await model.refresh()
        #expect(await fixture.requests == 1)
        #expect(await fixture.sent == 1)
        let reopened = make(fixture, store: db.storageMonitor)
        await reopened.refresh()
        #expect(reopened.state.alertsEnabled)
        #expect(await fixture.sent == 1)
    }

    @Test("A read failure leaves the last reading dated and visibly reports the gap")
    func readFailure() async throws {
        let fixture = MonitorFixtures()
        let db = try AppDatabase.inMemory()
        let model = make(fixture, store: db.storageMonitor)
        model.setEnabled(true)
        await model.refresh()
        let first = model.latest
        await fixture.setFailure(true)
        await model.refresh()
        #expect(model.latest == first && model.problem != nil)
        #expect(model.state.history.count == 1)
    }

    @Test("A notification delivery error stays visible and does not consume the episode")
    func deliveryFailure() async throws {
        let fixture = MonitorFixtures()
        let db = try AppDatabase.inMemory()
        let model = make(fixture, store: db.storageMonitor)
        model.setEnabled(true)
        await model.setAlertsEnabled(true)
        await fixture.setSendFailure(true)
        await model.refresh()
        #expect(model.problem != nil && model.state.alertedVolume == nil)
        await fixture.setSendFailure(false)
        await model.refresh()
        #expect(model.problem == nil && model.state.alertedVolume != nil)
        #expect(await fixture.sent == 1)
    }

    @Test("Closing idle exploration releases the tree without changing the Tray or source")
    func releaseIdleTree() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "raker-background-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("fixture")
        let bytes = Data(repeating: 1, count: 20_000)
        try bytes.write(to: file)
        let app = AppModel(database: try AppDatabase.inMemory())
        app.scope = .folder(directory)
        app.startScan()
        for _ in 0..<200 where app.phase == .scanning { try await Task.sleep(for: .milliseconds(10)) }
        let report = try #require(app.report)
        app.selection = .largest
        let index = try #require(report.tree.children(of: report.tree.root).first)
        app.largestSelection = [index]
        let finding = try #require(app.inspectedFinding)
        app.toggleStaged(finding)
        let staged = app.tray.items.map(\.id)
        #expect(staged.count == 1)
        for _ in 0..<200 where app.phase == .scanning || app.largePhase == .scanning {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(app.phase != .scanning && app.largePhase != .scanning)
        app.releaseIdleScanDetails()
        #expect(app.report == nil && app.phase == .idle && app.largestSelection.isEmpty)
        #expect(app.tray.items.map(\.id) == staged)
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test("Denied permission leaves alerts off, without repeated prompts during polling")
    func denial() async throws {
        let fixture = MonitorFixtures()
        await fixture.denyPermission()
        let db = try AppDatabase.inMemory()
        let model = make(fixture, store: db.storageMonitor)
        model.setEnabled(true)
        await model.setAlertsEnabled(true)
        #expect(!model.state.alertsEnabled && model.problem != nil)
        await model.refresh()
        #expect(await fixture.requests == 1)
        #expect(await fixture.sent == 0)
    }
}
