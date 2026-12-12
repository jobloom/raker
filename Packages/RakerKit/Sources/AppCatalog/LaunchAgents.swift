import Darwin
import FileSystemKit
import Foundation

/// The person's launch agents as launchd runs them in their session: whether one is loaded, and
/// unloading it once its plist is gone, so what it starts stops now instead of at the next login.
/// It runs `/bin/launchctl` through the process runner, with argument lists only.
public struct LaunchAgents: Sendable {
    /// What unloading an agent did.
    public enum Unloading: Sendable, Hashable {
        case unloaded
        /// It wasn't loaded, so there was nothing to stop.
        case notLoaded
        /// launchctl couldn't unload it; the words are its own.
        case failed(String)
    }

    static let launchctl = "/bin/launchctl"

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
        guard let data = FileManager.default.contents(atPath: plist),
              let agent = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let label = agent["Label"] as? String, isLabel(label)
        else { return nil }
        return label
    }

    /// Whether the agent with this label is loaded in the person's session.
    public func isLoaded(_ label: String) -> Bool {
        guard Self.isLabel(label),
              let output = try? runner.run(ProcessRunner.Command(Self.launchctl, ["print", "\(domain)/\(label)"], timeout: .seconds(10)))
        else { return false }
        return output.succeeded
    }

    /// Unloads the agent from the person's session, if it's loaded there.
    public func unload(_ label: String) -> Unloading {
        guard Self.isLabel(label) else { return .failed("“\(label)” isn't a launchd label") }
        guard isLoaded(label) else { return .notLoaded }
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

    /// A label launchctl can be asked about as one service: no slash, which would name another
    /// domain or service, no space or control character, and not too long.
    static func isLabel(_ label: String) -> Bool {
        !label.isEmpty && label.utf8.count <= 255
            && !label.contains { $0 == "/" || $0.isWhitespace || ($0.asciiValue.map { $0 < 0x20 || $0 == 0x7F } ?? false) }
    }
}
