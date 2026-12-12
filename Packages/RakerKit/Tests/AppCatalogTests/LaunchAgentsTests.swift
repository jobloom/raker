import FileSystemKit
import Foundation
import Synchronization
import Testing
@testable import AppCatalog

/// Answers launchctl's commands from the loaded labels, each with the property list launchd loaded
/// it from, and keeps every command it was given. Nothing is run.
final class FakeLaunchctl: ProcessRunning, Sendable {
    private let state: Mutex<(loaded: [String: String], commands: [[String]])>
    private let bootoutFails: Bool

    init(loaded: [String: String], bootoutFails: Bool = false) {
        state = Mutex((loaded, []))
        self.bootoutFails = bootoutFails
    }

    var commands: [[String]] { state.withLock { $0.commands } }

    func run(_ command: ProcessRunner.Command) throws(ProcessRunner.Failure) -> ProcessRunner.Output {
        state.withLock { $0.commands.append([command.executable] + command.arguments) }
        let target = command.arguments.last.map { String($0.split(separator: "/").last ?? "") } ?? ""
        let (succeeded, printed): (Bool, String) = state.withLock { state in
            switch command.arguments.first {
            case "print":
                guard let plist = state.loaded[target] else { return (false, "") }
                return (true, "\(command.arguments.last ?? "") = {\n\tpath = \(plist)\n\tstate = running\n}\n")
            case "bootout":
                guard !bootoutFails, state.loaded[target] != nil else { return (false, "") }
                state.loaded[target] = nil
                return (true, "")
            default: return (false, "")
            }
        }
        return ProcessRunner.Output(termination: .exited(succeeded ? 0 : 113), standardOutput: Data(printed.utf8),
                                    standardError: Data((succeeded ? "" : "Boot-out failed: 5: Input/output error").utf8),
                                    timedOut: false, truncated: false)
    }
}

@Suite("Launch agents")
struct LaunchAgentsTests {
    static let updater = "/Users/alex/Library/LaunchAgents/com.example.updater.plist"

    @Test("A loaded agent is booted out of the person's session; one that isn't loaded is left alone")
    func unload() {
        let launchctl = FakeLaunchctl(loaded: ["com.example.updater": Self.updater])
        let agents = LaunchAgents(runner: launchctl, userID: 501)

        #expect(agents.unload("com.example.updater", loadedFrom: Self.updater) == .unloaded)
        #expect(launchctl.commands == [
            ["/bin/launchctl", "print", "gui/501/com.example.updater"],
            ["/bin/launchctl", "bootout", "gui/501/com.example.updater"],
        ])
        #expect(agents.unload("com.example.updater", loadedFrom: Self.updater) == .notLoaded)
        #expect(launchctl.commands.count == 3)
    }

    @Test("Only the job launchd loaded from the property list given is booted out; one with its label from elsewhere stays")
    func onlyFromThatFile() {
        let launchctl = FakeLaunchctl(loaded: ["com.example.updater": "/Library/LaunchAgents/com.example.updater.plist"])
        let agents = LaunchAgents(runner: launchctl, userID: 501)
        guard case .failed(let why) = agents.unload("com.example.updater", loadedFrom: Self.updater) else {
            Issue.record("booted out a job from another property list")
            return
        }
        #expect(why.contains("/Library/LaunchAgents/com.example.updater.plist"))
        #expect(!launchctl.commands.contains { $0.contains("bootout") })
        // Spelled in another case it may be another file, on a case-sensitive disk: nothing is stopped.
        if case .failed = agents.unload("com.example.updater", loadedFrom: "/LIBRARY/LaunchAgents/com.example.updater.plist") {} else {
            Issue.record("another spelling was taken for the same file")
        }
        #expect(agents.unload("com.example.updater", loadedFrom: "/Library/LaunchAgents/com.example.updater.plist") == .unloaded)
    }

    @Test("A failure says what launchctl said, and a label that isn't one is never passed on")
    func failures() {
        let plist = "/Users/alex/Library/LaunchAgents/com.example.stuck.plist"
        let launchctl = FakeLaunchctl(loaded: ["com.example.stuck": plist], bootoutFails: true)
        let agents = LaunchAgents(runner: launchctl, userID: 501)

        #expect(agents.unload("com.example.stuck", loadedFrom: plist) == .failed("Boot-out failed: 5: Input/output error"))
        for label in ["", "system/com.example.daemon", "two words", "tab\there", "-k"] {
            if case .failed = agents.unload(label, loadedFrom: plist) {} else { Issue.record("\(label) was accepted") }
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
