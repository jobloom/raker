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
        @Option(help: "A Raker database to use instead of the app's. Needs --snapshot-directory.")
        var database: String?

        @Option(help: "The folder for that database's saved-scan files. Needs --database.")
        var snapshotDirectory: String?

        /// The app's store, or the pair given on the command line. A folder belongs to one
        /// database, so the two options only come together.
        func open() throws -> SnapshotStore {
            switch (database, snapshotDirectory) {
            case (nil, nil):
                return try AppDatabase.open().snapshots(directory: AppPaths.snapshots)
            case let (database?, directory?):
                return try AppDatabase.open(at: Self.url(database)).snapshots(directory: Self.url(directory))
            default:
                throw ValidationError(
                    "Use --database and --snapshot-directory together: saved-scan files belong to one database.")
            }
        }

        private static func url(_ path: String) -> URL {
            URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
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
            let saved = try storage.open().save(SnapshotCapture.make(report, minimumBytes: minimumBytes))
            if json {
                try Output.printJSON(saved)
                return
            }
            print("Saved scan \(saved.id.uuidString)")
            print(
                "\(saved.rootPath): kept \(saved.retainedItemCount.formatted()) of \(saved.scannedItemCount.formatted()) items, "
                    + "those of \(ByteCount(saved.minimumBytes).formatted) and up.")
            if saved.minimumBytes > saved.requestedMinimumBytes {
                print(
                    "Raised the minimum size from \(ByteCount(saved.requestedMinimumBytes).formatted) so the scan fits "
                        + "the \(ByteCount(UInt64(ScanSnapshot.maximumPayloadBytes)).formatted) limit for one saved scan.")
            }
            if saved.gapCount == 1 {
                print("1 location couldn't be read.")
            } else if saved.gapCount > 1 {
                print("\(saved.gapCount.formatted()) locations couldn't be read.")
            }
            print("The scanned files were not changed.")
        }
    }

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List saved scans.")
        @Flag(help: "Print JSON.") var json = false
        @OptionGroup var storage: Storage

        func run() throws {
            let scans = try storage.open().list()
            if json {
                try Output.printJSON(scans.map(ListedScan.init))
                return
            }
            if scans.isEmpty {
                print("No saved scans. Use snapshots capture <folder> to create a baseline.")
            }
            for scan in scans {
                switch scan {
                case .readable(let summary):
                    print(
                        "\(summary.id.uuidString)  \(summary.capturedAt.formatted())  "
                            + "\(ByteCount(summary.rootSize.allocated).formatted)  \(summary.rootPath)")
                case .unreadable(let id, let rootPath, _):
                    print("\(id)  unreadable record  \(rootPath ?? "")  (raker snapshots remove \(id) removes it)")
                }
            }
        }

        /// A readable scan prints as its summary; an unreadable one as what its row still shows.
        struct ListedScan: Encodable {
            let scan: SavedScan

            enum Keys: String, CodingKey { case id, unreadable, rootPath, capturedAt }

            func encode(to encoder: any Encoder) throws {
                switch scan {
                case .readable(let summary):
                    try summary.encode(to: encoder)
                case .unreadable(let id, let rootPath, let capturedAt):
                    var container = encoder.container(keyedBy: Keys.self)
                    try container.encode(id, forKey: .id)
                    try container.encode(true, forKey: .unreadable)
                    try container.encodeIfPresent(rootPath, forKey: .rootPath)
                    try container.encodeIfPresent(capturedAt, forKey: .capturedAt)
                }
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
            abstract: "Remove saved scans from Raker's history. The scanned files are never touched.")
        @Argument(help: "Saved scan identifier, as snapshots list shows it.") var id: String?
        @Flag(help: "Remove every saved scan, after asking.") var all = false
        @Flag(help: "With --all, don't ask.") var yes = false
        @OptionGroup var storage: Storage

        func validate() throws {
            guard all != (id != nil) else { throw ValidationError("Give one saved scan's identifier, or --all.") }
            guard all || !yes else { throw ValidationError("--yes only goes with --all.") }
        }

        func run() throws {
            let store = try storage.open()
            guard all else {
                // An unreadable record may not hold a valid UUID; remove it by its stored text.
                let identifier = id.flatMap(UUID.init(uuidString:))?.uuidString ?? id ?? ""
                try store.remove(id: identifier)
                print("Removed saved scan \(identifier). The scanned files were not changed.")
                return
            }
            let count = try store.list().count
            guard count > 0 else {
                print("There are no saved scans.")
                return
            }
            if !yes {
                guard isatty(STDIN_FILENO) == 1 else {
                    throw ValidationError("Removing every saved scan needs a yes: run it in a terminal, or add --yes.")
                }
                let what = count == 1 ? "the saved scan" : "all \(count.formatted()) saved scans"
                print("Remove \(what)? The scanned files are not changed. Type yes to remove: ", terminator: "")
                guard readLine()?.trimmingCharacters(in: .whitespaces).lowercased() == "yes" else {
                    print("Nothing was removed.")
                    return
                }
            }
            let removed = try store.removeAll()
            print("Removed \(removed == 1 ? "1 saved scan" : "\(removed.formatted()) saved scans"). The scanned files were not changed.")
        }
    }
}
