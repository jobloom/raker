import Darwin
import FileSystemKit
import Foundation

/// The person's launch agents as launchd runs them in their session: whether one is loaded, and
/// stopping it (`launchctl bootout`), so what it starts stops now instead of at the next login. Only
/// a job launchd loaded from the property list given is ever stopped. It runs `/bin/launchctl`
/// through the process runner, with argument lists only.
public struct LaunchAgents: Sendable {
    /// What unloading an agent did.
    public enum Unloading: Sendable, Hashable {
        case unloaded
        /// It wasn't loaded, so there was nothing to stop.
        case notLoaded
        /// launchctl couldn't unload it, or it isn't the job of the property list given; the words
        /// say which.
        case failed(String)
    }

    static let launchctl = Launchd.launchctl

    private let runner: any ProcessRunning
    /// The person's GUI session, `gui/<uid>`, where their agents run.
    private let domain: String

    public init(runner: any ProcessRunning = ProcessRunner(), userID: uid_t = getuid()) {
        self.runner = runner
        domain = "gui/\(userID)"
    }

    /// The label an agent's plist gives, or nil when it can't be read or isn't one launchctl
    /// could be asked about.
    public static func label(ofAgentAt plist: String) -> String? {
        guard let data = LaunchItemFinder.readPropertyList(at: plist).data else { return nil }
        return Launchd.label(fromPropertyList: data)
    }

    /// What launchd has loaded with this label in the person's session; nil when it isn't loaded.
    public func loaded(_ label: String) -> Launchd.Service? {
        guard Self.isLabel(label),
              let output = try? runner.run(ProcessRunner.Command(Self.launchctl, ["print", "\(domain)/\(label)"], timeout: .seconds(10))),
              output.succeeded
        else { return nil }
        return Launchd.service(fromPrint: output.text)
    }

    /// Whether the agent with this label is loaded in the person's session.
    public func isLoaded(_ label: String) -> Bool {
        loaded(label) != nil
    }

    /// Unloads the agent from the person's session, if it's loaded there, and only when launchd
    /// loaded it from `plist`: the property list the person saw, or the one a cleanup just moved to
    /// the Trash. A job with the same label from anywhere else is left alone.
    public func unload(_ label: String, loadedFrom plist: String) -> Unloading {
        guard Self.isLabel(label) else { return .failed("“\(label)” isn't a launchd label") }
        guard let service = loaded(label) else { return .notLoaded }
        guard let path = service.path, LaunchItemFinder.isSameFile(path, plist) else {
            return .failed("launchd loaded \(label) from \(service.path ?? "somewhere else"), not from \(plist)")
        }
        let command = ProcessRunner.Command(Self.launchctl, ["bootout", "\(domain)/\(label)"], timeout: .seconds(20))
        do {
            let output = try runner.run(command)
            if output.succeeded || !isLoaded(label) { return .unloaded }
            let message = String(decoding: output.standardError, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed(message.isEmpty ? "launchctl stopped with \(output.termination)" : message)
        } catch {
            return .failed("launchctl couldn't be run")
        }
    }

    /// A label launchctl can be asked about as one service (`Launchd.isLabel`).
    static func isLabel(_ label: String) -> Bool {
        Launchd.isLabel(label)
    }
}
