import Darwin
import FileSystemKit
import Foundation
import Persistence
import RakerModel
import SafetyPolicy
import Testing
@testable import CleanEngine

/// Forgetting receipts, booting out daemons, flushing DNS and reindexing Spotlight, with canned
/// pkgutil and launchctl output from a fake runner: which tools run, with which arguments, what's
/// refused before anything runs, and what the journal records. No tool runs for real.
@Suite("Root operations: receipts, daemons, DNS and Spotlight")
struct RootActionsTests {
    static let pkgInfo = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>pkgid</key><string>com.example.app.pkg</string>
        <key>pkg-version</key><string>2.4.1</string>
        <key>volume</key><string>/</string>
        <key>install-location</key><string>Applications</string>
        <key>install-time</key><integer>1764000000</integer>
        </dict></plist>
        """

    static let launchdPrint = """
        system/com.example.helper = {
        \tactive count = 1
        \tpath = /Library/LaunchDaemons/com.example.helper.plist
        \tstate = running
        \tprogram = /Library/PrivilegedHelperTools/com.example.helper
        }
        """

    /// Every tool a root action may run, each by its absolute path.
    static let tools: Set<String> = ["/usr/sbin/pkgutil", "/bin/launchctl", "/usr/bin/dscacheutil", "/usr/bin/killall", "/usr/bin/mdutil"]

    @Test("Forgetting a receipt records what it said, then runs pkgutil --forget with the ID as one argument")
    func forgetReceipt() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let runner = FakeRunner()
        runner.answer("/usr/sbin/pkgutil", ["--pkg-info-plist", "com.example.app.pkg"], output: Self.pkgInfo)
        let operations = sandbox.operations(runner: runner)

        let dry = operations.forgetReceipt("com.example.app.pkg", dryRun: true)
        guard case .wouldRun(let details) = dry.outcome else { Issue.record("\(dry.outcome)"); return }
        #expect(details.contains("version 2.4.1"))
        #expect(details.contains("installed in /Applications"))
        #expect(runner.argumentLists == [["/usr/sbin/pkgutil", "--pkg-info-plist", "com.example.app.pkg"]])
        #expect(try sandbox.journal.rootActions().isEmpty)

        let report = operations.forgetReceipt("com.example.app.pkg", dryRun: false)
        guard case .done = report.outcome else { Issue.record("\(report.outcome)"); return }
        #expect(runner.argumentLists.last == ["/usr/sbin/pkgutil", "--forget", "com.example.app.pkg"])
        let recorded = try sandbox.journal.rootActions()
        #expect(recorded.count == 1)
        #expect(recorded.first?.operation == .forgetReceipt)
        #expect(recorded.first?.target == "com.example.app.pkg")
        #expect(recorded.first?.outcome == .done)
        #expect(recorded.first?.detail?.contains("version 2.4.1") == true)
    }

    @Test("Apple's receipts, unknown packages and anything that isn't a package ID are refused before pkgutil forgets anything",
          arguments: ["com.apple.pkg.Pages15", "COM.APPLE.pkg.x", "-rf", "--forget", "a b", "", "nodot", "com..example",
                      "com.example/../x", "com.example;rm", ".hidden.pkg", "com.example.pkg\n"])
    func forgetRefusals(packageID: String) throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let runner = FakeRunner()
        let report = sandbox.operations(runner: runner).forgetReceipt(packageID, dryRun: false)
        guard case .refused = report.outcome else { Issue.record("\(packageID): \(report.outcome)"); return }
        #expect(!runner.argumentLists.contains { $0.contains("--forget") })
        #expect(try sandbox.journal.rootActions().isEmpty)
    }

    @Test("A package that isn't installed is refused, and nothing is forgotten")
    func forgetUnknown() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let runner = FakeRunner()
        runner.answer("/usr/sbin/pkgutil", ["--pkg-info-plist", "com.example.gone.pkg"], status: 1,
                      error: "No receipt for 'com.example.gone.pkg' found at '/'.")
        let report = sandbox.operations(runner: runner).forgetReceipt("com.example.gone.pkg", dryRun: false)
        #expect(report.outcome == .refused("no package with that ID is installed on this Mac"))
        #expect(runner.argumentLists == [["/usr/sbin/pkgutil", "--pkg-info-plist", "com.example.gone.pkg"]])
    }

    @Test("When pkgutil fails, the journal says so, with what it said")
    func forgetFails() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let runner = FakeRunner()
        runner.answer("/usr/sbin/pkgutil", ["--pkg-info-plist", "com.example.app.pkg"], output: Self.pkgInfo)
        runner.answer("/usr/sbin/pkgutil", ["--forget", "com.example.app.pkg"], status: 1, error: "Unable to forget")
        let report = sandbox.operations(runner: runner).forgetReceipt("com.example.app.pkg", dryRun: false)
        guard case .failed(let detail) = report.outcome else { Issue.record("\(report.outcome)"); return }
        #expect(detail.contains("Unable to forget"))
        #expect(try sandbox.journal.rootActions().first?.outcome == .failed)
    }

    @Test("Booting out a daemon launchd loaded from /Library/LaunchDaemons runs launchctl bootout system/<label>")
    func bootout() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let runner = FakeRunner()
        runner.answer("/bin/launchctl", ["print", "system/com.example.helper"], output: Self.launchdPrint)
        let operations = sandbox.operations(runner: runner)
        #expect(operations.bootout("com.example.helper", dryRun: true).outcome
            == .wouldRun("loaded from /Library/LaunchDaemons/com.example.helper.plist"))
        #expect(!runner.argumentLists.contains { $0.contains("bootout") })

        let report = operations.bootout("com.example.helper", dryRun: false)
        guard case .done = report.outcome else { Issue.record("\(report.outcome)"); return }
        #expect(runner.argumentLists.contains(["/bin/launchctl", "bootout", "system/com.example.helper"]))
        let recorded = try sandbox.journal.rootActions()
        #expect(recorded.map(\.operation) == [.bootoutDaemon])
        #expect(recorded.first?.target == "com.example.helper")
    }

    @Test("A daemon from anywhere but /Library/LaunchDaemons, Apple's, or a label that isn't one is refused before launchctl acts",
          arguments: [
              ("com.example.system", "\tpath = /System/Library/LaunchDaemons/com.example.system.plist\n"),
              ("com.example.elsewhere", "\tpath = /Users/alex/Library/LaunchAgents/com.example.elsewhere.plist\n"),
              ("com.example.nopath", "\tstate = running\n"),
              ("com.example.relative", "\tpath = LaunchDaemons/x.plist\n"),
              ("com.apple.mDNSResponder", Self.launchdPrint),
              ("gui/501/com.example", Self.launchdPrint),
              ("com.example helper", Self.launchdPrint),
              ("-k", Self.launchdPrint),
              ("", Self.launchdPrint),
          ])
    func bootoutRefusals(label: String, printed: String) throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let runner = FakeRunner()
        runner.answer("/bin/launchctl", ["print", "system/" + label], output: printed)
        let report = sandbox.operations(runner: runner).bootout(label, dryRun: false)
        guard case .refused = report.outcome else { Issue.record("\(label): \(report.outcome)"); return }
        #expect(!runner.argumentLists.contains { $0.contains("bootout") })
        #expect(try sandbox.journal.rootActions().isEmpty)
    }

    @Test("An agent for every user is booted out of the person's own session, only when launchd loaded it from /Library/LaunchAgents")
    func bootoutAgent() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let runner = FakeRunner()
        let service = "gui/\(sandbox.person.uid)/com.example.agent"
        runner.answer("/bin/launchctl", ["print", "system/com.example.agent"], status: 113, error: "Could not find service")
        runner.answer("/bin/launchctl", ["print", service], output: """
            \(service) = {
            \tactive count = 0
            \tpath = /Library/LaunchAgents/com.example.agent.plist
            \tstate = not running
            }
            """)
        let operations = sandbox.operations(runner: runner)
        #expect(operations.bootout("com.example.agent", dryRun: true).outcome
            == .wouldRun("loaded from /Library/LaunchAgents/com.example.agent.plist in alex's session"))
        let report = operations.bootout("com.example.agent", dryRun: false, loadedFrom: "/Library/LaunchAgents/com.example.agent.plist")
        guard case .done = report.outcome else { Issue.record("\(report.outcome)"); return }
        #expect(runner.argumentLists.last == ["/bin/launchctl", "bootout", service])
        #expect(try sandbox.journal.rootActions().map(\.target) == ["com.example.agent"])

        // An agent of the person's own, from their Library, is theirs to stop, never root's.
        runner.answer("/bin/launchctl", ["print", "gui/\(sandbox.person.uid)/com.example.own"],
                      output: "x = {\n\tpath = /Users/alex/Library/LaunchAgents/com.example.own.plist\n}\n")
        runner.answer("/bin/launchctl", ["print", "system/com.example.own"], status: 113)
        #expect(operations.bootout("com.example.own", dryRun: false).outcome == .refused("launchd didn't load it from /Library/LaunchAgents"))
    }

    @Test("Only the job loaded from the property list given is stopped; a path in a nested block isn't the job's")
    func bootoutFromPlist() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let runner = FakeRunner()
        runner.answer("/bin/launchctl", ["print", "system/com.example.helper"], output: Self.launchdPrint)
        let operations = sandbox.operations(runner: runner)
        #expect(operations.bootout("com.example.helper", dryRun: false, loadedFrom: "/Library/LaunchDaemons/com.example.other.plist").outcome
            == .refused("launchd loaded it from /Library/LaunchDaemons/com.example.helper.plist, not /Library/LaunchDaemons/com.example.other.plist"))
        // Spelled exactly, it's the same file; in another case it may be another file on a
        // case-sensitive disk, so it isn't taken for this one.
        guard case .wouldRun = operations.bootout("com.example.helper", dryRun: true,
                                                  loadedFrom: "/Library/LaunchDaemons/com.example.helper.plist").outcome
        else { Issue.record("not the same file"); return }
        guard case .refused = operations.bootout("com.example.helper", dryRun: true,
                                                 loadedFrom: "/Library/LaunchDaemons/COM.EXAMPLE.HELPER.plist").outcome
        else { Issue.record("another spelling was taken for the same file"); return }
        // A property list anywhere else is refused before launchctl is asked anything.
        let before = runner.commands.count
        for plist in ["/Users/alex/Library/LaunchAgents/com.example.helper.plist", "/System/Library/LaunchDaemons/x.plist",
                      "/Library/LaunchDaemons/../LaunchAgents/x.plist", "relative.plist"] {
            guard case .refused = operations.bootout("com.example.helper", dryRun: false, loadedFrom: plist).outcome else {
                Issue.record("\(plist) was taken")
                continue
            }
        }
        #expect(runner.commands.count == before)

        // A socket's path, inside a nested block, never counts as the job's own.
        runner.answer("/bin/launchctl", ["print", "system/com.example.socket"], output: """
            system/com.example.socket = {
            \tstate = running
            \tsockets = {
            \t\t"Listeners" = {
            \t\t\tpath = /Library/LaunchDaemons/com.example.socket.plist
            \t\t}
            \t}
            }
            """)
        #expect(operations.bootout("com.example.socket", dryRun: false).outcome == .refused("launchd didn't load it from /Library/LaunchDaemons"))
        #expect(!runner.argumentLists.contains { $0.contains("bootout") })
        #expect(try sandbox.journal.rootActions().isEmpty)
    }

    @Test("A daemon that isn't loaded is left alone, and nothing is recorded")
    func bootoutNotLoaded() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let runner = FakeRunner()
        runner.answer("/bin/launchctl", ["print", "system/com.example.gone"], status: 113, error: "Could not find service")
        let report = sandbox.operations(runner: runner).bootout("com.example.gone", dryRun: false)
        #expect(report.outcome == .skipped("it isn't loaded"))
        #expect(try sandbox.journal.rootActions().isEmpty)
    }

    @Test("Flushing DNS runs exactly dscacheutil -flushcache and killall -HUP mDNSResponder")
    func flushDNS() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let runner = FakeRunner()
        let operations = sandbox.operations(runner: runner)
        #expect(operations.flushDNS(dryRun: true).commands.map { [$0.executable] + $0.arguments }
            == [["/usr/bin/dscacheutil", "-flushcache"], ["/usr/bin/killall", "-HUP", "mDNSResponder"]])
        #expect(runner.commands.isEmpty)
        guard case .done = operations.flushDNS(dryRun: false).outcome else { Issue.record("not done"); return }
        #expect(runner.argumentLists == [["/usr/bin/dscacheutil", "-flushcache"], ["/usr/bin/killall", "-HUP", "mDNSResponder"]])
        #expect(try sandbox.journal.rootActions().map(\.operation) == [.flushDNS])

        runner.answer("/usr/bin/killall", ["-HUP", "mDNSResponder"], status: 1, error: "No matching processes")
        guard case .failed = operations.flushDNS(dryRun: false).outcome else { Issue.record("not failed"); return }
        #expect(try sandbox.journal.rootActions().first?.outcome == .failed)
    }

    @Test("Spotlight is reindexed only for the startup disk or a local, writable disk mounted in /Volumes", arguments: [
        ("/", true), ("/Volumes/Backup", true), ("/Volumes/Backup/", true), ("/Volumes/ReadOnly", false), ("/Volumes/Share", false),
        ("/Volumes/Missing", false), ("/Volumes/Backup/sub", false), ("/Volumes", false), ("/System", false),
        ("/Volumes/../System", false), ("relative", false), ("-a", false), ("", false),
    ])
    func reindex(volume: String, allowed: Bool) throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let runner = FakeRunner()
        let mounted = [
            MountedVolume(path: "/", isLocal: true, isReadOnly: true),
            MountedVolume(path: "/Volumes/Backup", isLocal: true, isReadOnly: false),
            MountedVolume(path: "/Volumes/ReadOnly", isLocal: true, isReadOnly: true),
            MountedVolume(path: "/Volumes/Share", isLocal: false, isReadOnly: false),
        ]
        let report = sandbox.operations(runner: runner, mounted: mounted).reindexSpotlight(volume: volume, dryRun: false)
        if allowed {
            guard case .done = report.outcome else { Issue.record("\(volume): \(report.outcome)"); return }
            let canonical = volume.count > 1 && volume.hasSuffix("/") ? String(volume.dropLast()) : volume
            #expect(runner.argumentLists == [["/usr/bin/mdutil", "-E", canonical]])
        } else {
            guard case .refused = report.outcome else { Issue.record("\(volume): \(report.outcome)"); return }
            #expect(runner.commands.isEmpty)
        }
    }

    @Test("Without root, or without the journal, nothing runs and nothing is recorded; a dry run still says what would")
    func needsRootAndJournal() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let runner = FakeRunner()
        let notRoot = sandbox.operations(privileges: FakePrivileges(canActAsRoot: false), runner: runner)
        #expect(notRoot.flushDNS(dryRun: false).outcome == .refused("it needs root: run it with sudo"))
        guard case .wouldRun = notRoot.flushDNS(dryRun: true).outcome else { Issue.record("no dry run"); return }
        let noJournal = sandbox.operations(journal: .some(nil), runner: runner)
        guard case .refused = noJournal.reindexSpotlight(volume: "/", dryRun: false).outcome else { Issue.record("ran"); return }
        let unsaved = WatchedJournal(sandbox.journal, privileges: sandbox.privileges, failsToBegin: true)
        guard case .refused = sandbox.operations(journal: unsaved, runner: runner).flushDNS(dryRun: false).outcome else {
            Issue.record("ran without its record")
            return
        }
        #expect(runner.commands.isEmpty)
        #expect(try sandbox.journal.rootActions().isEmpty)
    }

    @Test("Tools run as root, the journal is written as the person, and every tool is named by its absolute path")
    func privilegesAndTools() throws {
        let sandbox = try RootSandbox()
        defer { sandbox.remove() }
        let runner = FakeRunner()
        runner.answer("/usr/sbin/pkgutil", ["--pkg-info-plist", "com.example.app.pkg"], output: Self.pkgInfo)
        runner.answer("/bin/launchctl", ["print", "system/com.example.helper"], output: Self.launchdPrint)
        let journal = WatchedJournal(sandbox.journal, privileges: sandbox.privileges)
        let operations = sandbox.operations(journal: journal, runner: runner, mounted: [MountedVolume(path: "/", isLocal: true, isReadOnly: true)])
        _ = operations.forgetReceipt("com.example.app.pkg", dryRun: false)
        _ = operations.bootout("com.example.helper", dryRun: false)
        _ = operations.flushDNS(dryRun: false)
        _ = operations.reindexSpotlight(volume: "/", dryRun: false)
        #expect(journal.rootWrites == 0)
        #expect(try sandbox.journal.rootActions().count == 4)
        #expect(runner.commands.allSatisfy { Self.tools.contains($0.executable) })
        #expect(runner.commands.allSatisfy { $0.executable.hasPrefix("/") })
    }

    @Test("launchctl's path line and pkgutil's receipt are read as they print them")
    func parsing() {
        #expect(RootOperations.loadedPath(Self.launchdPrint) == "/Library/LaunchDaemons/com.example.helper.plist")
        #expect(RootOperations.loadedPath("\tstate = running\n") == nil)
        #expect(RootOperations.receiptDetails(Data(Self.pkgInfo.utf8)).hasPrefix("the receipt of version 2.4.1, installed in /Applications"))
        #expect(RootOperations.receiptDetails(Data("not a plist".utf8)) == "the receipt")
        #expect(RootOperations.isPackageID("com.example.app.pkg"))
        #expect(RootOperations.isPackageID("org.example.Tool_2+x"))
        #expect(!RootOperations.isPackageID("-com.example"))
        #expect(RootOperations.isLabel("com.example.helper"))
        #expect(!RootOperations.isLabel("system/com.example"))
    }
}
