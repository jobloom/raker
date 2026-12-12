import FileSystemKit
import Foundation
import Synchronization
import Testing
@testable import AppCatalog

/// Answers launchctl's commands from a list of loaded labels, and keeps every command it was
/// given. Nothing is run.
final class FakeLaunchctl: ProcessRunning, Sendable {
    private let state: Mutex<(loaded: Set<String>, commands: [[String]])>
    private let bootoutFails: Bool

    init(loaded: Set<String>, bootoutFails: Bool = false) {
        state = Mutex((loaded, []))
        self.bootoutFails = bootoutFails
    }

    var commands: [[String]] { state.withLock { $0.commands } }

    func run(_ command: ProcessRunner.Command) throws(ProcessRunner.Failure) -> ProcessRunner.Output {
        state.withLock { $0.commands.append([command.executable] + command.arguments) }
        let target = command.arguments.last.map { String($0.split(separator: "/").last ?? "") } ?? ""
        let succeeded: Bool = state.withLock { state in
            switch command.arguments.first {
            case "print": return state.loaded.contains(target)
            case "bootout":
                guard !bootoutFails, state.loaded.contains(target) else { return false }
                state.loaded.remove(target)
                return true
            default: return false
            }
        }
        return ProcessRunner.Output(termination: .exited(succeeded ? 0 : 113), standardOutput: Data(),
                                    standardError: Data((succeeded ? "" : "Boot-out failed: 5: Input/output error").utf8),
                                    timedOut: false, truncated: false)
    }
}

@Suite("Launch agents")
struct LaunchAgentsTests {
    @Test("A loaded agent is booted out of the person's session; one that isn't loaded is left alone")
    func unload() {
        let launchctl = FakeLaunchctl(loaded: ["com.example.updater"])
        let agents = LaunchAgents(runner: launchctl, userID: 501)

        #expect(agents.unload("com.example.updater") == .unloaded)
        #expect(launchctl.commands == [
            ["/bin/launchctl", "print", "gui/501/com.example.updater"],
            ["/bin/launchctl", "bootout", "gui/501/com.example.updater"],
        ])
        #expect(agents.unload("com.example.updater") == .notLoaded)
        #expect(launchctl.commands.count == 3)
    }

    @Test("A failure says what launchctl said, and a label that isn't one is never passed on")
    func failures() {
        let launchctl = FakeLaunchctl(loaded: ["com.example.stuck"], bootoutFails: true)
        let agents = LaunchAgents(runner: launchctl, userID: 501)

        #expect(agents.unload("com.example.stuck") == .failed("Boot-out failed: 5: Input/output error"))
        for label in ["", "system/com.example.daemon", "two words", "tab\there"] {
            if case .failed = agents.unload(label) {} else { Issue.record("\(label) was accepted") }
        }
        #expect(launchctl.commands.allSatisfy { $0.last == "gui/501/com.example.stuck" })
    }

    @Test("The label comes from the agent's plist")
    func label() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let plist = fixture.path + "/com.example.updater.plist"
        try PropertyListSerialization.data(fromPropertyList: ["Label": "com.example.updater", "ProgramArguments": ["/bin/true"]],
                                           format: .xml, options: 0).write(to: URL(fileURLWithPath: plist))
        #expect(LaunchAgents.label(ofAgentAt: plist) == "com.example.updater")
        #expect(LaunchAgents.label(ofAgentAt: fixture.path + "/missing.plist") == nil)
    }
}
