import ArgumentParser
import FileSystemKit
import Foundation
import RakerFoundation
import RakerModel
import ScanEngine
import SpaceIndex

/// The commands behind the app's Explore area: sizes, the largest items, Downloads, large and old
/// files, duplicates, and what a location is.
enum ExploreArea {
    static let commands = CommandGroup(name: "Explore", subcommands: [
        DiskUsage.self, Largest.self, Downloads.self, Large.self, Dupes.self, Explain.self,
    ])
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
                print("  skipped \(location.path): \(Self.describe(location))")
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

    /// A gap by what keeps it closed: privacy-protected, root-only or SIP-protected, with the fix.
    static func describe(_ location: SkippedLocation) -> String {
        switch location.protection {
        case .privacy: "privacy-protected; " + Output.describe(location.reason)
        case .rootOnly: "root-only; an administrator can measure it with sudo"
        case .systemIntegrity: "SIP-protected; macOS looks after it, and no app may read it"
        case nil: Output.describe(location.reason)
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
