import FileSystemKit
import Foundation
import Persistence
import RakerModel
import SafetyPolicy
import Synchronization
import Testing
@testable import CleanEngine

/// Moves items into the sandbox's Trash folder, and adds a rule once the first one is there, as
/// if the person excluded something while the cleanup ran.
private final class RuleAddingTrash: TrashService, Sendable {
    let trash: FolderTrash
    let added = Mutex(false)
    let addRule: @Sendable () -> Void

    init(folder: String, addRule: @escaping @Sendable () -> Void) {
        trash = FolderTrash(folder: folder)
        self.addRule = addRule
    }

    func moveToTrash(_ path: String) throws -> String {
        let moved = try trash.moveToTrash(path)
        if added.withLock({ added in defer { added = true }; return !added }) { addRule() }
        return moved
    }
}

private struct RulesUnreadable: Error {}

extension Sandbox {
    /// The rule pack's Trice, Gosmos, Music and Photos entries, for this sandbox's home folder.
    var heldManagedData: [ManagedLocation] {
        managedData + [
            ManagedLocation(id: "gosmos.progress", title: "Gosmos's learning progress", app: "Gosmos",
                            bundleIDs: ["app.gosmos.Gosmos"], paths: [home + "/Library/Application Support/Gosmos/learner.sqlite*"],
                            explanation: "Gosmos's progress."),
            ManagedLocation(id: "music.library", title: "Music library", app: "Music", bundleIDs: ["com.apple.Music"],
                            paths: [home + "/Music/Music"], extensions: ["musiclibrary"], explanation: "Music."),
        ]
    }

    /// An executor that reads the person's rules from `database` before each item, as the app and
    /// `raker clean` do.
    func executor(readingRulesFrom database: AppDatabase, trash: (any TrashService)? = nil,
                  exclusions: [String] = [], locked: [String] = []) -> CleanupExecutor {
        let store = database.userRules
        return CleanupExecutor(homeDirectory: home, exclusions: exclusions, lockedOriginals: locked,
                               managedData: heldManagedData, currentRules: { try store.all() },
                               trash: trash ?? FolderTrash(folder: self.trash), apps: FakeApps(),
                               journal: database.journal, volumePath: root)
    }
}

/// L4 and L5: plan validation and the check right before removal refuse a folder holding what the
/// person keeps, with a reason naming it, and see a rule added after the item was chosen.
@Suite("Cleaning folders that hold what the person keeps")
struct HeldItemsExecutorTests {
    @Test("Plan validation refuses a folder holding an excluded or locked item, and says which")
    func validation() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let excluded = try sandbox.file("Projects/site/.env", bytes: 100)
        let original = try sandbox.file("Pictures/Scans/2019/receipt.pdf")
        _ = try sandbox.file("Pictures/Scans/2019/other.pdf")
        let cache = try sandbox.file("Library/Caches/com.example.App/keep/state.db")
        let loose = try sandbox.file("Projects/other/notes.txt", bytes: 100)
        let executor = sandbox.executor(exclusions: [excluded, cache], locked: [original])

        let plan = PlanBuilder.plan(for: [
            try sandbox.ownFile(sandbox.home + "/Projects/site"),
            try sandbox.ownFile(sandbox.home + "/Pictures/Scans/2019"),
            // Nested: a folder two levels up holds the original too.
            try sandbox.ownFile(sandbox.home + "/Pictures/Scans"),
            // As a rule would find it: rule findings are checked the same way.
            try sandbox.finding(sandbox.home + "/Library/Caches/com.example.App"),
            try sandbox.ownFile(excluded),
            try sandbox.ownFile(original),
            try sandbox.ownFile(sandbox.home + "/Projects/other"),
        ], spaceBefore: nil)

        #expect(executor.preview(plan) == [
            .holdsExcluded(path: excluded),
            .holdsLockedOriginal(path: original),
            .holdsLockedOriginal(path: original),
            .holdsExcluded(path: cache),
            .excluded,
            .lockedOriginal,
            nil,
        ])
        #expect(SkipReason.holdsExcluded(path: excluded).explanation(appName: { $0 }) == "it holds “.env”, which you excluded")
        #expect(SkipReason.holdsLockedOriginal(path: original).explanation(appName: { $0 })
            == "it holds “receipt.pdf”, which you locked as an original")

        let receipt = await executor.execute(plan)
        #expect(receipt.items.prefix(6).allSatisfy { if case .skipped = $0.outcome { true } else { false } })
        #expect(isMovedToTrash(receipt.items[6].outcome))
        for path in [excluded, original, cache, sandbox.home + "/Pictures/Scans/2019/other.pdf"] {
            #expect(sandbox.exists(path), "\(path)")
        }
        #expect(!sandbox.exists(loose))
    }

    @Test("An exclusion or lock added after staging still stops the folder holding it")
    func ruleAddedAfterStaging() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let database = try AppDatabase.inMemory()
        let draft = try sandbox.file("Documents/Book/draft.md", bytes: 100)
        let scan = try sandbox.file("Pictures/Scans/2019/receipt.pdf")
        // Staged while nothing was excluded: the plan and its executor know no rules.
        let plan = PlanBuilder.plan(for: [try sandbox.ownFile(sandbox.home + "/Documents/Book"),
                                          try sandbox.ownFile(sandbox.home + "/Pictures/Scans")], spaceBefore: nil)
        let executor = sandbox.executor(readingRulesFrom: database)
        #expect(executor.preview(plan) == [nil, nil])

        // Then the person excludes the draft and locks the scan, in the app or with `raker exclude`.
        try database.userRules.add(UserRule(path: draft, kind: .exclude))
        try database.userRules.add(UserRule(path: scan, kind: .lockOriginal))
        #expect(executor.preview(plan) == [.holdsExcluded(path: draft), .holdsLockedOriginal(path: scan)])

        let receipt = await executor.execute(plan)
        #expect(receipt.items.map(\.outcome) == [.skipped(.holdsExcluded(path: draft)), .skipped(.holdsLockedOriginal(path: scan))])
        #expect(sandbox.exists(draft) && sandbox.exists(scan))
        #expect(sandbox.trashIsEmpty)
        // The journal says why too.
        let saved = try #require(try database.journal.receipts().first)
        #expect(saved.items.map(\.outcome) == receipt.items.map(\.outcome))
    }

    @Test("A rule added while the cleanup runs stops what's still to come")
    func ruleAddedWhileRunning() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let database = try AppDatabase.inMemory()
        let first = try sandbox.file("Downloads/first.zip")
        let kept = try sandbox.file("Downloads/Old/keep/notes.txt", bytes: 100)
        let trash = RuleAddingTrash(folder: sandbox.trash) {
            try? database.userRules.add(UserRule(path: kept, kind: .exclude))
        }
        let plan = PlanBuilder.plan(for: [try sandbox.ownFile(first), try sandbox.ownFile(sandbox.home + "/Downloads/Old")],
                                    spaceBefore: nil)

        let receipt = await sandbox.executor(readingRulesFrom: database, trash: trash).execute(plan)

        #expect(isMovedToTrash(receipt.items[0].outcome))
        #expect(receipt.items[1].outcome == .skipped(.holdsExcluded(path: kept)))
        #expect(sandbox.exists(kept))
    }

    @Test("A rule that names its item through a symlink keeps the folder holding it")
    func ruleThroughSymlink() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let real = try sandbox.file("Projects/site/.env", bytes: 100)
        try FileManager.default.createSymbolicLink(atPath: sandbox.home + "/Current",
                                                   withDestinationPath: sandbox.home + "/Projects/site")
        let throughLink = sandbox.home + "/Current/.env"
        let executor = sandbox.executor(exclusions: [throughLink])
        let plan = PlanBuilder.plan(for: [try sandbox.ownFile(sandbox.home + "/Projects/site"),
                                          try sandbox.ownFile(sandbox.home + "/Projects")], spaceBefore: nil)

        #expect(executor.preview(plan) == [.holdsExcluded(path: throughLink), .holdsExcluded(path: throughLink)])
        _ = await executor.execute(plan)
        #expect(sandbox.exists(real))
    }

    @Test("When the rules can't be read, the ones given still count")
    func unreadableRules() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let excluded = try sandbox.file("Projects/site/.env", bytes: 100)
        let executor = CleanupExecutor(homeDirectory: sandbox.home, exclusions: [excluded],
                                       currentRules: { throw RulesUnreadable() }, trash: FolderTrash(folder: sandbox.trash),
                                       apps: FakeApps(), journal: try JournalStore.inMemory(), volumePath: sandbox.root)
        let plan = PlanBuilder.plan(for: [try sandbox.ownFile(sandbox.home + "/Projects/site")], spaceBefore: nil)

        #expect(executor.preview(plan) == [.holdsExcluded(path: excluded)])
    }

    @Test("A folder holding data an app manages goes only with the person's say-so, rule findings included")
    func folderHoldingAppData() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let photos = try sandbox.file("Library/Caches/com.example.Viewer/Old.photoslibrary/database/Photos.sqlite")
        let deep = try sandbox.file("Documents/Archive/2019/Family.photoslibrary/originals/IMG.heic")
        let clip = try sandbox.file(Sandbox.trice + "/Media/clip.mp4")
        let progress = try sandbox.file("Library/Application Support/Gosmos/learner.sqlite")
        let song = try sandbox.file("Music/Music/Media/song.m4a")
        let library = try sandbox.file("Desktop/Old Mac/Music Library.musiclibrary/Library.musicdb")
        let executor = sandbox.executor(managedData: sandbox.heldManagedData)

        let plan = PlanBuilder.plan(for: [
            // A cache folder a rule found, holding a Photos library: never without asking, even
            // with permanent deletion on.
            try sandbox.finding(sandbox.home + "/Library/Caches/com.example.Viewer"),
            // Nested: a library three folders down.
            try sandbox.ownFile(sandbox.home + "/Documents/Archive"),
            // Folders holding Trice's library, Gosmos's learner.sqlite and the Music library.
            try sandbox.ownFile(sandbox.home + "/Library/Containers/com.jobloom.trice/Data/Library/Application Support"),
            try sandbox.ownFile(sandbox.home + "/Library/Application Support/Gosmos"),
            try sandbox.ownFile(sandbox.home + "/Music/Music"),
            try sandbox.ownFile(sandbox.home + "/Desktop/Old Mac"),
        ], permanentlyDeleteRebuildable: true, spaceBefore: nil)
        #expect(plan.items[0].destination == .delete)

        #expect(executor.preview(plan) == [
            .managedByApp(name: "Photos"), .managedByApp(name: "Photos"), .managedByApp(name: "Trice"),
            .managedByApp(name: "Gosmos"), .managedByApp(name: "Music"), .managedByApp(name: "Music"),
        ])
        let receipt = await executor.execute(plan)
        #expect(receipt.items.allSatisfy { if case .skipped(.managedByApp) = $0.outcome { true } else { false } })
        for path in [photos, deep, clip, progress, song, library] {
            #expect(sandbox.exists(path), "\(path)")
        }

        // Once the person confirms, the folder they chose goes, to the Trash, while the app isn't running.
        var confirmed = try sandbox.ownFile(sandbox.home + "/Documents/Archive")
        confirmed.constraints = [.managedByApp(name: "Photos", bundleIDs: ["com.apple.Photos"]), .appDataRemovalConfirmed]
        let running = await sandbox.executor(running: ["com.apple.Photos"], managedData: sandbox.heldManagedData)
            .execute(PlanBuilder.plan(for: [confirmed], spaceBefore: nil))
        #expect(running.items.map(\.outcome) == [.skipped(.appRunning(bundleID: "com.apple.Photos"))])
        let done = await executor.execute(PlanBuilder.plan(for: [confirmed], spaceBefore: nil))
        #expect(done.items.first.map { isMovedToTrash($0.outcome) } == true)
        #expect(!sandbox.exists(deep))
    }
}
