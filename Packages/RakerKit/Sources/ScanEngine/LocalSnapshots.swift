import FileSystemKit
import Foundation
import RakerModel

/// A local snapshot of the startup disk, as `tmutil listlocalsnapshots /` names it.
public struct LocalSnapshot: Sendable, Hashable, Identifiable, Codable {
    /// Who made it, from its name.
    public enum Maker: String, Sendable, Hashable, Codable {
        /// Time Machine, about every hour while it backs up: `com.apple.TimeMachine.<date>.local`.
        case timeMachine
        /// macOS, around a software update: `com.apple.os.update-…`.
        case softwareUpdate
        /// Another app, such as a backup app that keeps snapshots of its own.
        case otherApp
    }

    /// The snapshot's name, such as com.apple.TimeMachine.2026-12-12-101530.local.
    public let name: String
    /// When it was taken, from the date in its name; nil when the name has none.
    public let date: Date?
    public let maker: Maker

    public var id: String { name }

    public init(name: String, date: Date?, maker: Maker) {
        self.name = name
        self.date = date
        self.maker = maker
    }
}

/// The startup disk's local snapshots, from `tmutil listlocalsnapshots /`, and what they and
/// purgeable space mean. Raker only lists them: each is a restore point macOS manages and deletes
/// on its own when space is needed.
///
/// macOS doesn't report how much space a snapshot holds. What snapshots hold is either in the
/// purgeable space macOS counts as available, or, for what macOS doesn't count that way, in the
/// used space System Settings files under System Data.
public enum LocalSnapshots {
    public static let tmutil = "/usr/bin/tmutil"

    /// Why the snapshots couldn't be listed.
    public enum Problem: Error, Sendable, Hashable {
        /// tmutil couldn't be started.
        case couldNotRun
        /// tmutil ran and failed, saying this.
        case failed(String)
        case timedOut
    }

    /// The command that lists the snapshots of the volume mounted at `volume`.
    public static func command(volume: String = "/") -> ProcessRunner.Command {
        ProcessRunner.Command(tmutil, ["listlocalsnapshots", volume], timeout: .seconds(20))
    }

    /// Lists the local snapshots of the volume mounted at `volume`, oldest first.
    public static func list(volume: String = "/", runner: any ProcessRunning = ProcessRunner(),
                            timeZone: TimeZone = .current) -> Result<[LocalSnapshot], Problem> {
        let output: ProcessRunner.Output
        do {
            output = try runner.run(command(volume: volume))
        } catch {
            return .failure(.couldNotRun)
        }
        if output.timedOut { return .failure(.timedOut) }
        guard output.succeeded else {
            let said = String(decoding: output.standardError.isEmpty ? output.standardOutput : output.standardError, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(.failed(String(said.prefix(300))))
        }
        return .success(parse(output.text, timeZone: timeZone))
    }

    /// The snapshots `tmutil listlocalsnapshots` printed, oldest first: one name per line, after a
    /// heading such as "Snapshots for disk /:" or "Snapshots for volume group containing disk /:",
    /// which older versions of macOS left out.
    public static func parse(_ output: String, timeZone: TimeZone = .current) -> [LocalSnapshot] {
        var seen = Set<String>()
        let snapshots = output.split(whereSeparator: \.isNewline).compactMap { line -> LocalSnapshot? in
            let name = line.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !isHeading(name), !name.contains(" "), seen.insert(name).inserted else { return nil }
            return LocalSnapshot(name: name, date: date(in: name, timeZone: timeZone), maker: maker(of: name))
        }
        return snapshots.sorted { first, second in
            switch (first.date, second.date) {
            case let (a?, b?) where a != b: a < b
            case (nil, _?): false
            case (_?, nil): true
            default: first.name < second.name
            }
        }
    }

    static func isHeading(_ line: String) -> Bool {
        line.hasSuffix(":") || line.lowercased().hasPrefix("snapshots for ")
    }

    static func maker(of name: String) -> LocalSnapshot.Maker {
        if name.hasPrefix("com.apple.TimeMachine.") { return .timeMachine }
        if name.hasPrefix("com.apple.os.update") { return .softwareUpdate }
        return .otherApp
    }

    /// The date and time in a snapshot's name, such as 2026-12-12-101530, read in the Mac's time
    /// zone, as Time Machine writes it.
    static func date(in name: String, timeZone: TimeZone) -> Date? {
        let characters = Array(name.utf8)
        // yyyy-MM-dd-HHmmss: 17 characters, digits and hyphens in fixed places.
        let pattern: [Bool] = [true, true, true, true, false, true, true, false, true, true, false, true, true, true, true, true, true]
        guard characters.count >= pattern.count else { return nil }
        for start in 0 ... characters.count - pattern.count {
            let window = characters[start ..< start + pattern.count]
            let matches = zip(window, pattern).allSatisfy { byte, isDigit in
                isDigit ? (byte >= 0x30 && byte <= 0x39) : byte == 0x2D
            }
            // Not part of a longer run of digits.
            let before = start > 0 ? characters[start - 1] : 0
            let after = start + pattern.count < characters.count ? characters[start + pattern.count] : 0
            guard matches, !(before >= 0x30 && before <= 0x39), !(after >= 0x30 && after <= 0x39) else { continue }
            let text = String(decoding: window, as: UTF8.self)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone
            formatter.dateFormat = "yyyy-MM-dd-HHmmss"
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }

    // MARK: What they mean

    /// What a local snapshot is, and why it holds on to space.
    public static let explanation = "A local snapshot is a read-only picture of the startup disk. Time Machine takes one "
        + "about every hour while it backs up, so files can be restored even while the backup disk is away, and macOS "
        + "takes one around a software update. A snapshot keeps the space of every file deleted or changed since it "
        + "was taken, so removing files frees that space only once the snapshots holding them are gone. Time Machine "
        + "keeps each one for 24 hours, and macOS deletes them sooner when the disk runs low on space."

    /// Why Raker leaves snapshots alone.
    public static let leftAlone = "Raker never deletes a snapshot: each is a restore point macOS manages, and macOS "
        + "deletes them on its own when space is needed. macOS doesn't report how much space each one holds."

    /// What purgeable space is.
    public static let purgeableExplanation = "Purgeable space is space macOS counts as available because it can free "
        + "it on its own when an app needs room: local snapshots, iCloud Drive files it can download again, and "
        + "caches apps marked as purgeable. Finder and System Settings include it in the space they show as "
        + "available, and leave it out of System Data; it isn't free until macOS frees it."

    /// What the snapshots' space has to do with System Data.
    public static let systemDataNote = "What local snapshots hold is in purgeable space, which System Settings counts "
        + "as available, or, for what macOS doesn't count that way, in System Data, among what Raker can't attribute."
}
