import ArgumentParser
import Foundation
import RakerFoundation
import RakerModel
import ScanEngine

@main
struct RakerCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "raker",
        abstract: "Find what uses storage on your Mac.",
        discussion: """
        Developer harness for the Raker engines. Only `clean --execute`, `trash empty` and `root` remove \
        anything, and each asks first unless given --yes; `root` needs sudo.
        """,
        // Each of the app's areas lists its own commands, in its file in Areas/, so a command is
        // added there and this list stays as it is. Help shows them by area.
        groupedSubcommands: [
            ExploreArea.commands, CleanArea.commands, AppsArea.commands, SystemArea.commands, HistoryArea.commands,
        ]
    )
}

// MARK: - Shared helpers

enum Scanning {
    static func run(_ scope: ScanScope, quiet: Bool) async throws -> ScanReport {
        let showProgress = !quiet && isatty(STDERR_FILENO) == 1
        do {
            let report = try await ScanEngine().scan(scope) { progress in
                guard showProgress else { return }
                let line = "Scanning… \(progress.counters.items.formatted()) items, "
                    + ByteCount(progress.counters.allocatedBytes).formatted
                FileHandle.standardError.write(Data(("\r\u{1B}[2K" + line).utf8))
            }
            if showProgress { FileHandle.standardError.write(Data("\r\u{1B}[2K".utf8)) }
            return report
        } catch {
            if showProgress { FileHandle.standardError.write(Data("\r\u{1B}[2K".utf8)) }
            throw ValidationError(Output.describe(error))
        }
    }
}

enum Output {
    static func row(_ label: String, size: UInt64, detail: String) -> String {
        let sizeText = ByteCount(size).formatted
        let padded = label.count < 60 ? label + String(repeating: " ", count: 60 - label.count) : label
        let sizeColumn = String(repeating: " ", count: max(0, 10 - sizeText.count)) + sizeText
        return detail.isEmpty ? "\(padded) \(sizeColumn)" : "\(padded) \(sizeColumn)   \(detail)"
    }

    static func printSummary(_ report: ScanReport, showSkipped: Bool) {
        let seconds = Double(report.duration.components.seconds)
            + Double(report.duration.components.attoseconds) / 1e18
        var line = "\nScanned \(report.tree.count.formatted()) items in \(seconds.formatted(.number.precision(.fractionLength(2)))) s"
        if !report.completed { line += " (cancelled, partial results)" }
        if !report.skipped.isEmpty {
            line += ". \(report.skipped.count) location(s) couldn't be read"
            if !showSkipped { line += " (--show-skipped lists them)" }
        }
        print(line + ".")
        guard showSkipped else { return }
        for location in report.skipped {
            print("  skipped \(location.path): \(describe(location))")
        }
    }

    /// A location a scan couldn't read, named by what keeps it closed: privacy-protected, with the
    /// area to allow; root-only, which an administrator can measure; or SIP-protected, which no
    /// app may read.
    static func describe(_ location: SkippedLocation) -> String {
        switch location.protection {
        case .privacy: "privacy-protected, " + describe(location.reason)
        case .rootOnly: "root-only, readable only by root; an administrator can measure it with sudo"
        case .systemIntegrity: "SIP-protected; macOS looks after it, and no app may read it"
        case nil: describe(location.reason)
        }
    }

    /// The gap's name alone: privacy-protected, root-only, SIP-protected or not read.
    static func gapName(_ location: SkippedLocation) -> String {
        switch location.protection {
        case .privacy: "privacy-protected"
        case .rootOnly: "root-only"
        case .systemIntegrity: "SIP-protected"
        case nil: "not read"
        }
    }

    static func describe(_ reason: SkippedLocation.Reason) -> String {
        switch reason {
        case .permissionDenied(let area):
            switch area {
            case .rootOnly: return "readable only by root"
            case .desktop, .documents, .downloads: return "needs access to the \(area.rawValue.capitalized) folder"
            case .removableVolumes, .networkVolumes: return "needs access to the volume"
            default: return "needs Full Disk Access (\(area.rawValue))"
            }
        case .notFound: return "disappeared during the scan"
        case .ioError(let code): return "I/O error \(code)"
        }
    }

    static func describe(_ error: any Error) -> String {
        switch error as? ScanError {
        case .rootNotFound(let path): return "No such folder: \(path)"
        case .rootNotDirectory(let path): return "Not a folder: \(path)"
        case .rootUnreadable(let path, let code): return "Can't read \(path) (\(code))"
        case nil: return error.localizedDescription
        }
    }

    static func printJSON(_ value: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        print(String(decoding: try encoder.encode(value), as: UTF8.self))
    }
}
