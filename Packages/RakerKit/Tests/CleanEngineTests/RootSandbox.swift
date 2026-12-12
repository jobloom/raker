import Darwin
import FileSystemKit
import Foundation
import Persistence
import RakerModel
import SafetyPolicy
import Testing
@testable import CleanEngine

/// A folder that stands in for the startup disk's root: its Library/Caches plays /Library/Caches,
/// its Users/alex the person's home and Users/alex/.Trash their Trash. Root operations act on it
/// through `RootFileSystem(standingInAt:)`, with fake privileges, so no test needs sudo, asks for a
/// password, or reaches a real system folder or the real Trash.
struct RootSandbox {
    let root: String
    let fileSystem: RootFileSystem
    let journal: JournalStore
    let privileges = FakePrivileges()

    var homeRootPath: String { "/Users/alex" }
    var home: String { root + homeRootPath }
    var trash: String { home + "/.Trash" }
    var person: RootPerson { RootPerson(uid: getuid(), gid: getgid(), name: "alex", home: homeRootPath) }

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-root-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try FileStatus.resolvedPath(base.path)
        fileSystem = try RootFileSystem(standingInAt: root)
        journal = try JournalStore.inMemory()
        for folder in ["/Library/Caches", "/Library/Logs", "/private/var/log", "/private/var/db/receipts", "/Library/LaunchDaemons",
                       "/Library/PrivilegedHelperTools", "/Library/Apple", "/System/Library", "/usr/bin", "/bin", "/sbin",
                       homeRootPath + "/.Trash", homeRootPath + "/Library/Caches"] {
            try FileManager.default.createDirectory(atPath: root + folder, withIntermediateDirectories: true)
        }
    }

    /// The disk path of a path as the root shows it.
    func disk(_ rootPath: String) -> String { root + rootPath }

    /// A file at a path as the root shows it; returns its path on disk.
    @discardableResult
    func file(_ rootPath: String, bytes: Int = 1_000) throws -> String {
        let path = disk(rootPath)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: bytes).write(to: URL(fileURLWithPath: path))
        return path
    }

    @discardableResult
    func folder(_ rootPath: String) throws -> String {
        let path = disk(rootPath)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func link(_ rootPath: String, to destination: String) throws {
        let path = disk(rootPath)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: destination)
    }

    func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    func identity(_ path: String) throws -> ItemIdentity {
        let status = try FileStatus.of(path)
        return ItemIdentity(device: status.device, inode: status.inode)
    }

    func trashContents() -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: trash)) ?? [])
    }

    func operations(
        exclusions: [String] = [], locked: [String] = [], protection: any ProtectionReading = SystemProtection(),
        journal: (any RootJournaling)?? = nil, privileges: (any PrivilegeSwitching)? = nil, runner: FakeRunner = FakeRunner(),
        mounted: [MountedVolume] = []
    ) -> RootOperations {
        RootOperations(
            fileSystem: fileSystem, person: person, runner: runner, privileges: privileges ?? self.privileges,
            protection: protection, journal: journal ?? self.journal,
            policy: SafetyPolicy(homeDirectory: home, exclusions: exclusions, lockedOriginals: locked),
            mountedVolumes: { mounted }
        )
    }

    /// Takes away any lock a test put on an item, so the folder can go.
    func remove() {
        _ = try? FileManager.default.subpathsOfDirectory(atPath: root).forEach { lchflags(root + "/" + $0, 0) }
        try? FileManager.default.removeItem(atPath: root)
    }
}

/// Privileges that never switch, but say when the operations ask to act as root, so tests can tell
/// what ran as root and what as the person.
final class FakePrivileges: PrivilegeSwitching, @unchecked Sendable {
    private let lock = NSLock()
    private var root = false
    private var sections = 0
    let canActAsRoot: Bool

    init(canActAsRoot: Bool = true) {
        self.canActAsRoot = canActAsRoot
    }

    var isRoot: Bool { lock.withLock { root } }
    var rootSections: Int { lock.withLock { sections } }

    func asRoot<T>(_ body: () throws -> T) rethrows -> T {
        lock.withLock {
            root = true
            sections += 1
        }
        defer { lock.withLock { root = false } }
        return try body()
    }
}

/// System Integrity Protection, or a lock, on the paths given, which a test can't set for real;
/// anything else as macOS says. Notes every path it's asked about.
final class MarkedProtection: ProtectionReading, @unchecked Sendable {
    private let lock = NSLock()
    private let marked: [String: ItemProtection]
    private var asked: [String] = []

    init(_ marked: [String: ItemProtection] = [:]) {
        self.marked = marked
    }

    var askedAbout: [String] { lock.withLock { asked } }

    func protection(of path: String, flags: UInt32) -> ItemProtection? {
        lock.withLock { asked.append(path) }
        return marked[path] ?? SystemProtection().protection(of: path, flags: flags)
    }
}

/// Runs nothing: answers each command as told, and records every one.
final class FakeRunner: ProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [[String]: ProcessRunner.Output] = [:]
    private var log: [ProcessRunner.Command] = []

    func answer(_ executable: String, _ arguments: [String], status: Int32 = 0, output: String = "", error: String = "") {
        lock.withLock {
            answers[[executable] + arguments] = ProcessRunner.Output(
                termination: .exited(status), standardOutput: Data(output.utf8), standardError: Data(error.utf8))
        }
    }

    var commands: [ProcessRunner.Command] { lock.withLock { log } }
    var argumentLists: [[String]] { commands.map { [$0.executable] + $0.arguments } }

    func run(_ command: ProcessRunner.Command) throws(ProcessRunner.Failure) -> ProcessRunner.Output {
        lock.withLock {
            log.append(command)
            return answers[[command.executable] + command.arguments] ?? ProcessRunner.Output(termination: .exited(0))
        }
    }
}

/// The journal, checking that nothing is written to it while the operations act as root, and
/// failing on purpose when told to.
final class WatchedJournal: RootJournaling, @unchecked Sendable {
    let store: JournalStore
    let privileges: FakePrivileges
    private let lock = NSLock()
    private var writesAsRoot = 0
    private var allowedRecords: Int?
    private var failsToSave = false
    private var failsToBegin = false

    private struct DiskFull: Error {}

    init(_ store: JournalStore, privileges: FakePrivileges, recordsBeforeFailing: Int? = nil, failsToSave: Bool = false,
         failsToBegin: Bool = false) {
        self.store = store
        self.privileges = privileges
        allowedRecords = recordsBeforeFailing
        self.failsToSave = failsToSave
        self.failsToBegin = failsToBegin
    }

    var rootWrites: Int { lock.withLock { writesAsRoot } }

    private func write() {
        if privileges.isRoot { lock.withLock { writesAsRoot += 1 } }
    }

    func save(_ receipt: CleanupReceipt) throws {
        write()
        if failsToSave { throw DiskFull() }
        try store.save(receipt)
    }

    func record(_ item: ExecutedItem, cleanupID: UUID, position: Int) throws {
        write()
        try lock.withLock {
            if let allowed = allowedRecords {
                guard allowed > 0 else { throw DiskFull() }
                allowedRecords = allowed - 1
            }
        }
        try store.record(item, cleanupID: cleanupID, position: position)
    }

    func finish(_ receipt: CleanupReceipt) throws {
        write()
        try store.finish(receipt)
    }

    func receipt(id: UUID) throws -> CleanupReceipt? { try store.receipt(id: id) }

    func markRestored(itemID: UUID, at date: Date, to path: String?) throws {
        write()
        try store.markRestored(itemID: itemID, at: date, to: path)
    }

    func beginRootAction(_ action: RootActionRecord) throws {
        write()
        if failsToBegin { throw DiskFull() }
        try store.beginRootAction(action)
    }

    func finishRootAction(_ action: RootActionRecord) throws {
        write()
        try store.finishRootAction(action)
    }
}
