import AppCatalog
import FileSystemKit
import Foundation
import Persistence
import RakerModel
import RuleEngine
import SpaceIndex
import Testing
@testable import AppShell

private struct NoApps: AppDirectory {
    func installedApp(bundleID: String) -> InstalledApp? { nil }
    func isRunning(bundleID: String) -> Bool { false }
}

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
    private var values: [String: Any] = [:]
    func object(forKey defaultName: String) -> Any? { values[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
}

/// A scanned folder with a Logic project, a folder holding a Photos library, and a plain file.
/// Library packages are app data wherever they are, so this needs no fake home.
@MainActor
private struct Scanned {
    let folder: String
    let model: AppModel

    init() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-appdata-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        folder = try FileStatus.resolvedPath(base.path)
        for (relative, bytes) in [("Song.logicx/Media/take1.wav", 400_000), ("Archive/Old.photoslibrary/originals/IMG.heic", 300_000),
                                  ("notes.bin", 300_000)] {
            let path = folder + "/" + relative
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data(repeating: 0x33, count: bytes).write(to: URL(fileURLWithPath: path))
        }
        model = AppModel(database: try AppDatabase.inMemory(), preferences: MemoryPreferences())
        model.scope = .folder(URL(fileURLWithPath: folder))
        model.startScan()
        let model = model
        try await waitUntil { model.phase == .finished }
    }

    func index(named name: String) throws -> SizeTree.Index {
        let tree = try #require(model.report?.tree)
        return try #require(tree.largestChildren(of: tree.root, limit: 10).first { tree.name(of: $0) == name })
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: folder)
    }
}

@Suite("Data apps manage, in the app", .serialized)
@MainActor
struct AppDataStagingTests {
    @Test("Staging app data from Largest Items asks first, and stages it only once confirmed")
    func largestItems() async throws {
        let scanned = try await Scanned()
        defer { scanned.remove() }
        let model = scanned.model
        model.selection = .largest
        model.largestSelection = [try scanned.index(named: "Song.logicx")]
        let finding = try #require(model.inspectedFinding)
        #expect(finding.managingApp?.name == "Logic Pro")
        #expect(model.managingAppName(atPath: finding.path) != nil)

        model.toggleStaged(finding)
        #expect(model.tray.isEmpty)
        let question = try #require(model.appDataConfirmation)
        let app = model.managingAppName("Logic Pro", bundleIDs: ["com.apple.logic10"])
        #expect(question.title == "\(app) manages “Song.logicx”")
        #expect(question.message.contains("breaks \(app)'s library"))
        #expect(question.message.contains("remove it inside \(app)"))

        // Saying no stages nothing.
        model.isConfirmingAppData = false
        #expect(model.appDataConfirmation == nil)
        #expect(model.tray.isEmpty)

        model.toggleStaged(finding)
        model.confirmAppDataStaging()
        let staged = try #require(model.tray.items.first)
        #expect(model.tray.count == 1)
        #expect(staged.finding.path == finding.path)
        #expect(staged.finding.isAppDataRemovalConfirmed)
        // Skipped while the app runs, like anything else an app uses.
        #expect(staged.finding.constraints.contains(.requiresQuit(bundleID: "com.apple.logic10")))
    }

    @Test("A folder holding a library package asks too; a plain file stages at once")
    func heldLibraries() async throws {
        let scanned = try await Scanned()
        defer { scanned.remove() }
        let model = scanned.model
        model.selection = .largest

        model.setStaged([try scanned.index(named: "notes.bin")], true)
        #expect(model.tray.items.map { ($0.finding.path as NSString).lastPathComponent } == ["notes.bin"])
        #expect(model.appDataConfirmation == nil)

        model.setStaged([try scanned.index(named: "Archive")], true)
        #expect(model.tray.count == 1)
        let question = try #require(model.appDataConfirmation)
        #expect(question.title.hasSuffix("manages “Archive”"))
        model.confirmAppDataStaging()
        #expect(model.tray.count == 2)
        #expect(model.tray.items.last?.finding.managingApp?.name == "Photos")
    }

    @Test("Large & Old lists a library package as one item, and checking it asks first")
    func largeAndOld() async throws {
        let scanned = try await Scanned()
        defer { scanned.remove() }
        let model = scanned.model
        model.largeCriteria = .init(minimumSize: 100_000)
        try await waitUntil { model.largePhase == .finished && model.largeFindings.contains { $0.path.hasSuffix("Song.logicx") } }
        // Nothing inside a library package is listed on its own.
        #expect(!model.largeFindings.contains { $0.path.contains(".logicx/") || $0.path.contains(".photoslibrary/") })
        let logic = try #require(model.largeFindings.first { $0.path.hasSuffix("Song.logicx") })
        #expect(logic.managingApp?.name == "Logic Pro")

        model.largeSelection.insert(logic.id)
        #expect(model.tray.isEmpty)
        #expect(model.appDataConfirmation != nil)
        model.confirmAppDataStaging()
        #expect(model.largeSelection == [logic.id])

        // Looking again keeps what the person confirmed.
        model.refreshLargeFiles()
        try await waitUntil { model.largePhase == .finished }
        #expect(model.tray.items.first?.finding.isAppDataRemovalConfirmed == true)
    }

    @Test("A removed app's data in Leftovers is never chosen, and checking it asks first")
    func leftovers() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-appdata-leftovers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let root = try FileStatus.resolvedPath(base.path)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let home = root + "/home"
        let container = home + "/Library/Containers/com.jobloom.trice"
        let cache = home + "/Library/Caches/com.jobloom.trice"
        for path in [container + "/Data/Library/Application Support/Trice/Media/clip.mp4", cache + "/thumbnails.db"] {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data(repeating: 0x44, count: 200_000).write(to: URL(fileURLWithPath: path))
        }
        let environment = PathEnvironment(home: home, userRoot: root, userDirectory: root + "/0", userTemporary: root + "/T",
                                          userCache: root + "/C")
        let finder = LeftoverFinder(environment: environment, apps: NoApps(), installed: [],
                                    managedData: try RulePackLoader.baseline().managedData(in: environment))
        let model = AppModel(database: try AppDatabase.inMemory(), preferences: MemoryPreferences())

        model.loadLeftovers(using: finder)
        try await waitUntil { model.leftoversPhase == .finished && model.leftoverMeasurements[container] != nil }
        let trice = try #require(model.leftovers.first { $0.bundleID == "com.jobloom.trice" })
        let sandbox = try #require(trice.files.first { $0.path == container })
        #expect(sandbox.removedAppData?.title == "Trice's data (app removed)")
        #expect(!sandbox.isPreselected)

        // Remove Leftovers… chooses the cache, never the library.
        model.stageCertainLeftovers()
        #expect(model.tray.items.map(\.finding.path) == [cache])
        #expect(model.appDataConfirmation == nil)

        // Checking the sandbox asks first, and says what's lost.
        model.leftoversSelection.insert("leftovers:\(container)")
        #expect(model.tray.count == 1)
        let question = try #require(model.appDataConfirmation)
        let app = model.managingAppName("Trice", bundleIDs: ["com.jobloom.trice"])
        #expect(question.title == "Remove \(app)'s data?")
        #expect(question.message.contains("isn't installed any more"))
        model.confirmAppDataStaging()
        #expect(model.tray.count == 2)
        #expect(model.tray.items.last?.finding.path == container)
        #expect(model.tray.items.last?.finding.isAppDataRemovalConfirmed == true)
    }
}
