import ArgumentParser
import FileSystemKit
import Foundation
import RakerFoundation
import RakerModel
import ScanEngine
import SpaceIndex
import SystemKit

/// The commands behind the app's Explore area: sizes, the largest items, Downloads, large and old
/// files, screenshots and downloaded media, duplicates, and what a location is.
enum ExploreArea {
    static let commands = CommandGroup(name: "Explore", subcommands: [
        DiskUsage.self, Largest.self, Downloads.self, Large.self, ScreenshotsCommand.self, MediaCommand.self, Dupes.self,
        Explain.self,
    ])
}

// MARK: - screenshots

struct ScreenshotsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "screenshots",
        abstract: "List screenshots and screen recordings by month. Nothing is changed.",
        discussion: """
        Looks where the Screenshot app saves them (the Desktop, unless you chose another folder) and \
        wherever else Spotlight knows of them in your home folder, and keeps only the files macOS \
        marked as screen captures. Remove them in the app's Explore › Screenshots & Media, which moves \
        them to the Trash. Reading Desktop, Documents or Downloads may make macOS ask whether the \
        terminal may; --no-spotlight keeps to the screenshot folder.
        """
    )

    @Option(help: ArgumentHelp("Look in this folder instead of the one the Screenshot app saves to.", valueName: "folder"))
    var folder: String?

    @Option(help: ArgumentHelp("Look in this home folder instead of yours.", valueName: "folder"))
    var home: String?

    @Flag(help: "Don't ask Spotlight: look in the screenshot folder only.")
    var noSpotlight = false

    @Flag(help: "Print JSON instead of text.")
    var json = false

    func run() throws {
        let home = home.map(Text.absolute) ?? NSHomeDirectory()
        let location = folder.map { ScreenshotLocation(folder: Text.absolute($0), isChosen: true) } ?? ScreenshotLocation.current(home: home)
        let rules = StoredRules.load()
        let finder = ScreenshotFinder(
            home: home, location: location, spotlight: noSpotlight ? nil : ProcessRunner(), metadata: SystemFileMetadata(),
            exclusions: rules.exclusions, lockedOriginals: rules.lockedOriginals, managedData: loadManagedData())
        guard let report = finder.find() else { throw ExitCode.failure }
        if json {
            try Output.printJSON(ScreenshotsJSON(report))
            return
        }
        let bytes = report.findings.reduce(UInt64(0)) { $0 &+ $1.size.allocated }
        let place = Text.abbreviated(report.location.folder)
        print("Screenshots in \(place)\(report.spotlightAnswered ? " and wherever Spotlight knows of them" : ""): "
            + "\(report.findings.count.formatted()), \(ByteCount(bytes).formatted)")
        if report.folderRefused {
            print("macOS kept Raker out of \(place): give the terminal Full Disk Access or access to that folder.")
        }
        if !noSpotlight, !report.spotlightAnswered {
            print("Spotlight didn't answer, so only \(place) was looked in.")
        }
        var month: String?
        for finding in report.findings {
            guard case .file(let ref) = finding.subject else { continue }
            let taken = ScreenshotFinder.takenDate(of: finding)
            let title = taken.map { $0.formatted(.dateTime.month(.wide).year()) } ?? "Date unknown"
            if title != month {
                month = title
                let members = report.findings.filter {
                    (ScreenshotFinder.takenDate(of: $0).map { $0.formatted(.dateTime.month(.wide).year()) } ?? "Date unknown") == title
                }
                print("\n" + Output.row(title, size: members.reduce(0) { $0 &+ $1.size.allocated },
                                        detail: "\(members.count.formatted()) item\(members.count == 1 ? "" : "s")"))
            }
            var details = [taken.map { "taken \($0.formatted(date: .abbreviated, time: .shortened))" } ?? ""]
            if finding.constraints.contains(where: { if case .synced = $0 { true } else { false } }) { details.append("synced") }
            print(Output.row("  " + Text.abbreviated(ref.path), size: finding.size.allocated,
                             detail: details.filter { !$0.isEmpty }.joined(separator: ", ")))
        }
    }
}

/// `raker screenshots --json`.
struct ScreenshotsJSON: Encodable {
    struct Item: Encodable {
        let path: String
        let allocatedBytes: UInt64
        let taken: Date?
        /// The month it was taken in, such as 2026-12.
        let month: String?
        let recording: Bool
        let synced: Bool
    }

    let folder: String
    let folderChosen: Bool
    let folderRefused: Bool
    let spotlightAnswered: Bool
    let screenshots: [Item]

    init(_ report: ScreenshotFinder.Report) {
        folder = report.location.folder
        folderChosen = report.location.isChosen
        folderRefused = report.folderRefused
        spotlightAnswered = report.spotlightAnswered
        screenshots = report.findings.compactMap { finding in
            guard case .file(let ref) = finding.subject else { return nil }
            let taken = ScreenshotFinder.takenDate(of: finding)
            let month = taken.map { date -> String in
                let parts = Calendar(identifier: .gregorian).dateComponents(in: .current, from: date)
                return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
            }
            return Item(path: ref.path, allocatedBytes: finding.size.allocated, taken: taken, month: month,
                        recording: ScreenshotFinder.isRecording(ref.path),
                        synced: finding.constraints.contains { if case .synced = $0 { true } else { false } })
        }
    }
}

// MARK: - media

struct MediaCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "media",
        abstract: "Show what Music, TV and Podcasts keep downloaded. Nothing is changed.",
        discussion: """
        Each app removes its own downloads, and the output says how: Raker never removes these files, \
        since each app keeps its own record of them. Reading Podcasts' folder may make macOS ask \
        whether the terminal may read other apps' data.
        """
    )

    @Option(help: ArgumentHelp("Look in this home folder instead of yours.", valueName: "folder"))
    var home: String?

    @Flag(help: "Print JSON instead of text.")
    var json = false

    func run() throws {
        guard let media = DownloadedMedia.measure(home: home.map(Text.absolute) ?? NSHomeDirectory()) else { throw ExitCode.failure }
        if json {
            try Output.printJSON(media.map(MediaJSON.init))
            return
        }
        for (index, app) in media.enumerated() {
            if index > 0 { print("") }
            let parts = app.parts.prefix(3).map { "\($0.name) \(ByteCount($0.bytes).formatted)" }.joined(separator: " · ")
            let state = app.isRefused && app.bytes == 0 ? "macOS kept Raker out of its folder"
                : app.folders.isEmpty || app.bytes == 0 ? "nothing downloaded" : parts
            print(Output.row(app.app.name, size: app.bytes, detail: state + (app.isPartial ? ", partly unreadable" : "")))
            if app.bytes > 0 { print("  " + app.app.howToRemove) }
        }
    }
}

/// One app in `raker media --json`.
struct MediaJSON: Encodable {
    struct Part: Encodable {
        let name: String
        let allocatedBytes: UInt64
    }

    let app: String
    let bundleID: String
    let folders: [String]
    let allocatedBytes: UInt64
    let parts: [Part]
    let partial: Bool
    let refused: Bool
    let howToRemove: String

    init(_ media: MediaDownloads) {
        app = media.app.name
        bundleID = media.app.bundleID
        folders = media.folders
        allocatedBytes = media.bytes
        parts = media.parts.map { Part(name: $0.name, allocatedBytes: $0.bytes) }
        partial = media.isPartial
        refused = media.isRefused
        howToRemove = media.app.howToRemove
    }
}

// MARK: - du

struct DiskUsage: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "du",
        abstract: "Show the largest items under a folder, or on the whole startup disk, as a tree."
    )

    @Argument(help: "Folder to scan.")
    var path = "."

    @Option(name: .shortAndLong, help: "How many levels to show.")
    var depth = 1

    @Option(name: .shortAndLong, help: "Items to show per folder.")
    var top = 12

    @Flag(help: "Descend into other volumes mounted inside the folder.")
    var crossMounts = false

    @Flag(help: """
        Scan the whole startup disk instead of a folder: its Data volume once, with macOS and the \
        disk's other volumes as one item each, compared with what macOS reports as used.
        """)
    var disk = false

    @Flag(help: "List every location that couldn't be read.")
    var showSkipped = false

    @Flag(help: "Print JSON instead of text.")
    var json = false

    func validate() throws {
        guard disk else { return }
        if path != "." { throw ValidationError("--disk scans the whole startup disk; leave out the folder.") }
        if crossMounts { throw ValidationError("--disk stays on the startup disk; leave out --cross-mounts.") }
    }

    func run() async throws {
        let scope: ScanScope
        if disk {
            guard let startup = StartupDisk.current() else {
                throw ValidationError("This Mac's startup disk has no Data volume of its own to scan.")
            }
            scope = .wholeDisk(startup)
        } else {
            scope = ScanScope(path: path, crossesMountPoints: crossMounts)
        }
        let report = try await Scanning.run(scope, quiet: json)
        let tree = report.tree
        if json {
            try Output.printJSON(DiskUsageJSON(tree: tree, depth: depth, top: top, report: report))
            return
        }
        print(Output.row(tree.path(of: tree.root), size: tree.allocatedSize(of: tree.root),
                         detail: "\(tree.descendantCount(of: tree.root).formatted()) items"))
        printChildren(of: tree.root, in: tree, prefix: "", level: 1)
        if showSkipped, !report.skipped.isEmpty {
            // The gaps, each named by what keeps it closed.
            let seconds = Double(report.duration.components.seconds) + Double(report.duration.components.attoseconds) / 1e18
            print("\nScanned \(tree.count.formatted()) items in \(seconds.formatted(.number.precision(.fractionLength(2)))) s"
                + (report.completed ? "" : " (cancelled, partial results)")
                + ". \(report.skipped.count) location(s) couldn't be read.")
            for location in report.skipped {
                print("  skipped \(location.path): \(Output.describe(location))")
            }
        } else {
            Output.printSummary(report, showSkipped: false)
        }
        if let startup = report.scope.startupDisk, let space = try? VolumeInfo.space(containing: startup.root) {
            let used = space.total - min(space.total, space.availableIncludingPurgeable)
            let counted = tree.allocatedSize(of: tree.root)
            let share = used > 0 ? (Double(counted) / Double(used)).formatted(.percent.precision(.fractionLength(1))) : "–"
            print("\(tree.rootName): macOS reports \(ByteCount(used).formatted) used (its size less what's available, "
                + "purgeable space counting as available); the scan accounts for \(ByteCount(counted).formatted), \(share).")
        }
    }

    private func printChildren(of index: SizeTree.Index, in tree: SizeTree, prefix: String, level: Int) {
        guard level <= depth else { return }
        let children = tree.largestChildren(of: index)
        let shown = children.prefix(top)
        for (position, child) in shown.enumerated() {
            let isLast = position == shown.count - 1 && children.count <= top
            let branch = isLast ? "└─ " : "├─ "
            let isFolder = tree.kind(of: child) == .directory
            let detail = isFolder ? "\(tree.descendantCount(of: child).formatted()) items" : ""
            let name = tree.name(of: child) + (isFolder ? "/" : "")
            print(Output.row(prefix + branch + name, size: tree.allocatedSize(of: child), detail: detail))
            if isFolder {
                printChildren(of: child, in: tree, prefix: prefix + (isLast ? "   " : "│  "), level: level + 1)
            }
        }
        if children.count > top {
            let rest = children.dropFirst(top).reduce(UInt64(0)) { $0 + tree.allocatedSize(of: $1) }
            print(Output.row(prefix + "└─ \(children.count - top) more", size: rest, detail: ""))
        }
    }
}

// MARK: - largest

struct Largest: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List the largest files under a folder.")

    @Argument(help: "Folder to scan.")
    var path = "."

    @Option(name: .shortAndLong, help: "How many files to list.")
    var count = 20

    @Flag(help: "Print JSON instead of text.")
    var json = false

    func run() async throws {
        let report = try await Scanning.run(ScanScope(path: path), quiet: json)
        let tree = report.tree
        let files = tree.largestFiles(limit: count)
        if json {
            try Output.printJSON(files.map { FileJSON(tree: tree, index: $0) })
            return
        }
        for index in files {
            let modified = tree.modificationDate(of: index).formatted(date: .abbreviated, time: .omitted)
            print(Output.row(tree.path(of: index), size: tree.allocatedSize(of: index), detail: modified))
        }
        Output.printSummary(report, showSkipped: false)
    }
}

// MARK: - JSON

struct FileJSON: Encodable {
    let path: String
    let allocatedBytes: UInt64
    let logicalBytes: UInt64
    let reclaimableBytes: UInt64?
    let modified: Date

    init(tree: SizeTree, index: SizeTree.Index) {
        let size = tree.size(of: index)
        path = tree.path(of: index)
        allocatedBytes = size.allocated
        logicalBytes = size.logical
        reclaimableBytes = size.reclaimable
        modified = tree.modificationDate(of: index)
    }
}

struct DiskUsageJSON: Encodable {
    struct Node: Encodable {
        let name: String
        let kind: String
        let allocatedBytes: UInt64
        let reclaimableBytes: UInt64?
        let items: Int
        let children: [Node]?
    }

    let root: Node
    let durationSeconds: Double
    /// An estimate of the memory the size tree keeps, for the benchmarks' budget.
    let treeStorageBytes: Int
    let completed: Bool
    let skipped: [String]

    init(tree: SizeTree, depth: Int, top: Int, report: ScanReport) {
        func node(_ index: SizeTree.Index, level: Int) -> Node {
            let isFolder = tree.kind(of: index) == .directory
            let children = isFolder && level < depth
                ? tree.largestChildren(of: index, limit: top).map { node($0, level: level + 1) }
                : nil
            return Node(
                name: index == tree.root ? tree.rootPath : tree.name(of: index),
                kind: isFolder ? "folder" : "file",
                allocatedBytes: tree.allocatedSize(of: index),
                reclaimableBytes: tree.size(of: index).reclaimable,
                items: tree.descendantCount(of: index),
                children: children
            )
        }
        root = node(tree.root, level: 0)
        treeStorageBytes = tree.storageBytes
        durationSeconds = Double(report.duration.components.seconds)
            + Double(report.duration.components.attoseconds) / 1e18
        completed = report.completed
        skipped = report.skipped.map(\.path)
    }
}
