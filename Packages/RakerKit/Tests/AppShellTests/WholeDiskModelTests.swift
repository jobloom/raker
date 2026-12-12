import FileSystemKit
import Foundation
import Persistence
import RakerModel
import ScanEngine
import SpaceIndex
import SystemKit
import Testing
@testable import AppShell

private struct TimedOut: Error {}

/// Settings kept in memory, never in the Mac's preferences.
private final class MemoryPreferences: PreferenceStore {
    private(set) var values: [String: Any] = [:]
    func object(forKey defaultName: String) -> Any? { values[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
}

@MainActor
private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw TimedOut() }
        try await Task.sleep(for: .milliseconds(20))
    }
}

@Suite("The whole disk in the app model", .serialized)
@MainActor
struct WholeDiskModelTests {
    @Test("Macintosh HD scans the Data volume once, shows macOS as one item, and compares the total with what macOS reports used")
    func wholeDisk() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-wholedisk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let root = try FileStatus.resolvedPath(base.path)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let data = root + "/System/Volumes/Data"
        for (path, bytes) in [("Users/alex/movie.mov", 400_000), ("Applications/Example.app/Contents/MacOS/Example", 100_000)] {
            let url = URL(fileURLWithPath: data + "/" + path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 0x42, count: bytes).write(to: url)
        }
        for name in ["Users", "Applications"] {
            try FileManager.default.createSymbolicLink(atPath: root + "/" + name, withDestinationPath: "System/Volumes/Data/" + name)
        }

        let model = AppModel(database: try AppDatabase.inMemory(), preferences: MemoryPreferences())
        model.startupDisk = StartupDisk(root: root, dataVolume: data, volumes: .init(
            diskName: "Test HD", system: 5_000_000, others: [.init(mountPath: root + "/System/Volumes/Preboot", usedBytes: 2_000_000)]))
        model.scope = .startupDisk
        #expect(ScanScopeChoice.startupDisk.title == ScanScopeChoice.startupDiskName)
        model.startScan()
        try await waitUntil { model.phase == .finished }

        let report = try #require(model.report)
        let tree = report.tree
        #expect(tree.rootPath == root && tree.rootName == "Test HD")
        #expect(report.scope.startupDisk?.dataVolume == data)
        let accounting = try #require(model.diskAccounting)
        #expect(accounting.counted == tree.allocatedSize(of: tree.root))
        #expect(accounting.counted >= 7_500_000)
        #expect(accounting.system == 5_000_000)
        #expect(accounting.volumes.map(\.mountPath) == [root + "/System/Volumes/Preboot"])
        #expect(accounting.used > 0)
        // The ring counts everything once, the volumes as other.
        #expect(model.breakdown.values.reduce(0, +) == accounting.counted)
        #expect((model.breakdown[.media] ?? 0) >= 400_000)
        #expect(model.kindLeaders[.other]?.first.map { tree.name(of: $0) } == "macOS")

        // Largest Items lists the disk's top level, Users once.
        model.selection = .largest
        let rows = model.largestRows.map { tree.name(of: $0) }
        #expect(rows.filter { $0 == "Users" }.count == 1)
        #expect(rows.contains("macOS") && rows.contains("System/Volumes"))

        // A folder scan has no disk to account for.
        model.scope = .folder(URL(fileURLWithPath: data + "/Users"))
        model.startScan()
        try await waitUntil { model.phase == .finished && model.report?.tree.rootPath == data + "/Users" }
        #expect(model.diskAccounting == nil)
        #expect(model.report?.scope.startupDisk == nil)
    }

    @Test("Skipped locations are grouped by what keeps them closed, those the person can open first, each with its fix")
    func gapGroups() {
        let locations = [
            SkippedLocation(path: "/private/var/db/Spotlight", reason: .permissionDenied(area: .rootOnly), protection: .systemIntegrity),
            SkippedLocation(path: "/private/var/root", reason: .permissionDenied(area: .rootOnly), protection: .rootOnly),
            SkippedLocation(path: "/private/var/audit", reason: .permissionDenied(area: .rootOnly), protection: .rootOnly),
            SkippedLocation(path: "/Users/alex/Library/Mail", reason: .permissionDenied(area: .mail)),
            SkippedLocation(path: "/Users/alex/Desktop", reason: .permissionDenied(area: .desktop)),
            SkippedLocation(path: "/Users/alex/Downloads/gone", reason: .notFound),
        ]
        let groups = SkippedLocationsView.groups(of: locations, fullDiskAccess: .all)
        #expect(groups.map(\.protection) == [.privacy, .privacy, .rootOnly, .systemIntegrity, nil])
        #expect(groups.map(\.label) == ["Privacy-protected", "Privacy-protected", "Root-only", "SIP-protected", "Read error"])
        #expect(groups.first { $0.protection == .rootOnly }?.paths == ["/private/var/root", "/private/var/audit"])
        #expect(groups.first { $0.protection == .systemIntegrity }?.fix.contains("Full Disk Access") == false)
        // Without Full Disk Access, some refused locations may be privacy-protected after all.
        let withoutAccess = SkippedLocationsView.groups(of: locations, fullDiskAccess: .none)
        #expect(withoutAccess.first { $0.protection == .systemIntegrity }?.fix.contains("Full Disk Access") == true)

        // The fix for root-only folders measures them, read-only, as an administrator.
        #expect(SkippedLocationsView.measuringCommand(for: ["/private/var/root", "/Library/It's here"])
            == #"sudo du -shx '/private/var/root' '/Library/It'\''s here'"#)
    }
}
