import ArgumentParser
import Foundation
import Persistence
import RakerFoundation
import RakerModel
import ScanEngine

struct Snapshots: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Save and inspect historical folder sizes. Never cleans source files.",
        subcommands: [Capture.self, List.self, Show.self, Remove.self], defaultSubcommand: List.self)

    struct Storage: ParsableArguments {
        @Option(help: "Raker's database file. Defaults to Application Support.")
        var database: String?

        @Option(help: "Where Raker stores its snapshot files.")
        var snapshotDirectory: String?

        func open() throws -> SnapshotStore {
            let url =
                database.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
                ?? AppPaths.database
            let directory =
                snapshotDirectory.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
                ?? url.deletingLastPathComponent().appendingPathComponent("Snapshots", isDirectory: true)
            return try AppDatabase.open(at: url).snapshots(directory: directory)
        }
    }

    struct Capture: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Scan a folder and save a size baseline.")
        @Argument(help: "Folder to scan.") var path: String
        @Option(
            help:
                "Keep files and folders using at least this many bytes (default 10 MB). The scanned folder is always kept.")
        var minimumBytes = SnapshotCapture.defaultMinimumBytes
        @Flag(help: "Print the saved snapshot's metadata as JSON.") var json = false
        @OptionGroup var storage: Storage

        func run() async throws {
            let report = try await Scanning.run(ScanScope(path: path), quiet: json)
            let snapshot = try SnapshotCapture.make(report, minimumBytes: minimumBytes)
            try storage.open().save(snapshot)
            if json {
                try Output.printJSON(snapshot.summary)
            } else {
                print("Saved scan \(snapshot.summary.id.uuidString)")
                print(
                    "\(snapshot.summary.rootPath): \(snapshot.summary.retainedItemCount) retained items from \(snapshot.summary.scannedItemCount) scanned."
                )
                print(
                    "\(snapshot.summary.skipped.count) skipped locations; items of \(ByteCount(minimumBytes).formatted) and up. Source files were not changed."
                )
            }
        }
    }

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List saved scans.")
        @Flag(help: "Print JSON.") var json = false
        @OptionGroup var storage: Storage

        func run() throws {
            let snapshots = try storage.open().list()
            if json {
                try Output.printJSON(snapshots)
                return
            }
            if snapshots.isEmpty {
                print("No saved scans. Use snapshots capture <folder> to create a baseline.")
            }
            for snapshot in snapshots {
                print("\(snapshot.id.uuidString)  \(snapshot.capturedAt.formatted())  \(snapshot.rootPath)")
            }
        }
    }

    struct Show: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Read a saved scan as JSON. This does not rescan or clean.")
        @Argument(help: "Saved scan identifier.") var id: String
        @OptionGroup var storage: Storage

        func run() throws {
            guard let uuid = UUID(uuidString: id) else {
                throw ValidationError("Expected a saved scan UUID.")
            }
            try Output.printJSON(storage.open().load(uuid))
        }
    }

    struct Remove: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Remove one saved baseline from Raker's history; keep all source files.")
        @Argument(help: "Saved scan identifier.") var id: String
        @OptionGroup var storage: Storage

        func run() throws {
            guard let uuid = UUID(uuidString: id) else {
                throw ValidationError("Expected a saved scan UUID.")
            }
            try storage.open().remove(uuid)
            print("Removed saved scan \(uuid.uuidString). Source files were not changed.")
        }
    }
}
