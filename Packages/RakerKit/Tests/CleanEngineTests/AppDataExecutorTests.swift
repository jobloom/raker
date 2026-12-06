import FileSystemKit
import Foundation
import Persistence
import RakerModel
import SafetyPolicy
import Testing
@testable import CleanEngine

extension Sandbox {
    static let trice = "Library/Containers/com.jobloom.trice/Data/Library/Application Support/Trice"

    /// The rule pack's Trice and Photos entries, for this sandbox's home folder.
    var managedData: [ManagedLocation] {
        [
            ManagedLocation(id: "trice.library", title: "Trice's library", app: "Trice", bundleIDs: ["com.jobloom.trice"],
                            paths: [home + "/" + Self.trice], explanation: "Trice's videos and music."),
            ManagedLocation(id: "photos.library", title: "Photos library", app: "Photos", bundleIDs: ["com.apple.Photos"],
                            extensions: ["photoslibrary"], explanation: "Photos."),
        ]
    }

    /// A file the person chose that's data an app manages, as the lists mark it.
    func appData(_ path: String, confirmed: Bool, app: String = "Trice", bundleIDs: [String] = ["com.jobloom.trice"]) throws -> Finding {
        var finding = try ownFile(path)
        finding.constraints.append(.managedByApp(name: app, bundleIDs: bundleIDs))
        if confirmed {
            finding.constraints.append(.appDataRemovalConfirmed)
        }
        return finding
    }
}

@Suite("Data apps manage, when cleaning")
struct AppDataExecutorTests {
    @Test("App data goes only when the person confirmed it, and never while its app runs")
    func confirmation() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let clip = try sandbox.file(Sandbox.trice + "/Media/clip.mp4")

        let unconfirmed = try sandbox.appData(clip, confirmed: false)
        let refused = await sandbox.executor(managedData: sandbox.managedData).execute(PlanBuilder.plan(for: [unconfirmed], spaceBefore: nil))
        #expect(refused.items.map(\.outcome) == [.skipped(.managedByApp(name: "Trice"))])
        #expect(sandbox.exists(clip))

        // A finding that doesn't say it's app data is refused all the same: the policy knows.
        var unmarked = try sandbox.ownFile(clip)
        unmarked.constraints = []
        let alsoRefused = await sandbox.executor(managedData: sandbox.managedData).execute(PlanBuilder.plan(for: [unmarked], spaceBefore: nil))
        #expect(alsoRefused.items.map(\.outcome) == [.skipped(.managedByApp(name: "Trice"))])

        let confirmed = try sandbox.appData(clip, confirmed: true)
        let running = await sandbox.executor(running: ["com.jobloom.trice"], managedData: sandbox.managedData)
            .execute(PlanBuilder.plan(for: [confirmed], spaceBefore: nil))
        #expect(running.items.map(\.outcome) == [.skipped(.appRunning(bundleID: "com.jobloom.trice"))])
        #expect(sandbox.exists(clip))

        let done = await sandbox.executor(managedData: sandbox.managedData).execute(PlanBuilder.plan(for: [confirmed], spaceBefore: nil))
        #expect(done.items.first.map { isMovedToTrash($0.outcome) } == true)
        #expect(!sandbox.exists(clip))
    }

    @Test("Without the list, an app's sandbox is still protected, all but its caches and temporary files")
    func sandboxWithoutList() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let notes = try sandbox.file("Library/Containers/com.example.Notes/Data/Documents/notes.db")
        let cache = try sandbox.file("Library/Containers/com.example.Notes/Data/Library/Caches/images/a.png")
        let temporary = try sandbox.file("Library/Containers/com.example.Notes/Data/tmp/upload.part")
        let plan = PlanBuilder.plan(for: [try sandbox.ownFile(notes), try sandbox.finding(cache), try sandbox.finding(temporary)],
                                    spaceBefore: nil)

        let receipt = await sandbox.executor().execute(plan)

        #expect(receipt.items[0].outcome == .skipped(.managedByApp(name: "com.example.Notes")))
        #expect(isMovedToTrash(receipt.items[1].outcome) && isMovedToTrash(receipt.items[2].outcome))
        #expect(sandbox.exists(notes))
    }

    @Test("No rule reaches app data, even with permanent deletion on")
    func rules() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let clip = try sandbox.file(Sandbox.trice + "/Media/clip.mp4")
        let library = try sandbox.file(Sandbox.trice + "/library.json", bytes: 300)
        // As if a rule had claimed them: rule evidence, rebuildable, preselected.
        let plan = PlanBuilder.plan(for: [try sandbox.finding(clip), try sandbox.finding(library)],
                                    permanentlyDeleteRebuildable: true, spaceBefore: nil)

        let receipt = await sandbox.executor(managedData: sandbox.managedData).execute(plan)

        #expect(receipt.items.map(\.outcome) == [.skipped(.protected), .skipped(.protected)])
        #expect(sandbox.exists(clip) && sandbox.exists(library))
        #expect(sandbox.trashIsEmpty)
    }

    @Test("A folder the person chose that holds a library package counts as app data")
    func folderHoldingLibrary() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let photo = try sandbox.file("Documents/Old Mac/Photos Library.photoslibrary/originals/A/IMG_0001.heic")
        _ = try sandbox.file("Documents/Old Mac/notes.txt", bytes: 100)
        let folder = sandbox.home + "/Documents/Old Mac"
        let plain = try sandbox.file("Documents/Plain/notes.txt", bytes: 100)

        let refused = await sandbox.executor(managedData: sandbox.managedData).execute(
            PlanBuilder.plan(for: [try sandbox.ownFile(folder), try sandbox.ownFile(sandbox.home + "/Documents/Plain")], spaceBefore: nil)
        )
        #expect(refused.items[0].outcome == .skipped(.managedByApp(name: "Photos")))
        #expect(isMovedToTrash(refused.items[1].outcome))
        #expect(sandbox.exists(photo))
        #expect(!sandbox.exists(plain))

        var confirmed = try sandbox.ownFile(folder)
        confirmed.constraints = [.managedByApp(name: "Photos", bundleIDs: ["com.apple.Photos"]), .appDataRemovalConfirmed]
        let done = await sandbox.executor(managedData: sandbox.managedData).execute(PlanBuilder.plan(for: [confirmed], spaceBefore: nil))
        #expect(done.items.first.map { isMovedToTrash($0.outcome) } == true)
    }

    @Test("Nothing inside a library package goes on its own, confirmed or not")
    func packageContents() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let photo = try sandbox.file("Pictures/Family.photoslibrary/originals/A/IMG_0002.heic")
        let finding = try sandbox.appData(photo, confirmed: true, app: "Photos", bundleIDs: ["com.apple.Photos"])

        let receipt = await sandbox.executor(managedData: sandbox.managedData).execute(PlanBuilder.plan(for: [finding], spaceBefore: nil))

        #expect(receipt.items.map(\.outcome) == [.skipped(.protected)])
        #expect(sandbox.exists(photo))
    }
}
