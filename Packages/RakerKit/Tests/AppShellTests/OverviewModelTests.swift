import FileSystemKit
import Foundation
import Persistence
import ScanEngine
import Testing
@testable import AppShell

private struct TimedOut: Error {}

/// Settings kept in memory, never in the Mac's preferences.
private final class MemoryPreferences: PreferenceStore {
    private(set) var values: [String: Any] = [:]
    func object(forKey defaultName: String) -> Any? { values[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
}

/// The same moment, to the millisecond: dates are kept as seconds since 1970.
private func same(_ date: Date?, _ other: Date) -> Bool {
    date.map { abs($0.timeIntervalSince(other)) < 0.001 } ?? false
}

@MainActor
private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw TimedOut() }
        try await Task.sleep(for: .milliseconds(20))
    }
}

@Suite("The Overview in the app model", .serialized)
@MainActor
struct OverviewModelTests {
    @Test("A kind's largest items lead Largest Items when the ring opens it, and free space is compared with the scan before")
    func ring() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-overview-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let folder = try FileStatus.resolvedPath(base.path)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        for (name, bytes) in [("big.dmg", 300_000), (".hidden.iso", 400_000), ("movie.mov", 200_000)] {
            try Data(repeating: 0x42, count: bytes).write(to: URL(fileURLWithPath: folder + "/" + name))
        }
        let preferences = MemoryPreferences()
        let model = AppModel(database: try AppDatabase.inMemory(), preferences: preferences)
        model.scope = .folder(URL(fileURLWithPath: folder))
        model.startScan()
        try await waitUntil { model.phase == .finished }
        let first = try #require(model.report)
        let tree = first.tree
        #expect(model.spaceAtPreviousScan == nil)
        #expect(model.freeSpaceChange == nil)

        // The ring counts hidden items, and its card names each kind's largest.
        #expect(model.kindLeaders[.installers]?.map { tree.name(of: $0) } == [".hidden.iso", "big.dmg"])
        #expect(model.kindLeaders[.media]?.map { tree.name(of: $0) } == ["movie.mov"])
        #expect((model.breakdown[.installers] ?? 0) >= 700_000)

        // Clicking a kind lists all of it in Largest Items, hidden items too, largest first.
        model.largestFilter.name = "something else"
        model.showLargest(of: .installers)
        #expect(model.selection == .largest && model.largestMode == .list)
        #expect(model.largestFilter == .init(kind: .installers, showsHidden: true))
        try await waitUntil { model.largestMatches != nil }
        #expect(model.largestRows == model.kindLeaders[.installers])

        // The next scan compares free space with this one's.
        model.selection = .overview
        model.startScan()
        try await waitUntil { model.phase == .finished && model.report?.finishedAt != first.finishedAt }
        let second = try #require(model.report)
        #expect(same(model.spaceAtPreviousScan?.date, first.finishedAt))
        #expect(model.spaceAtPreviousScan?.volumeID == first.volumeID)
        #expect(same(model.freeSpaceChange?.since, first.finishedAt))

        // After a relaunch, the Overview compares with the last scan of the home folder's volume.
        if VolumeInfo.identifier(containing: NSHomeDirectory()) == second.volumeID {
            let relaunched = AppModel(database: try AppDatabase.inMemory(), preferences: preferences)
            #expect(same(relaunched.spaceAtPreviousScan?.date, second.finishedAt))
            #expect(relaunched.freeSpaceChange != nil)
        }
    }
}
