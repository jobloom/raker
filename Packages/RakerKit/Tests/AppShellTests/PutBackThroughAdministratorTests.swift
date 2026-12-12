import CleanEngine
import Darwin
import FileSystemKit
import Foundation
import Persistence
import RakerModel
import SafetyPolicy
import Testing

@testable import AppShell

/// Privileges that never switch: the stand-in disk's items are the test's own.
private struct StandInPrivileges: PrivilegeSwitching {
    var canActAsRoot: Bool { true }
    func asRoot<T>(_ body: () throws -> T) rethrows -> T { try body() }
}

/// Answers root commands instead of macOS's administrator prompt, and records each one. Asked to
/// run, it puts the cleanup back as `raker root restore` does, with `RootOperations` on the
/// stand-in disk.
final class FakeRootCommands: RootCommandRunning, @unchecked Sendable {
    let executable = "/Applications/Raker.app/Contents/Helpers/raker"
    private let lock = NSLock()
    private var received: [(arguments: [String], prompt: String)] = []
    private let answer: @Sendable ([String]) -> (run: AdministratorRun, output: String)

    init(_ answer: @escaping @Sendable ([String]) -> (run: AdministratorRun, output: String)) {
        self.answer = answer
    }

    var calls: [(arguments: [String], prompt: String)] { lock.withLock { received } }

    func runCommand(_ arguments: [String], prompt: String) -> (run: AdministratorRun, output: String) {
        lock.withLock { received.append((arguments, prompt)) }
        return answer(arguments)
    }
}

/// A folder standing in for the disk, with a cleanup whose items are in the person's Trash: one a
/// root removal moved out of /Library/Caches, and one of the person's own caches.
private struct Setup {
    let root: String
    let fileSystem: RootFileSystem
    let journal: JournalStore
    let receipt: CleanupReceipt
    /// A user ID that owns nothing here, so the system item isn't the person's.
    let otherUID: uid_t = getuid() &+ 1_000

    var systemPath: String { root + "/Library/Caches/com.example.system" }
    var ownPath: String { root + "/Users/alex/Library/Caches/own.cache" }
    var trash: String { root + "/Users/alex/.Trash" }

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-putback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try FileStatus.resolvedPath(base.path)
        fileSystem = try RootFileSystem(standingInAt: root)
        journal = try JournalStore.inMemory()
        for folder in ["/Library/Caches", "/Users/alex/.Trash", "/Users/alex/Library/Caches", "/Users/alex/.Trash/com.example.system"] {
            try FileManager.default.createDirectory(atPath: root + folder, withIntermediateDirectories: true)
        }
        try Data(repeating: 0x5A, count: 4_000).write(to: URL(fileURLWithPath: root + "/Users/alex/.Trash/com.example.system/blob"))
        try Data(repeating: 0x5A, count: 2_000).write(to: URL(fileURLWithPath: root + "/Users/alex/.Trash/own.cache"))
        let disk = root
        func trashed(_ path: String, as name: String) throws -> ExecutedItem {
            let inTrash = disk + "/Users/alex/.Trash/" + name
            let status = try FileStatus.of(inTrash)
            return ExecutedItem(findingID: "test:" + name, path: path, destination: .trash,
                                size: SizeEstimate(logical: 4_000, allocated: 4_096, reclaimable: 4_096),
                                outcome: .movedToTrash(trashPath: inTrash),
                                trashedIdentity: ItemIdentity(device: status.device, inode: status.inode))
        }
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        let items = [try trashed(disk + "/Library/Caches/com.example.system", as: "com.example.system"),
                     try trashed(disk + "/Users/alex/Library/Caches/own.cache", as: "own.cache")]
        let receipt = CleanupReceipt(id: UUID(), startedAt: started, finishedAt: started, items: items, spaceBefore: nil, spaceAfter: nil)
        try journal.save(receipt)
        try journal.finish(receipt)
        self.receipt = try #require(try journal.receipt(id: receipt.id))
    }

    /// `raker root restore` on the stand-in disk, recording in the same journal.
    func restoringAsRoot() -> FakeRootCommands {
        let operations = RootOperations(
            fileSystem: fileSystem, person: RootPerson(uid: getuid(), gid: getgid(), name: "alex", home: "/Users/alex"),
            privileges: StandInPrivileges(), journal: journal, policy: SafetyPolicy(homeDirectory: root + "/Users/alex"))
        return FakeRootCommands { arguments in
            guard let id = arguments.last.flatMap(UUID.init(uuidString:)) else { return (.ran(succeeded: false, message: "no ID"), "") }
            let report = operations.restore(cleanupID: id, dryRun: false)
            return (.ran(succeeded: report.problem == nil, message: ""), "")
        }
    }

    @MainActor
    func model(_ administrator: (any RootCommandRunning)?, personUID: uid_t? = nil) -> PutBackModel {
        PutBackModel(journal: journal, administrator: administrator, personUID: personUID ?? otherUID, rootFileSystem: fileSystem)
    }

    func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: root)
    }
}

@Suite("Putting items back into system folders")
@MainActor
struct PutBackThroughAdministratorTests {
    @Test("Items a root removal moved go back through raker root restore after one prompt; the person's own go back as them")
    func goesBackAsRoot() async throws {
        let setup = try Setup()
        defer { setup.remove() }
        let administrator = setup.restoringAsRoot()
        let model = setup.model(administrator)
        await model.start(setup.receipt)

        let summary = try #require(model.lastSummary)
        #expect(summary.restored == 2)
        #expect(summary.administratorCancelled == 0 && summary.systemFailed == 0 && summary.failed == 0)
        #expect(administrator.calls.count == 1)
        #expect(administrator.calls.first?.arguments
            == ["root", "restore", "--yes", "--user", String(setup.otherUID), setup.receipt.id.uuidString])
        #expect(administrator.calls.first?.prompt.contains("put back 1 item into system folders") == true)
        #expect(setup.exists(setup.systemPath + "/blob"))
        #expect(setup.exists(setup.ownPath))
        #expect(!setup.exists(setup.trash + "/com.example.system") && !setup.exists(setup.trash + "/own.cache"))
        let saved = try #require(try setup.journal.receipt(id: setup.receipt.id))
        #expect(saved.items.allSatisfy { $0.restoredAt != nil })
        #expect(summary.message == "2 items put back.")
    }

    @Test("A cancelled prompt leaves the system items in the Trash, and says why")
    func cancelledPrompt() async throws {
        let setup = try Setup()
        defer { setup.remove() }
        let administrator = FakeRootCommands { _ in (.cancelled, "") }
        let model = setup.model(administrator)
        await model.start(setup.receipt)
        let summary = try #require(model.lastSummary)
        #expect(summary.restored == 1)
        #expect(summary.administratorCancelled == 1)
        #expect(setup.exists(setup.trash + "/com.example.system"))
        #expect(!setup.exists(setup.systemPath))
        #expect(summary.message.contains("1 left in the Trash: putting them back into system folders takes an administrator’s password"))
    }

    @Test("Without a way to ask, the system items stay where they are and nobody is asked")
    func noAdministrator() async throws {
        let setup = try Setup()
        defer { setup.remove() }
        let model = setup.model(nil)
        await model.start(setup.receipt)
        let summary = try #require(model.lastSummary)
        #expect(summary.restored == 1)
        #expect(summary.administratorUnavailable == 1)
        #expect(setup.exists(setup.trash + "/com.example.system"))
        #expect(summary.message.contains("`sudo raker root restore` puts them back"))
    }

    @Test("When something else is where a system item was, nothing is asked and it stays in the Trash")
    func placeTaken() async throws {
        let setup = try Setup()
        defer { setup.remove() }
        try Data("new".utf8).write(to: URL(fileURLWithPath: setup.systemPath))
        let administrator = setup.restoringAsRoot()
        let model = setup.model(administrator)
        await model.start(setup.receipt)
        let summary = try #require(model.lastSummary)
        #expect(administrator.calls.isEmpty)
        #expect(summary.systemPlaceTaken == 1)
        #expect(summary.restored == 1)
        #expect(setup.exists(setup.trash + "/com.example.system"))
        #expect((try? Data(contentsOf: URL(fileURLWithPath: setup.systemPath))) == Data("new".utf8))
    }

    @Test("An item root didn't put back counts as such, never as put back")
    func rootDidntPutItBack() async throws {
        let setup = try Setup()
        defer { setup.remove() }
        let administrator = FakeRootCommands { _ in (.ran(succeeded: false, message: "It stopped."), "") }
        let model = setup.model(administrator)
        await model.start(setup.receipt)
        let summary = try #require(model.lastSummary)
        #expect(summary.systemFailed == 1)
        #expect(summary.restored == 1)
        #expect(setup.exists(setup.trash + "/com.example.system"))
    }

    @Test("What the person may put back themselves, even in a system folder, goes back as them, without asking")
    func ownItemsStayTheirs() async throws {
        let setup = try Setup()
        defer { setup.remove() }
        let administrator = setup.restoringAsRoot()
        // As the person who owns the stand-in disk: the item in the Trash and its folder are theirs.
        let model = setup.model(administrator, personUID: getuid())
        await model.start(setup.receipt)
        #expect(administrator.calls.isEmpty)
        #expect(model.lastSummary?.restored == 2)
        #expect(setup.exists(setup.systemPath + "/blob"))
    }

    @Test("The receipt can say beforehand how many items go back through an administrator")
    func countsBeforehand() async throws {
        let setup = try Setup()
        defer { setup.remove() }
        let model = setup.model(nil)
        await model.countItemsForAdministrator(in: setup.receipt)
        #expect(model.administratorItems[setup.receipt.id] == 1)
        let own = setup.model(nil, personUID: getuid())
        await own.countItemsForAdministrator(in: setup.receipt)
        #expect(own.administratorItems[setup.receipt.id] == 0)
        // Only items in folders root removals take from ever go to an administrator.
        let item = try #require(setup.receipt.items.last)
        #expect(!PutBackModel.goesBackThroughAdministrator(item, personUID: setup.otherUID, fileSystem: setup.fileSystem))
    }
}
