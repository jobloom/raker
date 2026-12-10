import Darwin
import Foundation
import Testing
@testable import FileSystemKit

/// Waits up to two seconds for a process to be gone.
private func isGone(_ pid: pid_t) -> Bool {
    for _ in 0 ..< 100 {
        if kill(pid, 0) != 0, errno == ESRCH { return true }
        usleep(20_000)
    }
    return false
}

@Suite("ProcessRunner")
struct ProcessRunnerTests {
    let runner = ProcessRunner()

    @Test("Passes each argument exactly as it is: nothing in one is split, expanded or run")
    func arguments() throws {
        let tricky = ["two words", "$HOME", "*", "; touch raker-was-run", "'quoted'", "`date`", "a\nb", "", "--flag", "ü"]
        let output = try runner.run(.init("/usr/bin/printf", ["%s|"] + tricky))
        #expect(output.succeeded)
        #expect(output.text == tricky.map { $0 + "|" }.joined())
    }

    @Test("Refuses a tool not named by its absolute path, without looking in PATH")
    func absolutePathsOnly() {
        for name in ["echo", "bin/echo", "./echo", "~/bin/tool", ""] {
            #expect(throws: ProcessRunner.Failure.notAbsolute(name)) { try runner.run(.init(name)) }
        }
    }

    @Test("Keeps standard output and standard error apart, and says how the tool ended")
    func outputs() throws {
        let output = try runner.run(.init("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"]))
        #expect(output.text == "out\n")
        #expect(String(decoding: output.standardError, as: UTF8.self) == "err\n")
        #expect(output.termination == .exited(3))
        #expect(!output.succeeded && !output.timedOut && !output.truncated)
        #expect(try runner.run(.init("/bin/sh", ["-c", "kill -9 $$"])).termination == .signaled(SIGKILL))
    }

    @Test("Stops a tool that runs out of time, and whatever it started")
    func timeout() throws {
        let started = ContinuousClock.now
        let output = try runner.run(.init("/bin/sh", ["-c", "sleep 60 & echo $!; wait"], timeout: .milliseconds(500)))
        #expect(output.timedOut && !output.succeeded)
        #expect(ContinuousClock.now - started < .seconds(5))
        let started60 = try #require(pid_t(output.text.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(isGone(started60))
    }

    @Test("A process the tool leaves running doesn't hold up the result")
    func leftRunning() throws {
        let started = ContinuousClock.now
        let output = try runner.run(.init("/bin/sh", ["-c", "sleep 30 & echo $!"], timeout: .seconds(20)))
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(output.succeeded && !output.timedOut)
        let left = try #require(pid_t(output.text.trimmingCharacters(in: .whitespacesAndNewlines)))
        kill(left, SIGKILL)
        #expect(isGone(left))
    }

    @Test("Keeps at most the limit of each output, and the tool still finishes")
    func outputLimit() throws {
        let output = try runner.run(.init("/bin/sh", ["-c", "head -c 300000 /dev/zero; echo done >&2"], outputLimit: 1_000))
        #expect(output.succeeded && output.truncated)
        #expect(output.standardOutput.count == 1_000)
        #expect(String(decoding: output.standardError, as: UTF8.self) == "done\n")
    }

    @Test("Says why a tool couldn't be started")
    func cannotStart() throws {
        let tree = try FixtureTree()
        defer { tree.remove() }
        try tree.file("not-a-tool", bytes: 10)
        #expect(throws: ProcessRunner.Failure.couldNotStart(path: "/nonexistent/tool", code: ENOENT)) {
            try runner.run(.init("/nonexistent/tool"))
        }
        #expect(throws: ProcessRunner.Failure.couldNotStart(path: tree.absolute("not-a-tool"), code: EACCES)) {
            try runner.run(.init(tree.absolute("not-a-tool")))
        }
        #expect(throws: ProcessRunner.Failure.self) { try runner.run(.init("/bin/pwd", currentDirectory: tree.absolute("missing"))) }
    }

    @Test("Starts with no input, the environment and folder given, and none of Raker's other open files")
    func startingState() throws {
        let tree = try FixtureTree()
        defer { tree.remove() }
        #expect(try runner.run(.init("/bin/cat", timeout: .seconds(5))).text.isEmpty)
        #expect(try runner.run(.init("/usr/bin/env", environment: ["RAKER_TEST": "a b"])).text == "RAKER_TEST=a b\n")
        #expect(try runner.run(.init("/bin/pwd", ["-P"], currentDirectory: tree.path)).text == tree.path + "\n")

        // A descriptor Raker holds, which a new process would inherit unless told otherwise.
        let file = open(tree.absolute("held"), O_CREAT | O_WRONLY, 0o600)
        let held = fcntl(file, F_DUPFD, 200)
        defer {
            close(held)
            close(file)
        }
        #expect(held >= 200 && fcntl(held, F_GETFD) & FD_CLOEXEC == 0)
        let open = try runner.run(.init("/bin/ls", ["/dev/fd"])).text.split(separator: "\n").map(String.init)
        #expect(open.contains("1") && !open.contains(String(held)), "\(open)")
    }
}
