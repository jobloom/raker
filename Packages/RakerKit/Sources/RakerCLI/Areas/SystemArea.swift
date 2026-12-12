import ArgumentParser
import FileSystemKit
import Foundation
import RakerFoundation
import RakerModel
import ScanEngine

/// The commands behind the app's System area: the disk's capacity, what System Data is made of,
/// local snapshots and purgeable space, the Mac's readings, and the few jobs only root can do
/// (`raker root`, with sudo).
enum SystemArea {
    static let commands = CommandGroup(name: "System", subcommands: [
        Volume.self, SystemData.self, LocalSnapshotsCommand.self, Performance.self, RootCommand.self,
    ])
}

// MARK: - volume

struct Volume: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show capacity of the volume that holds a path.")

    @Argument(help: "Any path on the volume.")
    var path = "/"

    func run() throws {
        let space = try VolumeInfo.space(containing: path)
        let name = VolumeInfo.name(containing: path) ?? path
        print(name)
        print(Output.row("  Capacity", size: space.total, detail: ""))
        print(Output.row("  Used", size: space.used, detail: ""))
        print(Output.row("  Free", size: space.free, detail: ""))
        print(Output.row("  Available, including purgeable", size: space.availableIncludingPurgeable, detail: ""))
        print(Output.row("  Purgeable (estimate)", size: space.purgeableEstimate, detail: ""))
    }
}

// MARK: - system-data

struct SystemData: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "system-data",
        abstract: "Explain System Data: what System Settings › Storage counts there, and what it's made of.",
        discussion: """
        System Settings adds up its other categories (macOS, Applications, your files, iCloud Drive, \
        Mail, Messages, Developer, iOS Files, Music Creation, the Trash, other users) and shows the \
        rest of the used space as System Data, leaving purgeable space out as available. This does \
        the same sum with what it measures, then names the parts: swap and the sleep image, caches \
        and temporary files, logs, simulator runtimes, VM and container disks, Mail downloads, \
        indexes, macOS's other volumes, hidden items in your home folder and app data in your \
        Library. What no part takes is shown as not attributed. Reads only; changes nothing.

        Folders only root can read are measured with an administrator's password, never on their \
        own: the command prints the exact `raker root measure` to run with sudo, whose JSON \
        --root-measurements takes in.
        """
    )

    @Flag(help: "Print JSON instead of text.")
    var json = false

    @Flag(help: "List every place counted in each part, not just the largest.")
    var details = false

    @Option(help: ArgumentHelp(
        "JSON from `sudo raker root measure --json <folders>` to take in; - reads it from standard input.",
        valueName: "file"))
    var rootMeasurements: String?

    func run() throws {
        let environment = SystemDataEnvironment.current()
        let space = try VolumeInfo.space(containing: "/")
        let snapshots = LocalSnapshots.list()
        let showProgress = !json && isatty(STDERR_FILENO) == 1
        guard var measurement = SystemDataExplainer.measure(
            environment: environment, space: space, snapshots: snapshots,
            progress: { measured, total in
                guard showProgress else { return }
                FileHandle.standardError.write(Data("\r\u{1B}[2KMeasuring… \(measured) of \(total) places".utf8))
            })
        else { throw ExitCode.failure }
        if showProgress { FileHandle.standardError.write(Data("\r\u{1B}[2K".utf8)) }
        if let source = rootMeasurements {
            let data = source == "-"
                ? FileHandle.standardInput.readDataToEndOfFile()
                : try Data(contentsOf: URL(fileURLWithPath: source))
            do {
                measurement.merge(try RootFolderMeasurement.decode(String(decoding: data, as: UTF8.self)))
            } catch {
                throw ValidationError("That isn't what `raker root measure --json` prints.")
            }
        }
        let report = measurement.report
        if json {
            try Output.printJSON(SystemDataJSON(report, home: environment.home))
            return
        }
        SystemDataText.print(report, home: environment.home, details: details)
    }
}

/// What `raker system-data` prints.
enum SystemDataText {
    static func print(_ report: SystemDataReport, home: String, details: Bool) {
        let name = VolumeInfo.name(containing: "/").flatMap { $0.isEmpty ? nil : $0 } ?? "the startup disk"
        Swift.print("System Data on \(name), as System Settings counts it: about \(ByteCount(report.total).formatted)")
        Swift.print(Output.row("  Used, leaving out \(ByteCount(report.space.purgeableEstimate).formatted) purgeable",
                               size: report.used, detail: ""))
        Swift.print(Output.row("  Less what System Settings counts apart", size: report.categoriesBytes, detail: ""))
        for category in report.categories where category.bytes > 0 || category.isPartial {
            Swift.print(Output.row("    \(category.category.title)", size: category.bytes, detail: category.isPartial ? "partly read" : ""))
        }
        Swift.print("\nWhat it's made of:")
        let shown = report.segments.filter { $0.part != .localSnapshots && ($0.bytes > 0 || $0.isPartial) }
            .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.part.title < $1.part.title }
        for segment in shown {
            Swift.print(Output.row("  \(segment.part.title)", size: segment.bytes, detail: note(for: segment)))
            let places = details ? segment.locations : Array(segment.locations.filter { $0.bytes > 0 }.prefix(3))
            for location in places {
                Swift.print(Output.row("      \(abbreviated(location.path, home: home))", size: location.bytes, detail: note(for: location)))
            }
        }
        Swift.print(Output.row("  \(SystemDataPart.unaccountedTitle)", size: report.unaccounted, detail: ""))
        if report.partsExceedEstimate {
            Swift.print("  The parts come to more than System Settings would leave for System Data, likely because macOS "
                + "counts part of them as purgeable, so the total is the parts.")
        }
        let empty = report.segments.filter { $0.bytes == 0 && $0.part != .localSnapshots && !$0.isPartial }
        if !empty.isEmpty {
            Swift.print("  None found: " + empty.map { $0.part.title.lowercased() }.joined(separator: ", ") + ".")
        }

        Swift.print("")
        switch report.snapshots {
        case .success(let snapshots) where snapshots.isEmpty:
            Swift.print("Local snapshots: none.")
        case .success(let snapshots):
            Swift.print("Local snapshots: \(snapshots.count). macOS doesn't report the space they hold; `raker local-snapshots` lists them.")
        case .failure:
            Swift.print("Local snapshots: couldn't be listed (`tmutil listlocalsnapshots /`).")
        case nil:
            break
        }
        Swift.print("Purgeable: \(ByteCount(report.space.purgeableEstimate).formatted), which System Settings counts as available.")

        if !report.refusedInHome.isEmpty {
            Swift.print("\nmacOS privacy protection kept Raker out of \(report.refusedInHome.count) place(s) in your home folder; "
                + "Full Disk Access for this terminal opens them:")
            for path in report.refusedInHome.prefix(details ? .max : 5) { Swift.print("  \(abbreviated(path, home: home))") }
        }
        for (path, why) in report.rootRefusals.sorted(by: { $0.key < $1.key }) {
            Swift.print("Root didn't measure \(path): \(why).")
        }
        if !report.rootFolders.isEmpty {
            let raker = Bundle.main.executablePath ?? "raker"
            let folders = report.rootFolders.map(quoted).joined(separator: " ")
            Swift.print("\n\(report.rootFolders.count) folder(s) only root can read in full. To measure them, with an administrator's password:")
            Swift.print("  sudo \(quoted(raker)) root measure --json \(folders) | \(quoted(raker)) system-data --root-measurements -")
        }
    }

    static func note(for segment: SystemDataReport.Segment) -> String {
        var notes: [String] = []
        if segment.bytes == 0, segment.isPartial { notes.append("couldn't be read") } else if segment.isPartial { notes.append("partly read") }
        if segment.measuredByAdministrator { notes.append("measured as root") }
        return notes.joined(separator: ", ")
    }

    static func note(for location: SystemDataReport.Location) -> String {
        if location.isRefused { return "couldn't be read" }
        if location.source == .administrator { return "measured as root" + (location.isPartial ? ", partly read" : "") }
        return location.isPartial ? "partly read" : ""
    }

    static func abbreviated(_ path: String, home: String) -> String {
        path == home || path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// One argument for the shell, quoted only when it needs to be.
    static func quoted(_ argument: String) -> String {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:=+@%,")
        if !argument.isEmpty, argument.unicodeScalars.allSatisfy(plain.contains) { return argument }
        return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// `raker system-data --json`.
struct SystemDataJSON: Encodable {
    struct Location: Encodable {
        let path: String
        let bytes: UInt64
        let partial: Bool
        let unreadable: Bool
        let measuredBy: String
    }

    struct Part: Encodable {
        let id: String
        let title: String
        let bytes: UInt64
        let partial: Bool
        let locations: [Location]
    }

    struct Snapshot: Encodable {
        let name: String
        let date: Date?
        let madeBy: String
    }

    let usedBytes: UInt64
    let purgeableBytes: UInt64
    let countedApartBytes: UInt64
    let countedApart: [Part]
    let estimateBytes: UInt64
    let parts: [Part]
    let unattributedBytes: UInt64
    let totalBytes: UInt64
    let partsExceedEstimate: Bool
    let localSnapshots: [Snapshot]?
    let rootFolders: [String]
    let rootRefusals: [String: String]
    let unreadableInHome: [String]

    init(_ report: SystemDataReport, home: String) {
        func locations(_ items: [SystemDataReport.Location]) -> [Location] {
            items.map { Location(path: $0.path, bytes: $0.bytes, partial: $0.isPartial, unreadable: $0.isRefused, measuredBy: $0.source.rawValue) }
        }
        usedBytes = report.used
        purgeableBytes = report.space.purgeableEstimate
        countedApartBytes = report.categoriesBytes
        countedApart = report.categories.map {
            Part(id: $0.category.rawValue, title: $0.category.title, bytes: $0.bytes, partial: $0.isPartial, locations: locations($0.locations))
        }
        estimateBytes = report.estimate
        parts = report.segments.map {
            Part(id: $0.part.rawValue, title: $0.part.title, bytes: $0.bytes, partial: $0.isPartial, locations: locations($0.locations))
        }
        unattributedBytes = report.unaccounted
        totalBytes = report.total
        partsExceedEstimate = report.partsExceedEstimate
        localSnapshots = (try? report.snapshots?.get())?.map { Snapshot(name: $0.name, date: $0.date, madeBy: $0.maker.rawValue) }
        rootFolders = report.rootFolders
        rootRefusals = report.rootRefusals
        unreadableInHome = report.refusedInHome
    }
}

// MARK: - local-snapshots

struct LocalSnapshotsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "local-snapshots",
        abstract: "List the startup disk's local snapshots and purgeable space, and what they mean.",
        discussion: """
        Lists what `tmutil listlocalsnapshots /` names: Time Machine's hourly snapshots, macOS's own \
        around updates, and any another app made. Raker never deletes them: each is a restore point \
        macOS manages and deletes on its own when space is needed.
        """
    )

    @Flag(help: "Print JSON instead of text.")
    var json = false

    func run() throws {
        let space = try? VolumeInfo.space(containing: "/")
        let listed = LocalSnapshots.list()
        if json {
            try Output.printJSON(LocalSnapshotsJSON(listed: listed, space: space))
            return
        }
        switch listed {
        case .success(let snapshots) where snapshots.isEmpty:
            print("No local snapshots of the startup disk.")
        case .success(let snapshots):
            print("Local snapshots of the startup disk: \(snapshots.count)")
            for snapshot in snapshots {
                let when = snapshot.date?.formatted(date: .abbreviated, time: .shortened) ?? "date unknown"
                print("  \(when)  \(LocalSnapshotsText.maker(snapshot.maker))  \(snapshot.name)")
            }
        case .failure(let problem):
            print("The local snapshots couldn't be listed: \(LocalSnapshotsText.describe(problem)).")
        }
        if let space {
            print(Output.row("Purgeable (estimate)", size: space.purgeableEstimate, detail: ""))
            print(Output.row("Free", size: space.free, detail: ""))
            print(Output.row("Available, including purgeable", size: space.availableIncludingPurgeable, detail: ""))
        }
        print("")
        print(LocalSnapshots.explanation)
        print(LocalSnapshots.leftAlone)
        print(LocalSnapshots.purgeableExplanation)
        if case .failure = listed { throw ExitCode.failure }
    }
}

enum LocalSnapshotsText {
    static func maker(_ maker: LocalSnapshot.Maker) -> String {
        switch maker {
        case .timeMachine: "Time Machine"
        case .softwareUpdate: "software update"
        case .otherApp: "another app"
        }
    }

    static func describe(_ problem: LocalSnapshots.Problem) -> String {
        switch problem {
        case .couldNotRun: "tmutil couldn't be run"
        case .failed(let said): said.isEmpty ? "tmutil failed" : "tmutil said “\(said)”"
        case .timedOut: "tmutil ran out of time"
        }
    }
}

/// `raker local-snapshots --json`.
struct LocalSnapshotsJSON: Encodable {
    struct Snapshot: Encodable {
        let name: String
        let date: Date?
        let madeBy: String
    }

    let snapshots: [Snapshot]?
    let problem: String?
    let purgeableBytes: UInt64?
    let freeBytes: UInt64?
    let availableIncludingPurgeableBytes: UInt64?

    init(listed: Result<[LocalSnapshot], LocalSnapshots.Problem>, space: VolumeSpace?) {
        switch listed {
        case .success(let found):
            snapshots = found.map { Snapshot(name: $0.name, date: $0.date, madeBy: $0.maker.rawValue) }
            problem = nil
        case .failure(let failure):
            snapshots = nil
            problem = LocalSnapshotsText.describe(failure)
        }
        purgeableBytes = space?.purgeableEstimate
        freeBytes = space?.free
        availableIncludingPurgeableBytes = space?.availableIncludingPurgeable
    }
}
