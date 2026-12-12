import Darwin
import FileSystemKit
import Foundation
import Persistence
import RakerModel
import SafetyPolicy
import Testing
@testable import CleanEngine

/// Root removals and measuring on a folder that stands in for the disk (`RootSandbox`): every item
/// checked again on disk right before it goes, moved to the person's Trash by one rename that never
/// replaces anything, and recorded. Nothing here runs as root or touches a real system folder.
@Suite("Root operations: removing and measuring")
struct RootOperationsTests {
    typealias Scope = SafetyPolicy.RootScope

    @Test("An item in the system caches goes to the person's Trash, recorded as a cleanup that can be put back")
    func movesToTrash() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let cache = try sandbox.file("/Library/Caches/com.example.app/data/cache.db", bytes: 40_000)
        let folder = sandbox.disk("/Library/Caches/com.example.app")
        let identity = try sandbox.identity(folder)

        let report = sandbox.operations().remove([folder], scopes: [.systemCaches])
        #expect(report.problem == nil)
        let trashed = sandbox.trash + "/com.example.app"
        #expect(report.items.map(\.outcome) == [.movedToTrash(trashPath: trashed)])
        #expect(!sandbox.exists(folder))
        #expect(sandbox.exists(trashed + "/data/cache.db"))
        #expect(!sandbox.exists(cache))

        let cleanupID = try #require(report.cleanupID)
        let receipt = try #require(try sandbox.journal.receipt(id: cleanupID))
        #expect(receipt.state == .finished)
        #expect(receipt.items.count == 1)
        #expect(receipt.items[0].path == folder)
        #expect(receipt.items[0].outcome == .movedToTrash(trashPath: trashed))
        // The same item, moved: a later restore knows it by its device and inode.
        #expect(receipt.items[0].trashedIdentity == identity)
        #expect(receipt.items[0].size.allocated >= 40_000)
        #expect(receipt.items[0].isRestorable)
    }

    @Test("A name already taken in the Trash gets a number; nothing there is ever replaced")
    func takenName() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let log = try sandbox.file("/private/var/log/install.log", bytes: 2_000)
        try Data("theirs".utf8).write(to: URL(fileURLWithPath: sandbox.trash + "/install.log"))

        let report = sandbox.operations().remove([log], scopes: [.systemCaches])
        #expect(report.items.map(\.outcome) == [.movedToTrash(trashPath: sandbox.trash + "/install 2.log")])
        #expect(try String(contentsOfFile: sandbox.trash + "/install.log", encoding: .utf8) == "theirs")
    }

    @Test("A dry run checks everything and changes nothing, records nothing, and moves nothing")
    func dryRun() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let item = try sandbox.file("/Library/Caches/com.example/blob", bytes: 8_192)
        let checked = sandbox.operations().check([sandbox.disk("/Library/Caches/com.example"), sandbox.disk("/System/Library")],
                                                 scopes: [.systemCaches])
        #expect(checked[0].isReady)
        #expect((checked[0].size?.allocated ?? 0) >= 8_192)
        #expect(checked[1].refusal == .path(.neverTouched))
        #expect(sandbox.exists(item))
        #expect(sandbox.trashContents().isEmpty)
        #expect(try sandbox.journal.receipts().isEmpty)
    }

    @Test("What's never touched is refused from the path alone, even when it exists, before the disk is asked")
    func neverTouchedOnDisk() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let paths = try ["/System/Library/x", "/usr/bin/tool", "/bin/sh", "/sbin/launchd", "/private/var/db/receipts/x.plist",
                         "/Library/Apple/x"].map { try sandbox.file($0) }
        let spelled = paths + [sandbox.disk("/System/Volumes/Data/private/var/db/receipts/x.plist"),
                               sandbox.disk("/Library/Caches/../Apple/x"), sandbox.disk("/var/db/receipts/x.plist")]
        let protection = MarkedProtection()
        let report = sandbox.operations(protection: protection).remove(spelled, scopes: Scope.removal)
        #expect(report.items.count == spelled.count)
        for (removal, outcome) in report.items {
            #expect(outcome == .skipped(.protected), "\(removal.path)")
            #expect(removal.refusal == .path(.neverTouched) || removal.refusal == .path(.notPlain), "\(removal.path)")
        }
        let allStay = paths.allSatisfy { sandbox.exists($0) }
        #expect(allStay)
        #expect(protection.askedAbout.isEmpty)
        #expect(sandbox.trashContents().isEmpty)
    }

    @Test("A symlink on the way is refused, and what it points to stays")
    func symlinkOnTheWay() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let kept = try sandbox.file("/System/Library/Keep/important")
        try sandbox.link("/Library/Caches/evil", to: sandbox.disk("/System/Library"))
        let report = sandbox.operations().remove([sandbox.disk("/Library/Caches/evil/Keep")], scopes: [.systemCaches])
        #expect(report.items.first?.removal.refusal == .symlinkOnTheWay)
        #expect(report.items.first?.outcome == .skipped(.changedSinceScan))
        #expect(sandbox.exists(kept))
    }

    @Test("An allow-listed folder that became a symlink is refused, and what it points to stays")
    func allowListFolderReplaced() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let secret = try sandbox.file("/Library/Apple/secret.log")
        try FileManager.default.removeItem(atPath: sandbox.disk("/Library/Logs"))
        try sandbox.link("/Library/Logs", to: sandbox.disk("/Library/Apple"))
        let report = sandbox.operations().remove([sandbox.disk("/Library/Logs/secret.log")], scopes: [.systemCaches])
        #expect(report.items.first?.removal.refusal == .symlinkOnTheWay)
        #expect(sandbox.exists(secret))
    }

    @Test("A symlink that is the item goes as a link; what it points to stays")
    func symlinkItem() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let secret = try sandbox.file("/Library/Apple/secret")
        try sandbox.link("/Library/Caches/link", to: secret)
        let report = sandbox.operations().remove([sandbox.disk("/Library/Caches/link")], scopes: [.systemCaches])
        #expect(report.items.first?.outcome == .movedToTrash(trashPath: sandbox.trash + "/link"))
        #expect(try FileStatus.of(sandbox.trash + "/link").isSymlink)
        #expect(sandbox.exists(secret))
    }

    @Test("Something System Integrity Protection keeps, or a lock, keeps the item, and any folder holding it, where it is")
    func protectedItems() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let sealed = try sandbox.folder("/Library/Caches/com.apple.aned")
        let holder = try sandbox.folder("/Library/Caches/com.example.holder")
        let inner = try sandbox.file("/Library/Caches/com.example.holder/sealed/data")
        let lockedFolder = try sandbox.folder("/Library/Caches/com.example.locked")
        let lockedFile = try sandbox.file("/Library/Caches/com.example.locked/settings")
        #expect(chflags(lockedFile, UInt32(UF_IMMUTABLE)) == 0)
        let lockedItem = try sandbox.file("/private/var/log/locked.log")
        #expect(chflags(lockedItem, UInt32(UF_IMMUTABLE)) == 0)

        let protection = MarkedProtection([sealed: .systemIntegrity, holder + "/sealed": .systemIntegrity])
        let report = sandbox.operations(protection: protection)
            .remove([sealed, holder, lockedFolder, lockedItem], scopes: [.systemCaches])
        #expect(report.items.map(\.removal.refusal) == [
            .protected(.systemIntegrity, path: sealed), .protected(.systemIntegrity, path: holder + "/sealed"),
            .protected(.locked, path: lockedFile), .protected(.locked, path: lockedItem),
        ])
        #expect(report.items.allSatisfy { $0.outcome == .skipped(.protected) })
        let allStay = [sealed, inner, lockedFile, lockedItem].allSatisfy { sandbox.exists($0) }
        #expect(allStay)
        #expect(sandbox.trashContents().isEmpty)
    }

    @Test("macOS refusing to let root even look at an item counts as System Integrity Protection")
    func refusedLookIsProtection() {
        #expect(RootOperations.refusal(looking: "/Library/Caches/com.apple.aned", code: EPERM)
            == .protected(.systemIntegrity, path: "/Library/Caches/com.apple.aned"))
        #expect(RootOperations.refusal(looking: "/x", code: EACCES) == .unreadable(path: "/x", code: EACCES))
        #expect(RootOperations.refusal(opening: "/x", code: ELOOP) == .symlinkOnTheWay)
        #expect(RootOperations.refusal(opening: "/x", code: ENOENT) == .missing)
    }

    @Test("macOS's protection flags and the rootless attribute are read as such")
    func protectionFlags() {
        let system = SystemProtection()
        let missing = "/nonexistent-\(UUID().uuidString)"
        #expect(system.protection(of: missing, flags: UInt32(SF_RESTRICTED)) == .systemIntegrity)
        #expect(system.protection(of: missing, flags: UInt32(UF_DATAVAULT)) == .systemIntegrity)
        for flag in [UF_IMMUTABLE, SF_IMMUTABLE, UF_APPEND, SF_APPEND, SF_NOUNLINK, SF_FIRMLINK] {
            #expect(system.protection(of: missing, flags: UInt32(flag)) == .locked)
        }
        #expect(system.protection(of: missing, flags: 0) == nil)
        // A real system file carries the rootless attribute or the restricted flag.
        var info = stat()
        if lstat("/bin/ls", &info) == 0 {
            #expect(system.protection(of: "/bin/ls", flags: info.st_flags) == .systemIntegrity)
        }
    }

    @Test("Logs: files go from any depth, the folders services write into stay")
    func logs() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let report = try sandbox.file("/Library/Logs/DiagnosticReports/crash.ips")
        let rotated = try sandbox.file("/private/var/log/system.log.0.gz")
        let reports = sandbox.disk("/Library/Logs/DiagnosticReports")
        let asl = try sandbox.folder("/private/var/log/asl")
        let removal = sandbox.operations().remove([report, rotated, reports, asl], scopes: [.systemCaches])
        #expect(removal.items.map(\.outcome) == [
            .movedToTrash(trashPath: sandbox.trash + "/crash.ips"), .movedToTrash(trashPath: sandbox.trash + "/system.log.0.gz"),
            .skipped(.protected), .skipped(.protected),
        ])
        #expect(removal.items[2].removal.refusal == .logFolder)
        #expect(removal.items[3].removal.refusal == .logFolder)
        #expect(sandbox.exists(reports) && sandbox.exists(asl))
    }

    @Test("A launch daemon goes only as a file and a helper tool never as a link; Apple's never")
    func components() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let daemon = try sandbox.file("/Library/LaunchDaemons/com.example.helper.plist")
        let folderDaemon = try sandbox.folder("/Library/LaunchDaemons/com.example.folder.plist")
        let apple = try sandbox.file("/Library/LaunchDaemons/com.apple.thing.plist")
        let helper = try sandbox.file("/Library/PrivilegedHelperTools/com.example.helper")
        try sandbox.link("/Library/PrivilegedHelperTools/com.example.link", to: sandbox.disk("/usr/bin/tool"))
        let link = sandbox.disk("/Library/PrivilegedHelperTools/com.example.link")
        let report = sandbox.operations().remove([daemon, folderDaemon, apple, helper, link],
                                                 scopes: [.launchDaemons, .privilegedHelpers])
        #expect(report.items.map(\.outcome) == [
            .movedToTrash(trashPath: sandbox.trash + "/com.example.helper.plist"), .skipped(.protected), .skipped(.protected),
            .movedToTrash(trashPath: sandbox.trash + "/com.example.helper"), .skipped(.protected),
        ])
        #expect(report.items.map(\.removal.refusal) == [nil, .wrongKind, .path(.applesOwn), nil, .wrongKind])
        #expect(sandbox.exists(apple) && sandbox.exists(folderDaemon) && sandbox.exists(link))
    }

    @Test("A launch agent for every user goes only as a file, never Apple's; with bootingOut, the job launchd loaded from each removed file stops")
    func bootsOutRemovedJobs() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        try sandbox.folder("/Library/LaunchAgents")
        func plist(_ rootPath: String, label: String?) throws -> String {
            var job: [String: Any] = ["ProgramArguments": ["/Library/PrivilegedHelperTools/com.example.helper"]]
            if let label { job["Label"] = label }
            let path = try sandbox.file(rootPath)
            try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0).write(to: URL(fileURLWithPath: path))
            return path
        }
        let daemon = try plist("/Library/LaunchDaemons/com.example.helper.plist", label: "com.example.helper")
        let agent = try plist("/Library/LaunchAgents/com.example.agent.plist", label: "com.example.agent")
        // launchd loaded this label from another file: that job isn't this file's to stop.
        let renamed = try plist("/Library/LaunchDaemons/com.example.renamed.plist", label: "com.example.moved")
        let unlabeled = try plist("/Library/LaunchDaemons/com.example.empty.plist", label: nil)
        let folderAgent = try sandbox.folder("/Library/LaunchAgents/com.example.folder.plist")
        let appleAgent = try plist("/Library/LaunchAgents/com.apple.thing.plist", label: "com.apple.thing")
        let launchctl = "/bin/launchctl"
        let session = "gui/\(sandbox.person.uid)"
        let runner = FakeRunner()
        runner.answer(launchctl, ["print", "system/com.example.helper"],
                      output: "system/com.example.helper = {\n\tpath = /Library/LaunchDaemons/com.example.helper.plist\n}\n")
        runner.answer(launchctl, ["print", "system/com.example.agent"], status: 113, error: "Could not find service")
        runner.answer(launchctl, ["print", "\(session)/com.example.agent"],
                      output: "\(session)/com.example.agent = {\n\tpath = /Library/LaunchAgents/com.example.agent.plist\n}\n")
        runner.answer(launchctl, ["print", "system/com.example.moved"],
                      output: "system/com.example.moved = {\n\tpath = /Library/LaunchDaemons/com.example.moved.plist\n}\n")

        // Without bootingOut, launchctl isn't asked anything.
        let plain = try plist("/Library/LaunchDaemons/com.example.plain.plist", label: "com.example.helper")
        let left = sandbox.operations(runner: runner).remove([plain], scopes: Scope.removal)
        #expect(left.items.map(\.outcome) == [.movedToTrash(trashPath: sandbox.trash + "/com.example.plain.plist")])
        #expect(left.bootouts.isEmpty && runner.commands.isEmpty)

        let report = sandbox.operations(runner: runner).remove([daemon, agent, renamed, unlabeled, folderAgent, appleAgent],
                                                               scopes: Scope.removal, bootingOut: true)
        #expect(report.problem == nil)
        #expect(report.items.map(\.outcome) == [
            .movedToTrash(trashPath: sandbox.trash + "/com.example.helper.plist"),
            .movedToTrash(trashPath: sandbox.trash + "/com.example.agent.plist"),
            .movedToTrash(trashPath: sandbox.trash + "/com.example.renamed.plist"),
            .movedToTrash(trashPath: sandbox.trash + "/com.example.empty.plist"),
            .skipped(.protected), .skipped(.protected),
        ])
        #expect(report.items.map(\.removal.refusal) == [nil, nil, nil, nil, .wrongKind, .path(.applesOwn)])
        #expect(sandbox.exists(folderAgent) && sandbox.exists(appleAgent))
        // Each stop names the file it went with; the file without a label stops nothing.
        #expect(report.bootouts.map(\.path) == [daemon, agent, renamed])
        guard report.bootouts.count == 3 else { return }
        guard case .done = report.bootouts[0].report.outcome, case .done = report.bootouts[1].report.outcome else {
            Issue.record("\(report.bootouts.map(\.report.outcome))")
            return
        }
        #expect(report.bootouts[2].report.outcome == .refused(
            "launchd loaded it from /Library/LaunchDaemons/com.example.moved.plist, not /Library/LaunchDaemons/com.example.renamed.plist"))
        #expect(runner.argumentLists.filter { $0.contains("bootout") } == [
            [launchctl, "bootout", "system/com.example.helper"], [launchctl, "bootout", "\(session)/com.example.agent"],
        ])
        let actions = try sandbox.journal.rootActions()
        #expect(actions.count == 2)
        #expect(actions.allSatisfy { $0.operation == .bootoutDaemon && $0.outcome == .done && $0.cleanupID == report.cleanupID })
    }

    @Test("With the labels the person was shown, a property list that gives another stays, and only those jobs stop")
    func labelsShown() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        func plist(_ name: String, label: String?) throws -> String {
            let path = try sandbox.file("/Library/LaunchDaemons/\(name).plist")
            let job: [String: Any] = label.map { ["Label": $0] } ?? [:]
            try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0).write(to: URL(fileURLWithPath: path))
            return path
        }
        let kept = try plist("com.example.kept", label: "com.example.kept")
        // Rewritten in place while the password prompt waited: same file, another label.
        let rewritten = try plist("com.example.rewritten", label: "com.example.other")
        let unshown = try plist("com.example.unshown", label: "com.example.unshown")
        let runner = FakeRunner()
        for label in ["com.example.kept", "com.example.other", "com.example.unshown"] {
            let file = label == "com.example.other" ? "com.example.rewritten" : label
            runner.answer("/bin/launchctl", ["print", "system/\(label)"],
                          output: "system/\(label) = {\n\tpath = /Library/LaunchDaemons/\(file).plist\n}\n")
        }
        let report = sandbox.operations(runner: runner).remove(
            [kept, rewritten, unshown], scopes: Scope.removal, bootingOut: true,
            labels: ["com.example.kept", "com.example.rewritten", nil])
        #expect(report.items.map(\.outcome) == [
            .movedToTrash(trashPath: sandbox.trash + "/com.example.kept.plist"), .skipped(.changedSinceScan),
            .movedToTrash(trashPath: sandbox.trash + "/com.example.unshown.plist"),
        ])
        #expect(sandbox.exists(rewritten))
        // Only the job shown with its label stops; the one moved without a label shown keeps running.
        #expect(runner.argumentLists.filter { $0.contains("bootout") } == [["/bin/launchctl", "bootout", "system/com.example.kept"]])
        #expect(report.bootouts.map(\.path) == [kept])
    }

    @Test("When stopping a removed job can't be recorded, nothing after it is touched")
    func bootoutJournalErrorStops() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        var paths: [String] = []
        for name in ["com.example.one", "com.example.two"] {
            let path = try sandbox.file("/Library/LaunchDaemons/\(name).plist")
            try PropertyListSerialization.data(fromPropertyList: ["Label": name], format: .xml, options: 0)
                .write(to: URL(fileURLWithPath: path))
            paths.append(path)
        }
        let runner = FakeRunner()
        runner.answer("/bin/launchctl", ["print", "system/com.example.one"],
                      output: "system/com.example.one = {\n\tpath = /Library/LaunchDaemons/com.example.one.plist\n}\n")
        let journal = WatchedJournal(sandbox.journal, privileges: sandbox.privileges, failsToBegin: true)
        let report = sandbox.operations(journal: journal, runner: runner).remove(paths, scopes: Scope.removal, bootingOut: true)
        #expect(report.problem == .journalUnavailable)
        #expect(report.items.map(\.outcome) == [.movedToTrash(trashPath: sandbox.trash + "/com.example.one.plist"),
                                                .failed(.journalUnavailable)])
        #expect(sandbox.exists(paths[1]))
        #expect(!runner.argumentLists.contains { $0.contains("bootout") })
    }

    @Test("Each command takes only its own folders")
    func scopesStayApart() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let daemon = try sandbox.file("/Library/LaunchDaemons/com.example.helper.plist")
        let cache = try sandbox.file("/Library/Caches/com.example")
        let checked = sandbox.operations().check([daemon, cache], scopes: [.systemCaches])
        #expect(checked[0].refusal == .path(.outsideAllowList))
        #expect(checked[1].isReady)
        #expect(sandbox.operations().check([cache], scopes: [.launchDaemons, .privilegedHelpers])[0].refusal
            == .path(.outsideAllowList))
        // Measuring never removes anything.
        let report = sandbox.operations().remove([cache], scopes: [.measure])
        #expect(report.items.first?.outcome == .skipped(.protected))
        #expect(sandbox.exists(cache))
    }

    @Test("The item must still be the one the app checked")
    func identityMismatch() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let item = try sandbox.file("/Library/Caches/com.example")
        let other = ItemIdentity(device: try sandbox.identity(item).device, inode: 1)
        let report = sandbox.operations().remove([item], scopes: [.systemCaches], expecting: [other])
        #expect(report.items.first?.removal.refusal == .changed)
        #expect(report.items.first?.outcome == .skipped(.changedSinceScan))
        #expect(sandbox.exists(item))
    }

    @Test("The person's exclusions and locked originals hold for root too, and so does a folder holding one")
    func personsRules() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let excluded = try sandbox.file("/Library/Caches/com.example.keep")
        let holder = try sandbox.folder("/Library/Caches/com.example.holder")
        let original = try sandbox.file("/Library/Caches/com.example.holder/original.bin")
        let operations = sandbox.operations(exclusions: [excluded], locked: [original])
        let report = operations.remove([excluded, holder], scopes: [.systemCaches])
        #expect(report.items.map(\.outcome) == [.skipped(.excluded), .skipped(.holdsLockedOriginal(path: original))])
        #expect(sandbox.exists(excluded) && sandbox.exists(original))
    }

    @Test("Nothing is acted on without root, without the journal, or when the cleanup can't be saved")
    func refusesWithoutRootOrJournal() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let item = try sandbox.file("/Library/Caches/com.example")
        let notRoot = sandbox.operations(privileges: FakePrivileges(canActAsRoot: false)).remove([item], scopes: [.systemCaches])
        #expect(notRoot.problem == .notRoot)
        let noJournal = sandbox.operations(journal: .some(nil)).remove([item], scopes: [.systemCaches])
        #expect(noJournal.problem == .journalUnavailable)
        let unsaved = WatchedJournal(sandbox.journal, privileges: sandbox.privileges, failsToSave: true)
        let report = sandbox.operations(journal: unsaved).remove([item], scopes: [.systemCaches])
        #expect(report.problem == .journalUnavailable)
        #expect(report.items.isEmpty)
        #expect(sandbox.exists(item))
        #expect(sandbox.trashContents().isEmpty)
    }

    @Test("A journal error stops the removal: what's known stays known, and nothing after it is touched")
    func journalErrorStops() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let first = try sandbox.file("/Library/Caches/one")
        let second = try sandbox.file("/Library/Caches/two")
        let journal = WatchedJournal(sandbox.journal, privileges: sandbox.privileges, recordsBeforeFailing: 0)
        let report = sandbox.operations(journal: journal).remove([first, second], scopes: [.systemCaches])
        #expect(report.problem == .journalUnavailable)
        #expect(report.items.map(\.outcome) == [.movedToTrash(trashPath: sandbox.trash + "/one"), .failed(.journalUnavailable)])
        #expect(sandbox.exists(second))
    }

    @Test("The real disk is never acted on unless the process really is root")
    func realDiskNeedsRealRoot() {
        let person = RootPerson(uid: getuid(), gid: getgid(), name: "test", home: NSHomeDirectory())
        let operations = RootOperations(fileSystem: .system, person: person, trashFolder: NSTemporaryDirectory(),
                                        runner: FakeRunner(), privileges: FakePrivileges(canActAsRoot: true),
                                        journal: try? JournalStore.inMemory(), policy: SafetyPolicy(homeDirectory: NSHomeDirectory()))
        let missing = "/Library/Caches/raker-test-\(UUID().uuidString)"
        #expect(operations.remove([missing], scopes: [.systemCaches]).problem == .notRoot)
        #expect(operations.restore(cleanupID: UUID(), dryRun: false).problem == .notRoot)
        #expect(operations.flushDNS(dryRun: false).outcome == .refused("it needs root: run it with sudo"))
    }

    @Test("Items are checked and moved as root; the journal is written only as the person")
    func privilegesAroundEachOperation() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let items = try ["/Library/Caches/a", "/Library/Caches/b", "/private/var/log/c.log"].map { try sandbox.file($0) }
        let journal = WatchedJournal(sandbox.journal, privileges: sandbox.privileges)
        let report = sandbox.operations(journal: journal).remove(items, scopes: [.systemCaches])
        #expect(report.items.allSatisfy { if case .movedToTrash = $0.outcome { true } else { false } })
        #expect(journal.rootWrites == 0)
        // Each item is checked as root once when the plan is made and once right before it goes.
        #expect(sandbox.privileges.rootSections == items.count * 2)
    }

    @Test("Handed over by the app: only that cleanup's waiting items, each result recorded in its place")
    func handedOver() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let waiting = try sandbox.file("/Library/Caches/com.example.waiting")
        let stranger = try sandbox.file("/Library/Caches/com.example.stranger")
        let own = try sandbox.file("/Users/alex/Library/Caches/own")
        let size = SizeEstimate(logical: 1_000, allocated: 4_096, reclaimable: 4_096)
        let cleanup = CleanupReceipt(id: UUID(), startedAt: .now, finishedAt: .now, items: [
            ExecutedItem(findingID: "a", path: own, destination: .trash, size: size, outcome: .interrupted),
            ExecutedItem(findingID: "b", path: waiting, destination: .trash, size: size, outcome: .interrupted),
        ], spaceBefore: nil, spaceAfter: nil)
        try sandbox.journal.save(cleanup)

        let report = sandbox.operations().remove([waiting, stranger], scopes: Scope.removal,
                                                 expecting: [try sandbox.identity(waiting), try sandbox.identity(stranger)],
                                                 handedOverBy: cleanup.id)
        #expect(report.cleanupID == cleanup.id)
        #expect(report.items.map(\.outcome) == [.movedToTrash(trashPath: sandbox.trash + "/com.example.waiting"), .skipped(.unsupported)])
        #expect(report.items[1].removal.refusal == .notWaiting)
        #expect(sandbox.exists(stranger))
        let saved = try #require(try sandbox.journal.receipt(id: cleanup.id))
        #expect(saved.items[0].outcome == .interrupted)
        #expect(saved.items[1].outcome == .movedToTrash(trashPath: sandbox.trash + "/com.example.waiting"))
        #expect(saved.items[1].id == cleanup.items[1].id)
        // The app finishes its own cleanup; root doesn't.
        #expect(saved.state == .running)

        try sandbox.journal.finish(saved)
        let late = sandbox.operations().remove([stranger], scopes: Scope.removal, expecting: [try sandbox.identity(stranger)],
                                               handedOverBy: cleanup.id)
        #expect(late.problem == .cleanupNotRunning)
        #expect(sandbox.exists(stranger))
    }

    @Test("What's at the top of each folder is listed for a dry run, each with what it would do")
    func candidates() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        try sandbox.file("/Library/Caches/com.example.a")
        try sandbox.folder("/private/var/log/asl")
        try sandbox.file("/private/var/log/system.log")
        let candidates = sandbox.operations().candidates(in: [.systemCaches])
        let byName = Dictionary(uniqueKeysWithValues: candidates.map { (($0.path as NSString).lastPathComponent, $0) })
        #expect(byName["com.example.a"]?.isReady == true)
        #expect(byName["system.log"]?.isReady == true)
        #expect(byName["asl"]?.refusal == .logFolder)
        #expect(sandbox.trashContents().isEmpty)
    }

    // MARK: Putting back

    @Test("What a root removal moved goes back where it was, never over anything, and the journal says so")
    func restore() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let first = try sandbox.file("/Library/Caches/com.example.first/blob")
        let second = try sandbox.file("/private/var/log/second.log")
        let removal = sandbox.operations().remove([sandbox.disk("/Library/Caches/com.example.first"), second],
                                                  scopes: [.systemCaches])
        let id = try #require(removal.cleanupID)
        // Something else took the second item's place meanwhile: it stays in the Trash.
        try Data("new".utf8).write(to: URL(fileURLWithPath: second))

        let dry = sandbox.operations().restore(cleanupID: id, dryRun: true)
        #expect(dry.items.filter { if case .success = $0.outcome { true } else { false } }.count == 2)
        #expect(!sandbox.exists(first))

        let report = sandbox.operations().restore(cleanupID: id, dryRun: false)
        #expect(report.problem == nil)
        #expect(report.items.count == 2)
        #expect(report.items[0].outcome == .success(sandbox.disk("/Library/Caches/com.example.first")))
        #expect(report.items[1].outcome == .failure(.put(.destinationTaken)))
        #expect(sandbox.exists(first))
        #expect(try String(contentsOfFile: second, encoding: .utf8) == "new")
        #expect(sandbox.exists(sandbox.trash + "/second.log"))
        let saved = try #require(try sandbox.journal.receipt(id: id))
        #expect(saved.items[0].restoredAt != nil)
        #expect(saved.items[1].restoredAt == nil)
    }

    @Test("Putting back takes only what came from the allow-lists, from the person's own Trash, as the journal recorded it")
    func restoreRefusals() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let elsewhere = try sandbox.file("/Users/alex/.Trash/personal.txt")
        let outsideTrash = try sandbox.file("/Library/Apple/planted")
        let size = SizeEstimate(logical: 3, allocated: 4_096, reclaimable: 4_096)
        let cleanup = CleanupReceipt(id: UUID(), startedAt: .now, finishedAt: .now, items: [
            // Moved from the home folder: `raker restore`'s to put back, not root's.
            ExecutedItem(findingID: "a", path: sandbox.disk("/Users/alex/Documents/personal.txt"), destination: .trash,
                         size: size, outcome: .movedToTrash(trashPath: elsewhere), trashedIdentity: try sandbox.identity(elsewhere)),
            // A record saying an item from the caches is somewhere outside the person's Trash.
            ExecutedItem(findingID: "b", path: sandbox.disk("/Library/Caches/com.example"), destination: .trash,
                         size: size, outcome: .movedToTrash(trashPath: outsideTrash), trashedIdentity: try sandbox.identity(outsideTrash)),
        ], spaceBefore: nil, spaceAfter: nil)
        try sandbox.journal.save(cleanup)
        try sandbox.journal.finish(cleanup)

        let report = sandbox.operations().restore(cleanupID: cleanup.id, dryRun: false)
        #expect(report.items.map(\.outcome) == [.failure(.notFromAllowList), .failure(.notInPersonsTrash)])
        #expect(sandbox.exists(elsewhere) && sandbox.exists(outsideTrash))
        #expect(!sandbox.exists(sandbox.disk("/Library/Caches/com.example")))
    }

    // MARK: Measuring

    @Test("Measuring adds up what root reads, leaves what System Integrity Protection keeps unread, and refuses links")
    func measure() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        try sandbox.file("/private/var/root/a.bin", bytes: 10_000)
        try sandbox.file("/private/var/root/sub/b.bin", bytes: 20_000)
        let sealed = try sandbox.folder("/private/var/root/sealed")
        try sandbox.file("/private/var/root/sealed/hidden.bin", bytes: 500_000)
        try sandbox.file("/System/Volumes/Data/.Spotlight-V100/Store-V2/index", bytes: 4_096)
        try sandbox.link("/private/var/linked", to: sandbox.disk("/System"))
        try sandbox.link("/private/var/via/link", to: sandbox.disk("/private/var/root"))

        let protection = MarkedProtection([sealed: .systemIntegrity])
        let results = sandbox.operations(protection: protection).measure([
            sandbox.disk("/private/var/root"), sandbox.disk("/System/Volumes/Data/.Spotlight-V100"),
            sandbox.disk("/private/var/linked"), sandbox.disk("/private/var/via/link/a.bin"), sandbox.disk("/private/var"),
            sandbox.disk("/private/var/db"), sandbox.disk("/private/var/root/a.bin"),
        ])
        let root = results[0]
        #expect(root.refusal == nil)
        #expect((root.size?.logical ?? 0) == 30_000)
        #expect(root.unreadFolders == 1)
        #expect(root.isPartial)
        #expect((results[1].size?.logical ?? 0) == 4_096)
        #expect(results[2].refusal == .symlinkOnTheWay)
        #expect(results[3].refusal == .symlinkOnTheWay)
        #expect(results[4].refusal == .path(.holdsNeverTouched))
        #expect(results[5].refusal == .path(.neverTouched))
        #expect(results[6].size?.logical == 10_000)
        #expect(results[6].items == 1)
        // Measuring changes nothing and records nothing.
        #expect(try sandbox.journal.receipts().isEmpty)
    }
}
