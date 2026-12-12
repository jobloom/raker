import Darwin
import FileSystemKit
import Foundation
import Persistence
import RakerModel
import SafetyPolicy
import Testing
@testable import CleanEngine

/// Runs a root job as `raker root remove` would, in a folder standing in for the disk, instead of
/// asking macOS for a password: the executor's side of handing items to an administrator, with the
/// command line itself checked apart.
final class FakeAdministrator: AdministratorRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var received: [RootJob] = []
    private let answer: @Sendable (RootJob) -> AdministratorRun

    init(_ answer: @escaping @Sendable (RootJob) -> AdministratorRun) {
        self.answer = answer
    }

    var jobs: [RootJob] { lock.withLock { received } }

    func run(_ job: RootJob) -> AdministratorRun {
        lock.withLock { received.append(job) }
        return answer(job)
    }
}

@Suite("Handing root jobs to an administrator")
struct AdministratorTests {
    // MARK: The command

    @Test("The job's arguments are one each, never joined: the user, the cleanup, stopping removed jobs, an identity per item, then the items")
    func jobArguments() {
        let id = UUID()
        let job = RootJob(cleanupID: id, personUID: 501, items: [
            RootJob.Item(path: "/Library/Caches/a b", identity: ItemIdentity(device: 16_777_231, inode: 42)),
            RootJob.Item(path: "/Library/Caches/it's", identity: ItemIdentity(device: 16_777_231, inode: 43)),
        ])
        #expect(job.arguments == [
            "root", "remove", "--yes", "--user", "501", "--cleanup", id.uuidString, "--bootout",
            "--identity", "16777231:42", "--identity", "16777231:43", "--label", "-", "--label", "-",
            "--", "/Library/Caches/a b", "/Library/Caches/it's",
        ])
        #expect(job.commandLine(executable: "/Applications/Raker.app/Contents/Helpers/raker", cleanup: "<this cleanup>")
            == "/Applications/Raker.app/Contents/Helpers/raker root remove --yes --user 501 --cleanup '<this cleanup>' --bootout "
            + "--identity 16777231:42 --identity 16777231:43 --label - --label - -- '/Library/Caches/a b' '/Library/Caches/it'\\''s'")
        var leaving = job
        leaving.bootsOutJobs = false
        #expect(!leaving.arguments.contains("--bootout") && !leaving.arguments.contains("--label"))

        // A launch job's property list carries the label the person was shown; the others a "-".
        let labelled = RootJob(cleanupID: id, personUID: 501, items: [
            RootJob.Item(path: "/Library/LaunchDaemons/com.example.helper.plist", identity: ItemIdentity(device: 1, inode: 2),
                         label: "com.example.helper"),
            RootJob.Item(path: "/Library/Caches/x", identity: ItemIdentity(device: 1, inode: 3)),
        ])
        #expect(labelled.arguments == [
            "root", "remove", "--yes", "--user", "501", "--cleanup", id.uuidString, "--bootout",
            "--identity", "1:2", "--identity", "1:3", "--label", "com.example.helper", "--label", "-",
            "--", "/Library/LaunchDaemons/com.example.helper.plist", "/Library/Caches/x",
        ])
    }

    @Test("macOS's prompt runs a fixed script; the command comes as osascript's arguments, after --")
    func osascriptCommand() throws {
        let command = AdministratorPrompt.osascriptCommand(arguments: ["/app/raker", "root", "remove", "--", "/Library/Caches/x"],
                                                          prompt: "Raker needs a password.", privileged: true)
        #expect(command.executable == "/usr/bin/osascript")
        let separator = try #require(command.arguments.firstIndex(of: "--"))
        #expect(Array(command.arguments[separator...])
            == ["--", "Raker needs a password.", "/app/raker", "root", "remove", "--", "/Library/Caches/x"])
        let options = Array(command.arguments[..<separator])
        let flags = stride(from: 0, to: options.count, by: 2).map { options[$0] }
        let script = stride(from: 1, to: options.count, by: 2).map { options[$0] }
        #expect(Set(flags) == ["-e"])
        #expect(script.first == "on run argv")
        #expect(script.contains("set theCommand to theCommand & quoted form of (item i of argv) & \" \""))
        #expect(script.contains { $0.contains("with administrator privileges") })
        // Nothing of the command is in the script itself.
        #expect(!script.contains { $0.contains("/Library/Caches/x") || $0.contains("/app/raker") })
        #expect(command.timeout >= .seconds(600))
    }

    @Test("A cancelled prompt runs nothing; a failed command says what it said; a missing osascript is unavailable")
    func outcomes() {
        let job = RootJob(cleanupID: UUID(), personUID: 501, items: [])
        let runner = FakeRunner()
        let prompt = AdministratorPrompt(executable: "/app/raker", runner: runner)
        #expect(prompt.run(job) == .ran(succeeded: true, message: ""))

        let cancelling = CannedRunner(ProcessRunner.Output(termination: .exited(1),
                                                           standardError: Data("0:107: execution error: User canceled. (-128)\n".utf8)))
        #expect(AdministratorPrompt(executable: "/app/raker", runner: cancelling).run(job) == .cancelled)
        #expect(AdministratorPrompt(executable: "/app/raker", runner: cancelling).run(job).nothingRan)

        let failing = CannedRunner(ProcessRunner.Output(termination: .exited(1),
                                                        standardError: Data("0:107: execution error: Nothing was changed. (64)".utf8)))
        guard case .ran(false, let message) = AdministratorPrompt(executable: "/app/raker", runner: failing).run(job) else {
            Issue.record("not a failed run")
            return
        }
        #expect(message.contains("Nothing was changed"))
        #expect(!AdministratorPrompt(executable: "/app/raker", runner: failing).run(job).nothingRan)

        #expect(AdministratorPrompt(executable: "/app/raker", runner: CannedRunner(nil)).run(job).nothingRan)
    }

    @Test("The script quotes every argument for the shell, so none is ever read as part of the command")
    func realQuoting() throws {
        // The same script without administrator privileges, running printf as this user: nothing
        // asks for a password and nothing runs as root.
        let arguments = ["a b", "it's", "$HOME", "`id`", "x\ny", "--cleanup", "-e", "; rm -rf /tmp/never", "\"q\"", "*", ""]
        let command = AdministratorPrompt.osascriptCommand(arguments: ["/usr/bin/printf", "%s|\\n"] + arguments,
                                                          prompt: "unused", privileged: false)
        let output = try ProcessRunner().run(command)
        #expect(output.succeeded, "\(String(decoding: output.standardError, as: UTF8.self))")
        #expect(output.text == arguments.map { $0 + "|\n" }.joined() + "\n")
    }

    @Test("Only an app bundle carrying its raker can ask; anything else can't")
    func forThisApp() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-bundle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let app = base.appendingPathComponent("Raker.app")
        let helpers = app.appendingPathComponent("Contents/Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        #expect(AdministratorPrompt.forThisApp(bundle: try #require(Bundle(url: app))) == nil)
        let cli = helpers.appendingPathComponent("raker")
        try Data("#!/bin/sh\n".utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        let prompt = AdministratorPrompt.forThisApp(bundle: try #require(Bundle(url: app)))
        #expect(prompt?.executable.hasSuffix("/Raker.app/Contents/Helpers/raker") == true)
        let folder = base.appendingPathComponent("Plain")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Contents/Helpers"), withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent("Contents/Helpers/raker"))
        #expect(AdministratorPrompt.forThisApp(bundle: try #require(Bundle(url: folder))) == nil)
        // The test runner itself is no app: the executor it builds never asks for a password.
        #expect(AdministratorPrompt.forThisApp() == nil)
    }

    // MARK: The executor's side

    /// A cleanup of the person's own cache and a system cache that isn't theirs, in a sandbox where
    /// the person's user ID is one that owns nothing, so every system item needs an administrator.
    struct Setup {
        let sandbox: RootSandbox
        let ownCache: String
        let systemCache: String
        let personUID: uid_t = getuid() &+ 1_000

        init() throws {
            sandbox = try RootSandbox()
            ownCache = try sandbox.file("/Users/alex/Library/Caches/own.cache", bytes: 3_000)
            systemCache = try sandbox.file("/Library/Caches/com.example.system/blob", bytes: 5_000)
        }

        var systemFolder: String { sandbox.disk("/Library/Caches/com.example.system") }

        func finding(_ path: String) throws -> Finding {
            let identity = try FileStatus.of(path).identity
            return Finding(id: "test:\(path)", subject: .file(FileRef(path: path, identity: identity)), category: "caches.system",
                           safety: .review, size: SizeEstimate(logical: identity.size, allocated: identity.size, reclaimable: identity.size),
                           explanation: "Test item")
        }

        /// Runs the job the way `raker root remove` does, against the sandbox, recording in the same journal,
        /// with the person's rules as the CLI reads them from their journal.
        func administrator(answering: AdministratorRun = .ran(succeeded: true, message: ""), runs: Bool = true,
                           exclusions: [String] = []) -> FakeAdministrator {
            let operations = sandbox.operations(exclusions: exclusions)
            return FakeAdministrator { job in
                if runs {
                    _ = operations.remove(job.items.map(\.path), scopes: SafetyPolicy.RootScope.removal,
                                          expecting: job.items.map(\.identity), handedOverBy: job.cleanupID)
                }
                return answering
            }
        }

        func executor(_ administrator: (any AdministratorRunning)?, exclusions: [String] = []) -> CleanupExecutor {
            CleanupExecutor(homeDirectory: sandbox.home, exclusions: exclusions, trash: FolderTrash(folder: sandbox.root + "/UserTrash"),
                            apps: FakeApps(), journal: sandbox.journal, volumePath: sandbox.root, administrator: administrator,
                            rootFileSystem: sandbox.fileSystem, personUID: personUID)
        }
    }

    @Test("The person's own items go first; the system items then go to raker root in one job, and the receipt has both")
    func handsOverAfterTheRest() async throws {
        let setup = try Setup()
        defer { setup.sandbox.remove() }
        try FileManager.default.createDirectory(atPath: setup.sandbox.root + "/UserTrash", withIntermediateDirectories: true)
        let administrator = setup.administrator()
        let plan = PlanBuilder.plan(for: [try setup.finding(setup.systemFolder), try setup.finding(setup.ownCache)], spaceBefore: nil)

        let receipt = await setup.executor(administrator).execute(plan)
        #expect(administrator.jobs.count == 1)
        let job = try #require(administrator.jobs.first)
        #expect(job.cleanupID == plan.id)
        #expect(job.personUID == setup.personUID)
        #expect(job.items.map(\.path) == [setup.systemFolder])
        #expect(job.items.first?.identity == (try setup.sandbox.identity(setup.sandbox.trash + "/com.example.system")))

        #expect(receipt.items[0].outcome == .movedToTrash(trashPath: setup.sandbox.trash + "/com.example.system"))
        guard case .movedToTrash = receipt.items[1].outcome else { Issue.record("\(receipt.items[1].outcome)"); return }
        #expect(!setup.sandbox.exists(setup.systemCache))
        let saved = try #require(try setup.sandbox.journal.receipt(id: plan.id))
        #expect(saved.state == .finished)
        #expect(saved.items.map(\.outcome) == receipt.items.map(\.outcome))
    }

    @Test("A cancelled prompt leaves the system items where they are, recorded as failed for want of permission")
    func cancelled() async throws {
        let setup = try Setup()
        defer { setup.sandbox.remove() }
        let administrator = setup.administrator(answering: .cancelled, runs: false)
        let plan = PlanBuilder.plan(for: [try setup.finding(setup.systemFolder)], spaceBefore: nil)
        let receipt = await setup.executor(administrator).execute(plan)
        #expect(receipt.items.map(\.outcome) == [.failed(.permissionDenied)])
        #expect(setup.sandbox.exists(setup.systemCache))
        #expect(try setup.sandbox.journal.receipt(id: plan.id)?.items.map(\.outcome) == [.failed(.permissionDenied)])
    }

    @Test("Without a way to ask, the system items stay where they are, and nobody is asked")
    func noAdministrator() async throws {
        let setup = try Setup()
        defer { setup.sandbox.remove() }
        let plan = PlanBuilder.plan(for: [try setup.finding(setup.systemFolder)], spaceBefore: nil)
        let executor = setup.executor(nil)
        #expect(executor.preview(plan) == [.unsupported])
        let receipt = await executor.execute(plan)
        #expect(receipt.items.map(\.outcome) == [.failed(.permissionDenied)])
        #expect(setup.sandbox.exists(setup.systemCache))
    }

    @Test("When it ran but an item's result never reached the journal, that outcome stays unknown and isn't tried again")
    func ranWithoutRecording() async throws {
        let setup = try Setup()
        defer { setup.sandbox.remove() }
        let administrator = setup.administrator(answering: .ran(succeeded: false, message: "It stopped."), runs: false)
        let plan = PlanBuilder.plan(for: [try setup.finding(setup.systemFolder)], spaceBefore: nil)
        let receipt = await setup.executor(administrator).execute(plan)
        #expect(receipt.items.map(\.outcome) == [.interrupted])
        #expect(try setup.sandbox.journal.receipt(id: plan.id)?.items.map(\.outcome) == [.interrupted])
        #expect(administrator.jobs.count == 1)
    }

    @Test("The app checks first: what the person keeps, and what root operations never take, never reach the prompt")
    func checkedBeforeHandingOver() async throws {
        let setup = try Setup()
        defer { setup.sandbox.remove() }
        let excluded = try setup.sandbox.file("/Library/Caches/com.example.keep")
        let apple = try setup.sandbox.file("/Library/LaunchDaemons/com.apple.thing.plist")
        let logFolder = try setup.sandbox.folder("/private/var/log/asl")
        try setup.sandbox.file("/private/var/log/asl/x.asl")
        let administrator = setup.administrator(exclusions: [excluded])
        let plan = PlanBuilder.plan(for: [try setup.finding(excluded), try setup.finding(apple), try setup.finding(logFolder)],
                                    spaceBefore: nil)
        let receipt = await setup.executor(administrator, exclusions: [excluded]).execute(plan)
        #expect(receipt.items.map(\.outcome) == [.skipped(.excluded), .skipped(.protected), .skipped(.protected)])
        #expect(administrator.jobs.isEmpty)
        #expect(setup.sandbox.exists(excluded) && setup.sandbox.exists(apple) && setup.sandbox.exists(logFolder))
        #expect(RootOperations.refusalBeforeHandingOver(logFolder, fileSystem: setup.sandbox.fileSystem) == .logFolder)
        #expect(RootOperations.refusalBeforeHandingOver(apple, fileSystem: setup.sandbox.fileSystem) == .path(.applesOwn))
        #expect(RootOperations.refusalBeforeHandingOver(excluded, fileSystem: setup.sandbox.fileSystem) == nil)
    }

    @Test("What the person can remove themselves never needs an administrator, even in the system caches")
    func ownItemsStayTheirs() throws {
        let setup = try Setup()
        defer { setup.sandbox.remove() }
        // As the person who owns them: the sandbox's items are theirs, and so are its folders.
        #expect(!RootOperations.needsAdministrator(setup.systemFolder, fileSystem: setup.sandbox.fileSystem, personUID: getuid()))
        #expect(RootOperations.needsAdministrator(setup.systemFolder, fileSystem: setup.sandbox.fileSystem, personUID: setup.personUID))
        // Outside the root operations' folders, an administrator is never asked.
        #expect(!RootOperations.needsAdministrator(setup.ownCache, fileSystem: setup.sandbox.fileSystem, personUID: setup.personUID))
        #expect(!RootOperations.needsAdministrator(setup.sandbox.disk("/System/Library"), fileSystem: setup.sandbox.fileSystem,
                                                   personUID: setup.personUID))
    }
}

/// Answers every command the same way; nil can't start it.
private struct CannedRunner: ProcessRunning {
    let output: ProcessRunner.Output?

    init(_ output: ProcessRunner.Output?) {
        self.output = output
    }

    func run(_ command: ProcessRunner.Command) throws(ProcessRunner.Failure) -> ProcessRunner.Output {
        guard let output else { throw .couldNotStart(path: command.executable, code: ENOENT) }
        return output
    }
}
