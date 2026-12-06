import Darwin
import FileSystemKit
import Foundation
import Persistence
import RakerModel
import Testing
@testable import CleanEngine

/// Moves items into a folder instead of the real Trash.
private struct FolderTrash: TrashService {
    let folder: String

    func moveToTrash(_ path: String) throws -> String {
        let destination = folder + "/" + UUID().uuidString + "-" + (path as NSString).lastPathComponent
        try FileManager.default.moveItem(atPath: path, toPath: destination)
        return destination
    }

    func restore(_ trashedPath: String, to originalPath: String) throws {
        try FileManager.default.moveItem(atPath: trashedPath, toPath: originalPath)
    }
}

private struct FakeApps: AppDirectory {
    var running: Set<String> = []
    func installedApp(bundleID: String) -> InstalledApp? { nil }
    func isRunning(bundleID: String) -> Bool { running.contains(bundleID) }
}

/// Another process replaces an item while the executor asks whether its app is running,
/// which happens after the item was first found unchanged.
private final class RacingApps: AppDirectory, @unchecked Sendable {
    private let lock = NSLock()
    private var race: (() -> Void)?

    init(race: @escaping () -> Void) { self.race = race }

    func installedApp(bundleID: String) -> InstalledApp? { nil }

    func isRunning(bundleID: String) -> Bool {
        lock.lock()
        let pending = race
        race = nil
        lock.unlock()
        pending?()
        return false
    }
}

private struct SyncedFiles: CloudFileChecking {
    var paths: Set<String>
    var unreadable: Set<String> = []
    func status(of path: String) -> CloudStatus {
        paths.contains(path) ? .synced : unreadable.contains(path) ? .unknown : .local
    }
}

private struct BrokenJournal: CleanupJournaling {
    let failsInitially: Bool
    private struct DiskFull: Error {}
    func save(_ receipt: CleanupReceipt) throws { if failsInitially { throw DiskFull() } }
    func record(_ item: ExecutedItem, cleanupID: UUID, position: Int) throws { throw DiskFull() }
    func finish(_ receipt: CleanupReceipt) throws { throw DiskFull() }
}

/// A fake home with caches, plus a folder that plays the Trash.
private struct Sandbox {
    let root: String
    var home: String { root + "/home" }
    var trash: String { root + "/Trash" }

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-clean-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try FileStatus.resolvedPath(base.path)
        try FileManager.default.createDirectory(atPath: trash, withIntermediateDirectories: true)
    }

    func file(_ relative: String, bytes: Int = 10_000) throws -> String {
        let path = home + "/" + relative
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: bytes).write(to: URL(fileURLWithPath: path))
        return path
    }

    func finding(_ path: String, safety: SafetyLevel = .regenerable, constraints: [Constraint] = []) throws -> Finding {
        let identity = try FileStatus.of(path).identity
        return Finding(
            id: "test:\(path)",
            subject: .file(FileRef(path: path, identity: identity)),
            category: "caches.apps",
            safety: safety,
            size: SizeEstimate(logical: identity.size, allocated: identity.size, reclaimable: identity.size),
            evidence: [.rule(id: "test")],
            explanation: "Test item",
            constraints: constraints,
            preselected: safety == .regenerable
        )
    }

    func executor(running: Set<String> = [], journal: JournalStore? = nil,
                  exclusions: [String] = [], locked: [String] = []) -> CleanupExecutor {
        CleanupExecutor(homeDirectory: home, exclusions: exclusions, lockedOriginals: locked, trash: FolderTrash(folder: trash),
                        apps: FakeApps(running: running), journal: journal ?? (try! JournalStore.inMemory()), volumePath: root)
    }

    func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: root)
    }
}

@Suite("CleanupExecutor")
struct CleanupExecutorTests {
    @Test("A duplicate's kept copy cannot be removed inside another staged folder")
    func keeperInsideStagedFolder() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let keeper = try sandbox.file("Library/Caches/original/keep.bin")
        let copy = try sandbox.file("Library/Caches/copy.bin")
        var duplicate = try sandbox.finding(copy)
        duplicate.evidence = [.duplicateOf(path: keeper, identity: try FileStatus.of(keeper).identity)]
        let folder = try sandbox.finding(sandbox.home + "/Library/Caches/original")
        // The copy comes first: checking only after the folder disappears would be too late.
        let plan = PlanBuilder.plan(for: [duplicate, folder], deleteRegenerable: false, spaceBefore: nil)
        let receipt = await sandbox.executor().execute(plan)
        #expect(receipt.items.first?.outcome == .skipped(.lastCopy))
        #expect(sandbox.exists(copy))
    }

    @Test("A kept copy inside a staged folder stays, however its path is spelled")
    func keeperSpellings() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let composed = "Orig\u{00ED}nal"
        let decomposed = "Origi\u{0301}nal"
        let keeper = try sandbox.file("Library/Caches/\(composed)/keep.bin")
        let copy = try sandbox.file("Library/Caches/copy.bin")
        try FileManager.default.createDirectory(atPath: sandbox.home + "/Library/Caches/Other", withIntermediateDirectories: true)
        let folder = try sandbox.finding(sandbox.home + "/Library/Caches/\(composed)")
        let withoutPrivate = sandbox.root.hasPrefix("/private/") ? String(sandbox.root.dropFirst("/private".count)) : sandbox.root
        let spellings = [
            keeper,
            sandbox.home + "/Library/Caches/\(decomposed)/keep.bin",
            sandbox.home + "/LIBRARY/caches/\(composed.uppercased())/KEEP.BIN",
            sandbox.home + "/Library//Caches/./\(composed)/keep.bin",
            sandbox.home + "/Library/Caches/Other/../\(composed)/keep.bin",
            "/System/Volumes/Data" + keeper,
            withoutPrivate + "/home/Library/Caches/\(composed)/keep.bin",
        ]
        let executor = sandbox.executor()
        for spelling in spellings {
            #expect(sandbox.exists(spelling), "\(spelling) should name the kept copy")
            var duplicate = try sandbox.finding(copy)
            duplicate.evidence = [.duplicateOf(path: spelling, identity: try FileStatus.of(keeper).identity)]
            #expect(executor.preview(PlanBuilder.plan(for: [duplicate, folder], deleteRegenerable: false, spaceBefore: nil))
                == [.lastCopy, nil], "kept copy spelled \(spelling)")
            #expect(executor.preview(PlanBuilder.plan(for: [folder, duplicate], deleteRegenerable: false, spaceBefore: nil))
                == [nil, .lastCopy], "kept copy spelled \(spelling)")
        }

        // A staged folder that only shares the start of the name doesn't hold the kept copy.
        try sandbox.file("Library/Caches/Orig/other.bin")
        var duplicate = try sandbox.finding(copy)
        duplicate.evidence = [.duplicateOf(path: keeper, identity: try FileStatus.of(keeper).identity)]
        let prefix = try sandbox.finding(sandbox.home + "/Library/Caches/Orig")
        #expect(executor.preview(PlanBuilder.plan(for: [duplicate, prefix], deleteRegenerable: false, spaceBefore: nil)) == [nil, nil])
    }

    @Test("A staged symlink stands for the link, not for the folder it points to")
    func stagedSymlinkToKeeperFolder() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let keeper = try sandbox.file("Library/Caches/original/keep.bin")
        let copy = try sandbox.file("Library/Caches/copy.bin")
        let link = sandbox.home + "/Library/Caches/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: sandbox.home + "/Library/Caches/original")
        var duplicate = try sandbox.finding(copy)
        duplicate.evidence = [.duplicateOf(path: keeper, identity: try FileStatus.of(keeper).identity)]
        let plan = PlanBuilder.plan(for: [duplicate, try sandbox.finding(link)], deleteRegenerable: false, spaceBefore: nil)
        // Removing the link would leave the kept copy alone, so the duplicate may go; the link itself is never acted on.
        let receipt = await sandbox.executor().execute(plan)
        guard case .movedToTrash = receipt.items[0].outcome else {
            Issue.record("The duplicate should go to the Trash, not \(receipt.items[0].outcome)")
            return
        }
        #expect(receipt.items[1].outcome == .skipped(.changedSinceScan))
        #expect(sandbox.exists(keeper) && sandbox.exists(link) && !sandbox.exists(copy))
    }

    @Test("Checking kept copies takes time in proportion to the plan, not its square")
    func keeperCheckScales() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        var findings: [Finding] = []
        for index in 0 ..< 8_000 {
            let keeper = try sandbox.file("Library/Caches/kept/\(index).bin", bytes: 0)
            var duplicate = try sandbox.finding(try sandbox.file("Library/Caches/copies/\(index).bin", bytes: 0))
            duplicate.evidence = [.duplicateOf(path: keeper, identity: try FileStatus.of(keeper).identity)]
            findings.append(duplicate)
        }
        let executor = sandbox.executor()
        // The fastest of three previews, so a moment of load on a shared machine doesn't decide
        // the outcome.
        func preview(first count: Int) -> Duration {
            let plan = PlanBuilder.plan(for: Array(findings.prefix(count)), deleteRegenerable: false, spaceBefore: nil)
            var fastest: Duration?
            for _ in 0 ..< 3 {
                var checks: [SkipReason?] = []
                let elapsed = ContinuousClock().measure { checks = executor.preview(plan) }
                #expect(checks.allSatisfy { $0 == nil })
                fastest = min(fastest ?? elapsed, elapsed)
            }
            return fastest ?? .zero
        }
        // Compare two plan sizes on the same machine rather than against a fixed time, which a
        // slower Mac misses even in linear time. Eight times the items take about eight times as
        // long; comparing every kept copy with every staged path took about 30 times as long.
        let small = preview(first: 1_000)
        let large = preview(first: 8_000)
        #expect(large < small * 16, "1,000 items took \(small), 8,000 items \(large)")
    }

    @Test("Two copies that name each other as the one to keep both stay")
    func mutualKeepers() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let first = try sandbox.file("Library/Caches/first.bin")
        let second = try sandbox.file("Library/Caches/second.bin")
        var a = try sandbox.finding(first)
        a.evidence = [.duplicateOf(path: second, identity: try FileStatus.of(second).identity)]
        var b = try sandbox.finding(second)
        b.evidence = [.duplicateOf(path: first, identity: try FileStatus.of(first).identity)]
        let receipt = await sandbox.executor().execute(PlanBuilder.plan(for: [a, b], deleteRegenerable: false, spaceBefore: nil))
        #expect(receipt.items.map(\.outcome) == [.skipped(.lastCopy), .skipped(.lastCopy)])
        #expect(sandbox.exists(first) && sandbox.exists(second))
    }

    @Test("Live cloud metadata protects a file even when the scanned finding has no sync constraint")
    func becameSynced() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let path = try sandbox.file("Library/Caches/synced.bin")
        let finding = try sandbox.finding(path)
        let executor = CleanupExecutor(homeDirectory: sandbox.home, trash: FolderTrash(folder: sandbox.trash),
                                       apps: FakeApps(), journal: try JournalStore.inMemory(), volumePath: sandbox.root,
                                       cloudFiles: SyncedFiles(paths: [path]))
        for permanent in [false, true] {
            let plan = PlanBuilder.plan(for: [finding], deleteRegenerable: permanent, spaceBefore: nil)
            #expect(executor.preview(plan) == [.synced])
            let receipt = await executor.execute(plan)
            #expect(receipt.items.map(\.outcome) == [.skipped(.synced)])
            #expect(sandbox.exists(path))
        }
    }

    @Test("An item replaced while the executor checks it is left alone")
    func replacedDuringChecks() async throws {
        for permanent in [true, false] {
            let sandbox = try Sandbox()
            defer { sandbox.remove() }
            let path = try sandbox.file("Library/Caches/com.example/cache.bin")
            let newer = try sandbox.file("Library/Caches/com.example/newer.bin", bytes: 10_000)
            let finding = try sandbox.finding(path, safety: permanent ? .regenerable : .review,
                                              constraints: [.requiresQuit(bundleID: "com.example")])
            // The app saves a new version over the item, as an atomic save does.
            let apps = RacingApps { _ = rename(newer, path) }
            let executor = CleanupExecutor(homeDirectory: sandbox.home, trash: FolderTrash(folder: sandbox.trash), apps: apps,
                                           journal: try JournalStore.inMemory(), volumePath: sandbox.root)
            let plan = PlanBuilder.plan(for: [finding], deleteRegenerable: permanent, spaceBefore: nil)
            let receipt = await executor.execute(plan)
            #expect(receipt.items.map(\.outcome) == [.skipped(.changedSinceScan)], "permanent: \(permanent)")
            #expect(sandbox.exists(path), "the newer item must stay, permanent: \(permanent)")
            #expect((try? FileManager.default.contentsOfDirectory(atPath: sandbox.trash))?.isEmpty == true)
        }
    }

    @Test("A cloud status that can't be read counts as synced")
    func unreadableCloudStatus() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let path = try sandbox.file("Library/Caches/unknown.bin")
        let finding = try sandbox.finding(path)
        let executor = CleanupExecutor(homeDirectory: sandbox.home, trash: FolderTrash(folder: sandbox.trash),
                                       apps: FakeApps(), journal: try JournalStore.inMemory(), volumePath: sandbox.root,
                                       cloudFiles: SyncedFiles(paths: [], unreadable: [path]))
        for permanent in [false, true] {
            let plan = PlanBuilder.plan(for: [finding], deleteRegenerable: permanent, spaceBefore: nil)
            #expect(executor.preview(plan) == [.synced])
            let receipt = await executor.execute(plan)
            #expect(receipt.items.map(\.outcome) == [.skipped(.synced)])
            #expect(sandbox.exists(path))
        }
    }

    @Test("Restore never puts back something else that later took the item's place in the Trash")
    func trashPathReused() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let original = try sandbox.file("Library/Caches/report.pdf", bytes: 100)
        let journal = try JournalStore.inMemory()
        let plan = PlanBuilder.plan(for: [try sandbox.finding(original)], deleteRegenerable: false, spaceBefore: nil)
        let receipt = await sandbox.executor(journal: journal).execute(plan)
        let item = try #require(receipt.items.first)
        guard case .movedToTrash(let trashPath) = item.outcome else { Issue.record("Expected a Trash move"); return }
        // The Trash is emptied, and later an unrelated file with the same name is trashed in Finder.
        try FileManager.default.removeItem(atPath: trashPath)
        try Data(repeating: 0xBB, count: 10).write(to: URL(fileURLWithPath: trashPath))

        #expect(Restorer.missingTrashItems(in: [receipt]) == [item.id])
        #expect(Restorer(trash: FolderTrash(folder: sandbox.trash), journal: journal).restore(item) == .notInTrash)
        #expect(!sandbox.exists(original))
        #expect(sandbox.exists(trashPath))
        // History keeps the identity, so the same holds after a relaunch.
        let saved = try #require(try journal.receipt(id: receipt.id)?.items.first)
        #expect(Restorer(trash: FolderTrash(folder: sandbox.trash), journal: journal).restore(saved) == .notInTrash)
    }

    @Test("A cleanup that's still running offers nothing to put back")
    func runningCleanupNotRestorable() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let original = try sandbox.file("Library/Caches/report.pdf")
        let trashed = sandbox.trash + "/report.pdf"
        let journal = try JournalStore.inMemory()
        let id = UUID()
        let pending = ExecutedItem(findingID: "report", path: original, destination: .trash,
                                   size: SizeEstimate(logical: 1, allocated: 1, reclaimable: 1), outcome: .interrupted)
        try journal.save(CleanupReceipt(id: id, startedAt: Date(), finishedAt: Date(), items: [pending],
                                        spaceBefore: nil, spaceAfter: nil))
        // The cleanup moved the item and recorded it, and is still working on the rest.
        try FileManager.default.moveItem(atPath: original, toPath: trashed)
        var moved = pending
        moved.outcome = .movedToTrash(trashPath: trashed)
        try journal.record(moved, cleanupID: id, position: 0)

        let restorer = Restorer(trash: FolderTrash(folder: sandbox.trash), journal: journal)
        let running = try #require(try journal.receipt(id: id))
        _ = restorer.restoreAll(in: running)
        #expect(sandbox.exists(trashed) && !sandbox.exists(original))

        try journal.finish(CleanupReceipt(id: id, startedAt: running.startedAt, finishedAt: Date(), items: [moved],
                                          spaceBefore: nil, spaceAfter: nil))
        let finished = try #require(try journal.receipt(id: id))
        #expect(restorer.restoreAll(in: finished)[moved.id] == .restored)
        #expect(sandbox.exists(original))
    }

    @Test("A missing Trash item expires, while a permission denial stays recoverable")
    func trashAvailability() async throws {
        let sandbox = try Sandbox()
        defer { chmod(sandbox.trash, 0o755); sandbox.remove() }
        let path = try sandbox.file("Library/Caches/trash-test.bin")
        let journal = try JournalStore.inMemory()
        let plan = PlanBuilder.plan(for: [try sandbox.finding(path)], deleteRegenerable: false, spaceBefore: nil)
        let receipt = await sandbox.executor(journal: journal).execute(plan)
        let item = try #require(receipt.items.first)
        let restorer = Restorer(trash: FolderTrash(folder: sandbox.trash), journal: journal)
        chmod(sandbox.trash, 0)
        #expect(Restorer.missingTrashItems(in: [receipt]).isEmpty)
        if case .failed = restorer.restore(item) {} else { Issue.record("A privacy denial must not be treated as an emptied Trash") }
        chmod(sandbox.trash, 0o755)
        guard case .movedToTrash(let trashPath) = item.outcome else { Issue.record("Expected a Trash move"); return }
        try FileManager.default.removeItem(atPath: trashPath)
        #expect(Restorer.missingTrashItems(in: [receipt]) == [item.id])
        #expect(restorer.restore(item) == .notInTrash)
    }

    @Test("Cleanup refuses to remove anything without a writable journal")
    func journalRequired() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let path = try sandbox.file("Library/Caches/cache.bin")
        let plan = PlanBuilder.plan(for: [try sandbox.finding(path)], deleteRegenerable: true, spaceBefore: nil)
        for journal: (any CleanupJournaling)? in [nil, BrokenJournal(failsInitially: true)] {
            let executor = CleanupExecutor(homeDirectory: sandbox.home, trash: FolderTrash(folder: sandbox.trash),
                                           apps: FakeApps(), journal: journal, volumePath: sandbox.root)
            let receipt = await executor.execute(plan)
            #expect(receipt.items.first?.outcome == .failed(.journalUnavailable))
            #expect(sandbox.exists(path))
        }
    }

    @Test("A cleanup waits briefly for another process writing to the database")
    func busyDatabase() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let database = sandbox.root + "/raker.sqlite"
        let journal = try JournalStore.open(at: URL(fileURLWithPath: database))
        let path = try sandbox.file("Library/Caches/cache.bin")
        let plan = PlanBuilder.plan(for: [try sandbox.finding(path)], deleteRegenerable: true, spaceBefore: nil)

        // Another process, such as the raker CLI, holds the write lock for a moment.
        let sqlite = Process()
        sqlite.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        sqlite.arguments = [database]
        let input = Pipe()
        let output = Pipe()
        sqlite.standardInput = input
        sqlite.standardOutput = output
        try sqlite.run()
        input.fileHandleForWriting.write(Data("BEGIN IMMEDIATE;\nSELECT 'locked';\n".utf8))
        var printed = ""
        while !printed.contains("locked") {
            let data = output.fileHandleForReading.availableData
            guard !data.isEmpty else { break }
            printed += String(decoding: data, as: UTF8.self)
        }
        #expect(printed.contains("locked"))
        let writer = input.fileHandleForWriting
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(800)) {
            writer.write(Data("COMMIT;\n.quit\n".utf8))
        }

        let receipt = await sandbox.executor(journal: journal).execute(plan)
        sqlite.waitUntilExit()
        #expect(receipt.items.map(\.outcome) == [.deleted])
        #expect(!sandbox.exists(path))
    }

    @Test("A journal failure after one item stops the plan before any more removals")
    func journalFailureStopsPlan() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let first = try sandbox.file("Library/Caches/first.bin")
        let second = try sandbox.file("Library/Caches/second.bin")
        let plan = PlanBuilder.plan(for: [try sandbox.finding(first), try sandbox.finding(second)],
                                    deleteRegenerable: true, spaceBefore: nil)
        let executor = CleanupExecutor(homeDirectory: sandbox.home, trash: FolderTrash(folder: sandbox.trash), apps: FakeApps(),
                                       journal: BrokenJournal(failsInitially: false), volumePath: sandbox.root)
        let receipt = await executor.execute(plan)
        #expect(receipt.items.map(\.outcome) == [.deleted, .failed(.journalUnavailable)])
        #expect(!sandbox.exists(first))
        #expect(sandbox.exists(second))
    }

    @Test("Deletes regenerable items, trashes the rest, and records a receipt")
    func executesPlan() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let cache = try sandbox.file("Library/Caches/com.example.App/data.bin")
        let review = try sandbox.file("Library/Caches/ms-playwright/browser.bin")
        let journal = try JournalStore.inMemory()
        let plan = PlanBuilder.plan(
            for: [try sandbox.finding(cache), try sandbox.finding(review, safety: .review)],
            deleteRegenerable: true, spaceBefore: nil
        )

        let receipt = await sandbox.executor(journal: journal).execute(plan)

        #expect(receipt.deleted.count == 1)
        #expect(receipt.movedToTrash.count == 1)
        #expect(!sandbox.exists(cache))
        #expect(!sandbox.exists(review))
        guard case .movedToTrash(let trashPath) = receipt.items[1].outcome else {
            Issue.record("expected the review item in the Trash")
            return
        }
        #expect(trashPath.hasPrefix(sandbox.trash))
        #expect(try journal.receipt(id: receipt.id)?.items.count == 2)
    }

    @Test("Skips items that changed, disappeared or became symlinks since the scan")
    func identityChecks() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let changed = try sandbox.file("Library/Caches/changed.bin")
        let missing = try sandbox.file("Library/Caches/missing.bin")
        _ = try sandbox.file("Library/Caches/swapped/inner.bin")
        let findings = [
            try sandbox.finding(changed),
            try sandbox.finding(missing),
            try sandbox.finding(sandbox.home + "/Library/Caches/swapped"),
        ]
        try Data(repeating: 0x41, count: 99).write(to: URL(fileURLWithPath: changed))
        try FileManager.default.removeItem(atPath: missing)
        try FileManager.default.removeItem(atPath: sandbox.home + "/Library/Caches/swapped")
        let keep = try sandbox.file("Documents/keep.txt")
        try FileManager.default.createSymbolicLink(atPath: sandbox.home + "/Library/Caches/swapped", withDestinationPath: sandbox.home + "/Documents")

        let receipt = await sandbox.executor().execute(PlanBuilder.plan(for: findings, deleteRegenerable: true, spaceBefore: nil))

        #expect(receipt.items.map(\.outcome) == [
            .skipped(.changedSinceScan), .skipped(.missing), .skipped(.changedSinceScan),
        ])
        #expect(sandbox.exists(changed))
        #expect(sandbox.exists(keep))
    }

    @Test("Never removes what the safety policy protects")
    func policy() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let document = try sandbox.file("Documents/report.pdf")
        let keychain = try sandbox.file("Library/Keychains/login.keychain-db")

        let plan = PlanBuilder.plan(for: [try sandbox.finding(document), try sandbox.finding(keychain)],
                                    deleteRegenerable: true, spaceBefore: nil)
        let receipt = await sandbox.executor().execute(plan)

        #expect(receipt.items.map(\.outcome) == [.skipped(.protected), .skipped(.protected)])
        #expect(sandbox.exists(document))
        #expect(sandbox.exists(keychain))
    }

    @Test("Waits for running apps and never deletes items that need review")
    func constraints() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let running = try sandbox.file("Library/Caches/com.example.App/data.bin")
        let review = try sandbox.file("Library/Caches/review.bin")
        let plan = CleanupPlan(items: [
            PlanItem(finding: try sandbox.finding(running, constraints: [.requiresQuit(bundleID: "com.example.App")]),
                     destination: .delete),
            PlanItem(finding: try sandbox.finding(review, safety: .review), destination: .delete),
        ], spaceBefore: nil)

        let receipt = await sandbox.executor(running: ["com.example.App"]).execute(plan)

        #expect(receipt.items.map(\.outcome) == [.skipped(.appRunning(bundleID: "com.example.App")), .skipped(.unsupported)])
        #expect(sandbox.exists(running))
        #expect(sandbox.exists(review))
    }

    @Test("Never removes synced files, which would remove them on every device")
    func syncedFiles() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let iCloud = try sandbox.file("Library/Mobile Documents/com~apple~CloudDocs/report.pdf")
        let placeholder = try sandbox.file("Movies/clip.mov")
        var marked = try sandbox.finding(placeholder, safety: .review, constraints: [.synced(provider: "cloud")])
        marked.evidence = []
        var cloudFile = try sandbox.finding(iCloud, safety: .review)
        cloudFile.evidence = []
        let plan = PlanBuilder.plan(for: [cloudFile, marked], deleteRegenerable: false, spaceBefore: nil)

        let receipt = await sandbox.executor().execute(plan)

        #expect(receipt.items.map(\.outcome) == [.skipped(.synced), .skipped(.synced)])
        #expect(sandbox.exists(iCloud))
        #expect(sandbox.exists(placeholder))
    }

    @Test("Removes a duplicate only while the copy that stays is there, unchanged and kept")
    func duplicates() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let keeper = try sandbox.file("Pictures/photo.jpg")
        let copy = try sandbox.file("Downloads/photo (1).jpg")
        let keeperIdentity = try FileStatus.of(keeper).identity
        var duplicate = try sandbox.finding(copy, safety: .review)
        duplicate.evidence = [.duplicateOf(path: keeper, identity: keeperIdentity)]
        var keeperFinding = try sandbox.finding(keeper, safety: .review)
        keeperFinding.evidence = [.duplicateOf(path: copy, identity: try FileStatus.of(copy).identity)]

        // Both copies in one plan: neither may go, or no copy would remain.
        let both = await sandbox.executor().execute(PlanBuilder.plan(for: [duplicate, keeperFinding],
                                                                      deleteRegenerable: false, spaceBefore: nil))
        #expect(both.items.map(\.outcome) == [.skipped(.lastCopy), .skipped(.lastCopy)])

        // The kept copy changed since the scan.
        try Data(repeating: 0x42, count: 7).write(to: URL(fileURLWithPath: keeper))
        let changed = await sandbox.executor().execute(PlanBuilder.plan(for: [duplicate], deleteRegenerable: false, spaceBefore: nil))
        #expect(changed.items.map(\.outcome) == [.skipped(.lastCopy)])
        #expect(sandbox.exists(copy))

        // With the kept copy intact, the duplicate goes to the Trash.
        duplicate.evidence = [.duplicateOf(path: keeper, identity: try FileStatus.of(keeper).identity)]
        let done = await sandbox.executor().execute(PlanBuilder.plan(for: [duplicate], deleteRegenerable: false, spaceBefore: nil))
        #expect(done.movedToTrash.count == 1)
        #expect(sandbox.exists(keeper))
        #expect(!sandbox.exists(copy))
    }

    @Test("Never removes what the user excluded or locked as an original")
    func userRules() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let excluded = try sandbox.file("Library/Caches/keep-me/data.bin")
        let locked = try sandbox.file("Library/Caches/originals/photo.bin")
        let plan = PlanBuilder.plan(for: [try sandbox.finding(excluded), try sandbox.finding(locked)],
                                    deleteRegenerable: true, spaceBefore: nil)

        let receipt = await sandbox.executor(exclusions: [sandbox.home + "/Library/Caches/keep-me"],
                                             locked: [locked]).execute(plan)

        #expect(receipt.items.map(\.outcome) == [.skipped(.protected), .skipped(.protected)])
        #expect(sandbox.exists(excluded))
        #expect(sandbox.exists(locked))
    }

    @Test("Preview reports what would happen without changing anything")
    func preview() throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let cache = try sandbox.file("Library/Caches/a.bin")
        let document = try sandbox.file("Documents/b.txt")
        let plan = PlanBuilder.plan(for: [try sandbox.finding(cache), try sandbox.finding(document)],
                                    deleteRegenerable: true, spaceBefore: nil)

        #expect(sandbox.executor().preview(plan) == [nil, .protected])
        #expect(sandbox.exists(cache))
    }

    @Test("Restores trashed items once, and never over something new")
    func restore() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let first = try sandbox.file("Library/Caches/first.bin")
        let second = try sandbox.file("Library/Caches/second.bin")
        let journal = try JournalStore.inMemory()
        let plan = PlanBuilder.plan(for: [try sandbox.finding(first), try sandbox.finding(second)],
                                    deleteRegenerable: false, spaceBefore: nil)
        let receipt = await sandbox.executor(journal: journal).execute(plan)
        _ = try sandbox.file("Library/Caches/second.bin", bytes: 5)  // something new took its place

        let restorer = Restorer(trash: FolderTrash(folder: sandbox.trash), journal: journal)
        let outcomes = restorer.restoreAll(in: receipt)

        #expect(outcomes[receipt.items[0].id] == .restored)
        #expect(outcomes[receipt.items[1].id] == .originalLocationTaken)
        #expect(sandbox.exists(first))
        let saved = try #require(try journal.receipt(id: receipt.id))
        #expect(saved.items[0].restoredAt != nil)
        #expect(restorer.restore(saved.items[0]) == .notRestorable)
    }
}
