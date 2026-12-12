import FileSystemKit
import Foundation
import Testing
@testable import ScanEngine

/// Answers `tmutil` with canned output, and records what it was asked to run.
private final class CannedTmutil: ProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var received: [ProcessRunner.Command] = []
    private let answer: ProcessRunner.Output?

    init(_ answer: ProcessRunner.Output?) {
        self.answer = answer
    }

    var commands: [ProcessRunner.Command] { lock.withLock { received } }

    func run(_ command: ProcessRunner.Command) throws(ProcessRunner.Failure) -> ProcessRunner.Output {
        lock.withLock { received.append(command) }
        guard let answer else { throw .couldNotStart(path: command.executable, code: ENOENT) }
        return answer
    }
}

@Suite("Local snapshots")
struct LocalSnapshotsTests {
    private let utc = TimeZone(identifier: "UTC")!

    private func date(_ text: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = utc
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.date(from: text)!
    }

    @Test("tmutil's list: each name after the heading, oldest first, with its date and who made it")
    func parsesTheList() {
        let output = """
        Snapshots for disk /:
        com.apple.TimeMachine.2026-12-12-111530.local
        com.apple.TimeMachine.2026-12-11-221004.local
        com.bombich.ccc.2026-12-10-080000.ABCDEF
        com.apple.os.update-5EAEB3CC0279

        """
        let snapshots = LocalSnapshots.parse(output, timeZone: utc)
        #expect(snapshots.map(\.name) == [
            "com.bombich.ccc.2026-12-10-080000.ABCDEF", "com.apple.TimeMachine.2026-12-11-221004.local",
            "com.apple.TimeMachine.2026-12-12-111530.local", "com.apple.os.update-5EAEB3CC0279",
        ])
        #expect(snapshots.map(\.maker) == [.otherApp, .timeMachine, .timeMachine, .softwareUpdate])
        #expect(snapshots[0].date == date("2026-12-10 08:00:00"))
        #expect(snapshots[1].date == date("2026-12-11 22:10:04"))
        #expect(snapshots[2].date == date("2026-12-12 11:15:30"))
        // A name without a date sorts last.
        #expect(snapshots[3].date == nil)
    }

    @Test("Headings of every macOS version are skipped, and so are blank lines, repeats and messages")
    func headings() {
        #expect(LocalSnapshots.parse("Snapshots for disk /:\n", timeZone: utc).isEmpty)
        #expect(LocalSnapshots.parse("Snapshots for volume group containing disk /:\n", timeZone: utc).isEmpty)
        #expect(LocalSnapshots.parse("", timeZone: utc).isEmpty)
        let old = LocalSnapshots.parse("com.apple.TimeMachine.2019-05-01-090000\n", timeZone: utc)
        #expect(old.map(\.name) == ["com.apple.TimeMachine.2019-05-01-090000"])
        #expect(old.first?.date == date("2019-05-01 09:00:00"))
        let repeated = LocalSnapshots.parse(
            "Snapshots for disk /:\n  com.apple.TimeMachine.2026-12-12-111530.local  \n\ncom.apple.TimeMachine.2026-12-12-111530.local\nNo snapshots found\n",
            timeZone: utc)
        #expect(repeated.map(\.name) == ["com.apple.TimeMachine.2026-12-12-111530.local"])
    }

    @Test("A date is read only where the name has a whole one, never from a longer run of digits")
    func dates() {
        #expect(LocalSnapshots.date(in: "com.apple.TimeMachine.2026-13-40-999999.local", timeZone: utc) == nil)
        #expect(LocalSnapshots.date(in: "x12026-12-12-111530", timeZone: utc) == nil)
        #expect(LocalSnapshots.date(in: "2026-12-12-1115301", timeZone: utc) == nil)
        #expect(LocalSnapshots.date(in: "snap-2026-12-12-111530", timeZone: utc) == date("2026-12-12 11:15:30"))
    }

    @Test("Listing runs /usr/bin/tmutil listlocalsnapshots on the volume, with arguments, never a shell")
    func runsTmutil() throws {
        let runner = CannedTmutil(ProcessRunner.Output(
            termination: .exited(0),
            standardOutput: Data("Snapshots for disk /:\ncom.apple.TimeMachine.2026-12-12-111530.local\n".utf8)))
        let listed = try LocalSnapshots.list(runner: runner, timeZone: utc).get()
        #expect(listed.map(\.name) == ["com.apple.TimeMachine.2026-12-12-111530.local"])
        let command = try #require(runner.commands.first)
        #expect(command.executable == "/usr/bin/tmutil")
        #expect(command.arguments == ["listlocalsnapshots", "/"])
    }

    @Test("A failure says what tmutil said; one that can't start or runs out of time says so")
    func failures() {
        let failing = CannedTmutil(ProcessRunner.Output(termination: .exited(1), standardError: Data("Unable to list snapshots.\n".utf8)))
        #expect(LocalSnapshots.list(runner: failing) == .failure(.failed("Unable to list snapshots.")))
        #expect(LocalSnapshots.list(runner: CannedTmutil(nil)) == .failure(.couldNotRun))
        let slow = CannedTmutil(ProcessRunner.Output(termination: .signaled(9), timedOut: true))
        #expect(LocalSnapshots.list(runner: slow) == .failure(.timedOut))
    }
}
