import Darwin
import FileSystemKit
import Foundation
import Persistence
import RakerModel
import ScanEngine
import SystemKit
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
    private var values: [String: Any] = [:]
    func object(forKey defaultName: String) -> Any? { values[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
}

private struct CloudFiles: CloudFileChecking {
    var synced: Set<String> = []
    func status(of path: String) -> CloudStatus { synced.contains(path) ? .synced : .local }
}

/// A throwaway home folder with screenshots on its Desktop and downloads in Music's folder. The
/// app model's Screenshots & Media is pointed at it, so nothing here reads the real Desktop.
@MainActor
private struct ScreenshotWorkspace {
    let home: String
    let app: AppModel
    let model: ScreenshotsModel

    /// - Parameter synced: Files, relative to the home folder, that the cloud says are synced.
    init(synced: [String] = []) throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-screenshots-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let home = try FileStatus.resolvedPath(base.path)
        try FileManager.default.createDirectory(atPath: home + "/Desktop", withIntermediateDirectories: true)
        let app = AppModel(database: try AppDatabase.inMemory(), cloudFiles: CloudFiles(synced: Set(synced.map { home + "/" + $0 })),
                           preferences: MemoryPreferences())
        // Made before anything asks for the app's Screenshots & Media, so the app uses this one.
        let model = app.featureModel {
            ScreenshotsModel(home: home, location: { ScreenshotLocation(folder: $0 + "/Desktop", isChosen: false) }, spotlight: nil)
        }
        #expect(app.screenshots === model)
        self.home = home
        self.app = app
        self.model = model
    }

    @discardableResult
    func screenshot(_ relative: String, taken: Date, bytes: Int = 20_000) throws -> String {
        let path = try file(relative, bytes: bytes)
        let value = try PropertyListSerialization.data(fromPropertyList: true, format: .binary, options: 0)
        let result = value.withUnsafeBytes { setxattr(path, ScreenCaptureAttribute.name, $0.baseAddress, value.count, 0, XATTR_NOFOLLOW) }
        #expect(result == 0)
        var values = URLResourceValues()
        values.creationDate = taken
        var url = URL(fileURLWithPath: path)
        try url.setResourceValues(values)
        return path
    }

    @discardableResult
    func file(_ relative: String, bytes: Int) throws -> String {
        let path = home + "/" + relative
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: bytes).write(to: URL(fileURLWithPath: path))
        return path
    }

    func find() async throws {
        app.findScreenshots()
        try await waitUntil { model.phase == .finished }
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: home)
    }
}

private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
    Calendar.current.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
}

@Suite("Screenshots & Media in the app", .serialized)
@MainActor
struct ScreenshotsModelTests {
    @Test("Screenshots are listed by month, the newest first, and none is chosen until the person checks it")
    func listsByMonth() async throws {
        let workspace = try ScreenshotWorkspace()
        defer { workspace.remove() }
        let december = try workspace.screenshot("Desktop/Screenshot 1.png", taken: date(2026, 12, 3))
        let december2 = try workspace.screenshot("Desktop/Screenshot 2.png", taken: date(2026, 12, 9), bytes: 40_000)
        let october = try workspace.screenshot("Desktop/Old/Screenshot 3.png", taken: date(2026, 10, 1))
        try workspace.file("Desktop/notes.txt", bytes: 5_000)
        try workspace.file("Music/Music/Media.localized/Apple Music/Album/song.m4p", bytes: 300_000)

        try await workspace.find()
        let app = workspace.app
        let model = workspace.model
        #expect(model.findings.map(\.path) == [december2, december, october])
        #expect(model.months.map(\.id) == ["2026-12", "2026-10"])
        #expect(model.months.map { $0.findings.map(\.path) } == [[december2, december], [october]])
        #expect(model.months.first?.title == date(2026, 12, 3).formatted(.dateTime.month(.wide).year()))
        #expect(model.summary?.location.folder == workspace.home + "/Desktop")
        #expect(model.summary?.spotlightAnswered == false)
        // Nothing is chosen for the person.
        #expect(app.tray.isEmpty && app.screenshotsSelection.isEmpty)
        #expect(model.findings.allSatisfy { $0.safety == .review && !$0.preselected })
        // Music's downloads are measured beside them, for information.
        #expect(model.media.map(\.app) == [.music, .tv, .podcasts])
        #expect(model.media[0].bytes >= 300_000 && model.media[0].parts.map(\.name) == ["Apple Music"])

        // Checking one stages it from Screenshots, to the Trash even with permanent deletion on.
        app.permanentlyDeleteRebuildable = true
        app.screenshotsSelection.insert("screenshots:" + october)
        #expect(app.tray.items.map(\.source) == [.screenshots])
        #expect(app.tray.items.first?.finding.path == october)
        #expect(app.destination(of: try #require(app.tray.items.first?.finding)) == .trash)
        #expect(app.permanentDeletionNotice == nil)
    }

    @Test("A month's checkbox takes its screenshots but never a synced one, and Invert flips the rest")
    func bulkChoices() async throws {
        let workspace = try ScreenshotWorkspace(synced: ["Desktop/synced.png"])
        defer { workspace.remove() }
        let one = try workspace.screenshot("Desktop/one.png", taken: date(2026, 11, 2))
        let two = try workspace.screenshot("Desktop/two.png", taken: date(2026, 11, 20))
        let three = try workspace.screenshot("Desktop/three.png", taken: date(2026, 9, 5))
        let syncedPath = try workspace.screenshot("Desktop/synced.png", taken: date(2026, 11, 21))
        try await workspace.find()
        let app = workspace.app
        let model = workspace.model
        let november = try #require(model.months.first { $0.id == "2026-11" })
        #expect(Set(november.findings.map(\.path)) == [one, two, syncedPath])

        app.setScreenshotMonth(november, selected: true)
        #expect(Set(app.tray.items.map(\.finding.path)) == [one, two])
        app.invertScreenshotSelection()
        #expect(Set(app.tray.items.map(\.finding.path)) == [three])
        app.setScreenshotMonth(november, selected: false)
        #expect(Set(app.tray.items.map(\.finding.path)) == [three])
        // Synced, it can't be checked one by one either.
        app.screenshotsSelection.insert("screenshots:" + syncedPath)
        #expect(!app.tray.contains("screenshots:" + syncedPath))
    }

    @Test("A cleanup's removed screenshots and the person's excluded ones leave the list; dropped rows stage as checking would")
    func acrossTheApp() async throws {
        let workspace = try ScreenshotWorkspace()
        defer { workspace.remove() }
        let kept = try workspace.screenshot("Desktop/kept.png", taken: date(2026, 12, 1))
        let gone = try workspace.screenshot("Desktop/gone.png", taken: date(2026, 12, 2))
        let excluded = try workspace.screenshot("Desktop/excluded.png", taken: date(2026, 12, 3))
        let viaLargest = try workspace.screenshot("Desktop/via largest.png", taken: date(2026, 12, 4))
        try await workspace.find()
        let app = workspace.app
        #expect(app.screenshots.findings.count == 4)

        // Nothing is cleaned: the areas are told what a cleanup removed, as `cleanTray` tells them.
        let cleaned = CleanedItems(ids: ["screenshots:" + gone, "largest:" + viaLargest], paths: [gone, viaLargest],
                                   sources: [.screenshots, .largest])
        for area in Sidebar.areas { area.cleaned(app, cleaned) }
        #expect(Set(app.screenshots.findings.map(\.path)) == [kept, excluded])
        #expect(FileManager.default.fileExists(atPath: gone))

        app.addUserRule(.exclude, for: excluded)
        #expect(app.screenshots.findings.map(\.path) == [kept])

        #expect(app.stageDropped([AppModel.dragPayload(for: try #require(app.screenshots.findings.first))]))
        #expect(app.tray.items.map(\.source) == [.screenshots])
        #expect(!app.stageDropped(["screenshots:" + kept]))
    }

    @Test("The inspector shows a screenshot in focus with when it was taken")
    func inspector() async throws {
        let workspace = try ScreenshotWorkspace()
        defer { workspace.remove() }
        let shot = try workspace.screenshot("Desktop/shot.png", taken: date(2026, 12, 5))
        try await workspace.find()
        let app = workspace.app
        app.selection = .screenshots
        #expect(app.hasInspector)
        app.inspectedIDs[.screenshots] = "screenshots:" + shot
        let finding = try #require(app.inspectedFinding)
        #expect(finding.path == shot)
        let line = try #require(finding.evidence.lazy.compactMap { evidence -> (label: String, value: String)? in
            guard case .custom(let kind, let values) = evidence else { return nil }
            return Sidebar.evidenceLine(kind: kind, values: values)
        }.first)
        #expect(line.label == "Taken")
        #expect(line.value == date(2026, 12, 5).formatted(date: .abbreviated, time: .shortened))
        app.toggleStaged(finding)
        #expect(app.tray.contains(finding.id))
        app.toggleStaged(finding)
        #expect(app.tray.isEmpty)
    }

    @Test("Months are keyed by the Gregorian calendar whatever calendar titles them")
    func monthsInAnotherCalendar() {
        func shot(_ date: Date) -> Finding {
            Finding(id: "screenshots:/x/\(date.timeIntervalSince1970)", subject: .file(FileRef(path: "/x/\(date.timeIntervalSince1970).png",
                    identity: FileIdentity(device: 1, inode: 1, size: 1, modificationTime: 0))), category: "screenshots.image",
                    safety: .review, size: SizeEstimate(logical: 1, allocated: 1, reclaimable: 1),
                    evidence: [.custom(kind: ScreenshotFinder.takenEvidence, values: [date.formatted(.iso8601)])], explanation: "")
        }
        var japanese = Calendar(identifier: .japanese)
        japanese.timeZone = TimeZone(identifier: "UTC")!
        // April 2019 is Heisei 31; December 2026 is Reiwa 8.
        let months = ScreenshotsModel.months(of: [shot(Date(timeIntervalSince1970: 1_554_984_000)), shot(Date(timeIntervalSince1970: 1_765_000_000))],
                                             calendar: japanese)
        #expect(months.map(\.id) == ["2025-12", "2019-04"])
    }

    @Test("A search reads Desktop, Documents and Downloads only where macOS lets Raker in, besides the screenshot folder")
    func readGate() {
        let home = "/Users/alex"
        var access = AccessMap()
        // Nothing known: only the screenshot folder's own area is read.
        var gate = AppModel.readGate(home: home, asking: home + "/Desktop", access: access)
        #expect(gate.closed == [home + "/Documents", home + "/Downloads", home + "/Library/Group Containers"])
        #expect(gate.mayRead(home + "/Desktop/a.png") && gate.mayRead(home + "/Pictures/a.png"))
        #expect(!gate.mayRead(home + "/Documents/a.png") && !gate.mayRead(home + "/Downloads"))
        #expect(gate.mayRead(home + "/DocumentsOld/a.png"))
        // A screenshot folder inside Documents opens Documents, and the Desktop stays closed.
        gate = AppModel.readGate(home: home, asking: home + "/Documents/Shots", access: access)
        #expect(gate.closed == [home + "/Desktop", home + "/Downloads", home + "/Library/Group Containers"])
        // Granted areas open.
        access[.documents] = .granted
        access[.otherAppsData] = .granted
        gate = AppModel.readGate(home: home, asking: home + "/Desktop", access: access)
        #expect(gate.closed == [home + "/Downloads"])
        // Full Disk Access opens everything.
        for area in ProtectedArea.allCases where area.permission == .fullDiskAccess && area.isCheckable {
            access[area] = .granted
        }
        #expect(AppModel.readGate(home: home, asking: home + "/Desktop", access: access).closed.isEmpty)
    }
}
