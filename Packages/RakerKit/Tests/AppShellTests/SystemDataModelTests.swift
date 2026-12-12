import CleanEngine
import Darwin
import FileSystemKit
import Foundation
import RakerModel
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

/// A stand-in disk whose /Library/Caches holds a folder the person can't read, so root has
/// something to measure.
private struct ClosedCacheDisk {
    let root: String
    var closed: String { root + "/Library/Caches/closed" }

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-sysdata-model-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try FileStatus.resolvedPath(base.path)
        for (path, bytes) in [("/Library/Caches/open/data", 40_000), ("/Library/Caches/closed/data", 40_000),
                              ("/Users/alex/Library/Caches/app/cache", 20_000)] {
            let url = URL(fileURLWithPath: root + path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 0x5A, count: bytes).write(to: url)
        }
        chmod(closed, 0)
    }

    var environment: SystemDataEnvironment {
        SystemDataEnvironment(home: "/Users/alex", rootPrefix: root,
                              volumes: StartupDisk.Volumes(diskName: "Macintosh HD", system: 1_000_000))
    }

    func remove() {
        chmod(closed, 0o755)
        try? FileManager.default.removeItem(atPath: root)
    }

    @MainActor
    func model(_ administrator: (any RootCommandRunning)?) -> SystemDataModel {
        let environment = environment
        return SystemDataModel(
            administrator: administrator, personUID: 501, environment: { environment },
            space: { VolumeSpace(total: 100_000_000, free: 90_000_000, availableIncludingPurgeable: 90_000_000) },
            snapshots: { .success([]) })
    }
}

@Suite("System Data on screen")
@MainActor
struct SystemDataModelTests {
    @Test("Measuring as the person explains System Data and lists what only root can read in full")
    func measures() async throws {
        let disk = try ClosedCacheDisk()
        defer { disk.remove() }
        let model = disk.model(nil)
        model.measure()
        try await waitUntil { model.phase == .finished }
        let report = try #require(model.report)
        #expect(report.total == report.partsBytes + report.unaccounted)
        #expect(report.rootFolders == ["/Library/Caches"])
        #expect(report.segment(.caches)?.isPartial == true)
        // No CLI inside: nothing can ask, and the command to run is shown instead.
        #expect(!model.canMeasureAsRoot)
        #expect(model.rootCommandLine == "sudo /Applications/Raker.app/Contents/Helpers/raker root measure --json --user 501 /Library/Caches")
    }

    @Test("Measuring as root asks once for every folder, with the exact arguments, and takes in what root found")
    func measuresAsRoot() async throws {
        let disk = try ClosedCacheDisk()
        defer { disk.remove() }
        let json = #"[{"allocatedBytes": 5000000, "items": 4, "logicalBytes": 5000000, "partial": false, "path": "/Library/Caches"}]"#
        let administrator = FakeRootCommands { _ in (.ran(succeeded: true, message: ""), json + "\n") }
        let model = disk.model(administrator)
        model.measure()
        try await waitUntil { model.phase == .finished }
        let before = try #require(model.report?.segment(.caches)?.bytes)
        #expect(model.canMeasureAsRoot)

        await model.measureAsRoot()
        #expect(administrator.calls.count == 1)
        #expect(administrator.calls.first?.arguments == ["root", "measure", "--json", "--user", "501", "/Library/Caches"])
        #expect(administrator.calls.first?.prompt.contains("measure 1 folder only root can read. Nothing is changed.") == true)
        let report = try #require(model.report)
        #expect(report.segment(.caches)?.measuredByAdministrator == true)
        #expect(try #require(report.segment(.caches)?.bytes) > before)
        #expect(report.rootFolders.isEmpty)
        #expect(report.total == report.partsBytes + report.unaccounted)
        #expect(model.notice == "Measured 1 folder as root.")
        #expect(!model.canMeasureAsRoot)
    }

    @Test("A cancelled prompt measures nothing and leaves the explanation as it was")
    func cancelledPrompt() async throws {
        let disk = try ClosedCacheDisk()
        defer { disk.remove() }
        let model = disk.model(FakeRootCommands { _ in (.cancelled, "") })
        model.measure()
        try await waitUntil { model.phase == .finished }
        await model.measureAsRoot()
        #expect(model.notice == "Nothing was measured: the password prompt was cancelled.")
        #expect(model.report?.rootFolders == ["/Library/Caches"])
        #expect(model.report?.segment(.caches)?.measuredByAdministrator == false)
        #expect(model.canMeasureAsRoot)
    }

    @Test("A command that failed, or printed what isn't JSON, changes nothing and says so")
    func failedCommand() async throws {
        let disk = try ClosedCacheDisk()
        defer { disk.remove() }
        let model = disk.model(FakeRootCommands { _ in (.ran(succeeded: false, message: "It stopped."), "") })
        model.measure()
        try await waitUntil { model.phase == .finished }
        await model.measureAsRoot()
        #expect(model.notice == "The measuring didn't finish: It stopped.")
        #expect(model.report?.rootFolders == ["/Library/Caches"])
    }

    @Test("Snapshots may hold a cleanup's space unless a listing found none; a fresh listing isn't repeated")
    func snapshots() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int { lock.withLock { value += 1; return value } }
            var count: Int { lock.withLock { value } }
        }
        let counter = Counter()
        let snapshot = LocalSnapshot(name: "com.apple.TimeMachine.2026-12-12-101530.local", date: nil, maker: .timeMachine)
        let model = LocalSnapshotsModel(list: { counter.next() == 1 ? .success([]) : .success([snapshot]) }, space: { nil })
        #expect(model.mayHoldSpace)
        await model.refreshIfStale()
        #expect(!model.mayHoldSpace)
        await model.refreshIfStale()
        #expect(counter.count == 1)
        await model.refresh()
        #expect(model.mayHoldSpace)
        #expect(counter.count == 2)
        let failing = LocalSnapshotsModel(list: { .failure(.couldNotRun) }, space: { nil })
        await failing.refresh()
        #expect(failing.mayHoldSpace)
    }
}
