import Foundation
import Synchronization
import Testing
@testable import FileSystemKit

/// A folder event stream the test drives: it hands over the events it's given, as FSEvents
/// would on its queue.
final class FakeFolderEvents: FolderEventSource, @unchecked Sendable {
    private let lock = NSLock()
    private var deliver: (@Sendable ([FolderEvent]) -> Void)?
    private(set) var watched: String?

    func start(watching folder: String, deliver: @escaping @Sendable ([FolderEvent]) -> Void) -> Bool {
        lock.withLock {
            watched = folder
            self.deliver = deliver
        }
        return true
    }

    func stop() {
        lock.withLock { deliver = nil }
    }

    func send(_ events: [FolderEvent]) {
        let deliver = lock.withLock { self.deliver }
        deliver?(events)
    }
}

/// A folder that plays the Trash, never the real one.
private struct FakeTrash {
    let tree: FixtureTree
    var folder: String { tree.absolute("Trash") }

    init() throws {
        tree = try FixtureTree()
        try tree.directory("Trash")
    }

    /// An app bundle, in the Trash or anywhere in the tree.
    func app(_ relative: String, bundleID: String?, name: String? = nil) throws {
        try tree.directory(relative + "/Contents/MacOS")
        var plist: [String: Any] = [:]
        if let bundleID { plist["CFBundleIdentifier"] = bundleID }
        if let name { plist["CFBundleName"] = name }
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: tree.url(relative + "/Contents/Info.plist"))
    }
}

/// The apps the watcher reported, in order.
private final class Landed: Sendable {
    private let apps = Mutex<[TrashWatcher.TrashedApp]>([])
    func append(_ app: TrashWatcher.TrashedApp) { apps.withLock { $0.append(app) } }
    var all: [TrashWatcher.TrashedApp] { apps.withLock { $0 } }
}

@Suite("Trash watcher")
struct TrashWatcherTests {
    private func watch(_ trash: FakeTrash) -> (TrashWatcher, FakeFolderEvents, Landed) {
        let events = FakeFolderEvents()
        let landed = Landed()
        let watcher = TrashWatcher(folder: trash.folder, source: events) { app in landed.append(app) }
        #expect(watcher.start())
        #expect(events.watched == trash.folder)
        return (watcher, events, landed)
    }

    @Test("An app bundle landing in the Trash is reported once, with its name and bundle ID")
    func appLands() throws {
        let trash = try FakeTrash()
        defer { trash.tree.remove() }
        let (watcher, events, landed) = watch(trash)
        // The source holds the watcher weakly, as the app's model holds it.
        defer { watcher.stop() }

        try trash.app("Trash/Slack.app", bundleID: "com.tinyspeck.slackmacgap", name: "Slack")
        let path = trash.folder + "/Slack.app"
        events.send([FolderEvent(path: path, flags: [.renamed, .isDirectory])])
        // FSEvents often reports one move more than once.
        events.send([FolderEvent(path: path, flags: [.renamed, .isDirectory]),
                     FolderEvent(path: path + "/Contents/Info.plist", flags: [.renamed])])

        #expect(landed.all == [TrashWatcher.TrashedApp(path: path, bundleID: "com.tinyspeck.slackmacgap", name: "Slack")])
    }

    @Test("Files, apps deeper in the Trash, symlinks, and apps already there aren't apps landing")
    func notApps() throws {
        let trash = try FakeTrash()
        defer { trash.tree.remove() }
        try trash.app("Trash/Old.app", bundleID: "com.example.old")
        let (watcher, events, landed) = watch(trash)
        // The source holds the watcher weakly, as the app's model holds it.
        defer { watcher.stop() }

        try trash.tree.file("Trash/report.pdf", bytes: 10)
        try trash.app("Trash/Folder/Nested.app", bundleID: "com.example.nested")
        try trash.app("Elsewhere/Linked.app", bundleID: "com.example.linked")
        try trash.tree.symlink("Trash/Linked.app", to: trash.tree.absolute("Elsewhere/Linked.app"))
        events.send([
            FolderEvent(path: trash.folder + "/report.pdf", flags: [.created]),
            FolderEvent(path: trash.folder + "/Folder/Nested.app", flags: [.created, .isDirectory]),
            FolderEvent(path: trash.folder + "/Linked.app", flags: [.created]),
            FolderEvent(path: trash.folder + "/Old.app", flags: [.renamed, .isDirectory]),
            FolderEvent(path: trash.tree.absolute("Elsewhere/Linked.app"), flags: [.created, .isDirectory]),
            // Gone again before it was looked at, such as put back at once.
            FolderEvent(path: trash.folder + "/Gone.app", flags: [.renamed, .isDirectory]),
        ])

        #expect(landed.all.isEmpty)
    }

    @Test("An app put back and trashed again lands again; without its Info.plist it's named after its bundle")
    func againAndUnreadable() throws {
        let trash = try FakeTrash()
        defer { trash.tree.remove() }
        let (watcher, events, landed) = watch(trash)
        // The source holds the watcher weakly, as the app's model holds it.
        defer { watcher.stop() }
        let path = trash.folder + "/Zoom.app"

        try trash.app("Trash/Zoom.app", bundleID: "us.zoom.xos", name: "zoom.us")
        events.send([FolderEvent(path: path, flags: [.renamed, .isDirectory])])
        try FileManager.default.moveItem(atPath: path, toPath: trash.tree.absolute("Zoom.app"))
        events.send([FolderEvent(path: path, flags: [.renamed, .isDirectory])])
        try FileManager.default.moveItem(atPath: trash.tree.absolute("Zoom.app"), toPath: path)
        events.send([FolderEvent(path: path, flags: [.renamed, .isDirectory])])

        try trash.tree.directory("Trash/Bare.app/Contents")
        events.send([FolderEvent(path: trash.folder + "/Bare.app", flags: [.created, .isDirectory])])

        #expect(landed.all.map(\.name) == ["zoom.us", "zoom.us", "Bare"])
        #expect(landed.all.last?.bundleID == nil)
    }

    @Test("With FSEvents, an app moved into a folder that plays the Trash is reported")
    func fsEvents() async throws {
        let trash = try FakeTrash()
        defer { trash.tree.remove() }
        try trash.app("Desktop/Mover.app", bundleID: "com.example.mover", name: "Mover")
        let landed = Landed()
        let watcher = TrashWatcher(folder: trash.folder) { app in landed.append(app) }
        #expect(watcher.start())
        defer { watcher.stop() }
        // FSEvents reports from when the stream starts; give it a moment to be in place.
        try await Task.sleep(for: .milliseconds(300))

        try FileManager.default.moveItem(atPath: trash.tree.absolute("Desktop/Mover.app"), toPath: trash.folder + "/Mover.app")
        let deadline = ContinuousClock.now + .seconds(15)
        while landed.all.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(landed.all.map(\.bundleID) == ["com.example.mover"])
    }

    @Test("When events were lost, the Trash itself says which apps landed")
    func lostEvents() throws {
        let trash = try FakeTrash()
        defer { trash.tree.remove() }
        try trash.app("Trash/Before.app", bundleID: "com.example.before")
        let (watcher, events, landed) = watch(trash)

        try trash.app("Trash/During.app", bundleID: "com.example.during")
        events.send([FolderEvent(path: trash.folder, flags: [.mustRescan])])
        #expect(landed.all.map(\.bundleID) == ["com.example.during"])

        watcher.stop()
        try trash.app("Trash/After.app", bundleID: "com.example.after")
        events.send([FolderEvent(path: trash.folder + "/After.app", flags: [.created, .isDirectory])])
        #expect(landed.all.count == 1)
    }
}
