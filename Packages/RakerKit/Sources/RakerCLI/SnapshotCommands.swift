import ArgumentParser
import Foundation
import Persistence
import RakerFoundation
import RakerModel
import ScanEngine
import SpaceIndex

struct Snapshots: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Save and inspect historical folder sizes. Never cleans source files.",
        subcommands: [Capture.self, List.self, Show.self, Compare.self, Remove.self], defaultSubcommand: List.self)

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
            let store = try storage.open()
            let saved = try store.save(SnapshotCapture.make(report, minimumBytes: minimumBytes))
            // Saving is what adds scans, so it's also when older ones that are no longer kept go.
            var removed = 0
            do {
                removed = try store.removeExpired(keeping: [saved.id])
            } catch {
                FileHandle.standardError.write(
                    Data("Couldn't remove older saved scans: \(error.localizedDescription)\n".utf8))
            }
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
            if removed > 0 {
                let retention = (try? store.retention()) ?? .standard
                print(
                    "Removed \(removed == 1 ? "1 older saved scan" : "\(removed.formatted()) older saved scans"). "
                        + retention.summary)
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

    struct Compare: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show what grew and shrank between two saved scans of a folder. This does not rescan or clean.",
            discussion: """
                Saved scans keep only items of at least their threshold, so an item one scan has and the other \
                doesn't may be new, moved, renamed, removed, or just under the other scan's threshold. Items next \
                to a location either scan couldn't read have no known change and are listed apart.
                """)
        @Argument(help: "One saved scan's identifier, as snapshots list shows it.") var first: String
        @Argument(help: "The other saved scan's identifier. The order doesn't matter.") var second: String
        @Option(help: "How many items to list in each group; 0 lists them all.") var limit = 20
        @Flag(help: "Print JSON with every item.") var json = false
        @OptionGroup var storage: Storage

        func validate() throws {
            guard limit >= 0 else { throw ValidationError("--limit can't be negative.") }
        }

        func run() throws {
            guard let firstID = UUID(uuidString: first), let secondID = UUID(uuidString: second) else {
                throw ValidationError("Expected two saved scan identifiers.")
            }
            let store = try storage.open()
            let comparison = try SnapshotComparison.compare(store.load(firstID), store.load(secondID))
            let kinds = StorageKindClassifier.changes(in: comparison)
            if json {
                try Output.printJSON(ComparisonJSON(comparison: comparison, kinds: kinds))
                return
            }
            let earlier = comparison.earlier
            let later = comparison.later
            print(earlier.rootPath)
            print("From \(earlier.capturedAt.formatted()) to \(later.capturedAt.formatted()).")
            print()
            let total = comparison.total
            let sizes = "\(ByteCount(total.before).formatted) to \(ByteCount(total.after).formatted)"
            if !total.isExact {
                let count = comparison.unreadableCount
                print(
                    "As measured, the folder went from \(sizes). "
                        + "\(count == 1 ? "1 location or item" : "\(count.formatted()) locations or items") couldn't "
                        + "be read, so its exact change isn't known.")
            } else if total.after > total.before {
                print("The folder grew by \(ByteCount(total.after - total.before).formatted), from \(sizes).")
            } else if total.before > total.after {
                print("The folder shrank by \(ByteCount(total.before - total.after).formatted), from \(sizes).")
            } else {
                print("The folder's size didn't change: \(ByteCount(total.after).formatted).")
            }
            printKinds(kinds)
            list("Grew", comparison.grew, sign: "+")
            list("Shrank", comparison.shrank, sign: "−")
            list("Couldn't compare, because part of it couldn't be read", comparison.uncertain, sign: nil)
            print()
            if earlier.minimumBytes == later.minimumBytes {
                print("Items under \(ByteCount(earlier.minimumBytes).formatted) aren't saved, so they aren't compared.")
            } else {
                print(
                    "The earlier scan kept items of \(ByteCount(earlier.minimumBytes).formatted) and up, the later one "
                        + "of \(ByteCount(later.minimumBytes).formatted) and up, so an item under "
                        + "\(ByteCount(comparison.threshold).formatted) that only one of them kept isn't compared.")
            }
            print(
                "A folder's change includes the changes inside it. A moved or renamed item shows up twice: "
                    + "where it was, and where it is now.")
            print("The scanned files were not read or changed.")
        }

        /// Prints the change per kind: exact for the items both scans recorded, and apart, the
        /// least the items only one of them recorded changed.
        private func printKinds(_ kinds: [StorageKindChange]) {
            let changed = kinds.filter { !$0.isUnchanged }
            guard !changed.isEmpty else { return }
            print()
            print(
                "By kind. The change counts only the items both scans recorded, with nothing unreadable in them; "
                    + "items only one scan recorded are counted apart, with the least they changed:")
            let names = changed.map { Self.title($0.kind) }
            let changes = changed.map { change in
                let bytes = change.changeBytes
                if !change.hasExactChange { return "—" }
                if bytes > 0 { return "+" + ByteCount(UInt64(bytes)).formatted }
                if bytes < 0 { return "−" + ByteCount(bytes.magnitude).formatted }
                return "no net change"
            }
            let nameWidth = names.map(\.count).max() ?? 0
            let changeWidth = changes.map(\.count).max() ?? 0
            for (index, change) in changed.enumerated() {
                var parts: [String] = []
                if change.grewCount > 0 {
                    parts.append("\(Self.items(change.grewCount)) grew by \(ByteCount(change.grewBytes).formatted)")
                }
                if change.shrankCount > 0 {
                    parts.append("\(Self.items(change.shrankCount)) shrank by \(ByteCount(change.shrankBytes).formatted)")
                }
                if change.onlyLaterCount > 0 {
                    parts.append(
                        "\(Self.items(change.onlyLaterCount)) only in the later scan, at least "
                            + ByteCount(change.onlyLaterBytes).formatted)
                }
                if change.onlyEarlierCount > 0 {
                    parts.append(
                        "\(Self.items(change.onlyEarlierCount)) only in the earlier scan, at least "
                            + ByteCount(change.onlyEarlierBytes).formatted)
                }
                let name = names[index].padding(toLength: nameWidth, withPad: " ", startingAt: 0)
                let amount = changes[index].padding(toLength: changeWidth, withPad: " ", startingAt: 0)
                print("  \(name)  \(amount)  (\(parts.joined(separator: ", ")))")
            }
        }

        private static func items(_ count: Int) -> String {
            count == 1 ? "1 item" : "\(count.formatted()) items"
        }

        private static func title(_ kind: StorageKind) -> String {
            switch kind {
            case .apps: "Apps"
            case .installers: "Installers"
            case .archives: "Archives"
            case .media: "Photos, video and audio"
            case .documents: "Documents"
            case .developer: "Developer"
            case .other: "Other"
            }
        }

        /// The comparison's JSON with the change per kind as `categories`.
        struct ComparisonJSON: Encodable {
            let comparison: SnapshotComparison
            let kinds: [StorageKindChange]

            private enum Keys: String, CodingKey { case categories }

            func encode(to encoder: any Encoder) throws {
                try comparison.encode(to: encoder)
                var container = encoder.container(keyedBy: Keys.self)
                try container.encode(kinds, forKey: .categories)
            }
        }

        /// Prints one group: the change, the path, and the sizes in each scan.
        private func list(_ title: String, _ items: [SnapshotComparison.ItemChange], sign: String?) {
            guard !items.isEmpty else { return }
            print()
            print("\(title) (\(items.count.formatted())):")
            let shown = limit > 0 ? Array(items.prefix(limit)) : items
            let changes = shown.map { item in
                guard let sign else { return "" }
                return sign + ByteCount(item.bytes).formatted + (item.isExact ? "" : " or more")
            }
            let width = changes.map(\.count).max() ?? 0
            for (item, change) in zip(shown, changes) {
                let column = sign == nil ? "" : change.padding(toLength: width, withPad: " ", startingAt: 0) + "  "
                let before = Self.text(item.before, gone: false, uncertain: sign == nil)
                let after = Self.text(item.after, gone: true, uncertain: sign == nil)
                print("  \(column)\(item.relativePath)  (\(before) → \(after)\(sign == nil ? ", as measured" : ""))")
            }
            if shown.count < items.count {
                print("  … and \((items.count - shown.count).formatted()) more; --limit 0 lists them all.")
            }
        }

        private static func text(
            _ size: SnapshotComparison.ItemChange.Size, gone: Bool, uncertain: Bool
        ) -> String {
            switch size {
            case .recorded(let bytes): ByteCount(bytes).formatted
            case .notRecorded(let threshold) where threshold > 0 && !uncertain:
                "under \(ByteCount(threshold).formatted) or \(gone ? "gone" : "not there")"
            case .notRecorded: uncertain ? "not recorded" : (gone ? "gone" : "not there")
            }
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
