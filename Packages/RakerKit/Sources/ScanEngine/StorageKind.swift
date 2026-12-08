import FileSystemKit
import RakerFoundation
import SpaceIndex
import Synchronization

/// Broad categories that make a scan's contents recognizable at a glance.
public enum StorageKind: String, CaseIterable, Sendable, Codable {
    case apps
    case installers
    case archives
    case media
    case documents
    case developer
    case other
}

public enum StorageKindClassifier {
    /// Installers, and the disk images most of them come in.
    static let installers: Set<String> = ["dmg", "pkg", "mpkg", "xip", "iso", "ipsw", "img", "sparseimage", "cdr", "toast"]
    static let archives: Set<String> = ["zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "zst"]
    static let media: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "gif", "tif", "tiff", "webp", "raw", "dng", "cr2", "cr3",
        "nef", "arw", "psd", "mov", "mp4", "m4v", "mkv", "avi", "webm", "mp3", "m4a", "aac", "wav",
        "aif", "aiff", "flac", "ogg",
    ]
    static let documents: Set<String> = [
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "txt", "rtf",
        "md", "csv", "epub", "odt", "ods",
    ]
    static let developerFolders: Set<String> = [
        "node_modules", "DerivedData", ".build", "Pods", ".gradle", ".venv", "__pycache__",
    ]

    public static func kind(ofFileNamed name: String) -> StorageKind {
        let pathExtension = Paths.pathExtension(name)
        if installers.contains(pathExtension) { return .installers }
        if archives.contains(pathExtension) { return .archives }
        if media.contains(pathExtension) { return .media }
        if documents.contains(pathExtension) { return .documents }
        return .other
    }

    /// An item's kind as Largest Items lists it: a file by its name; an app, a developer folder or
    /// another package Finder shows as one file (`kind(ofFolderNamed:)`) as one item; nil for any
    /// other folder, whose items count instead.
    public static func kind(of index: SizeTree.Index, in tree: SizeTree) -> StorageKind? {
        switch tree.kind(of: index) {
        case .directory:
            return kind(ofFolderNamed: tree.name(of: index))
        case .file:
            return kind(ofFileNamed: tree.name(of: index))
        case .symlink, .other:
            return .other
        }
    }

    /// The kind of a folder that counts as one item: an app, a developer folder, or another
    /// package Finder shows as one file, such as a Photos library (media), a Pages document or
    /// a sparse bundle (a disk image); a package of another sort is other. Nil for a folder
    /// that's just a folder.
    public static func kind(ofFolderNamed name: String) -> StorageKind? {
        if developerFolders.contains(name) { return .developer }
        guard Packages.isPackage(named: name) else { return nil }
        return packageKinds[Paths.pathExtension(name)] ?? .other
    }

    static let packageKinds: [String: StorageKind] = [
        "app": .apps,
        "photoslibrary": .media, "photolibrary": .media, "migratedphotolibrary": .media, "musiclibrary": .media,
        "tvlibrary": .media, "imovielibrary": .media, "theater": .media, "fcpbundle": .media, "aplibrary": .media,
        "logicx": .media, "band": .media,
        "pages": .documents, "numbers": .documents, "key": .documents, "rtfd": .documents,
        "xcarchive": .developer, "xcodeproj": .developer, "xcworkspace": .developer, "playground": .developer,
        "dsym": .developer, "docarchive": .developer, "mlpackage": .developer, "xcframework": .developer,
        "pkg": .installers, "mpkg": .installers, "sparsebundle": .installers,
    ]

    /// Allocated bytes per kind below `index`, counted as `summary(of:under:largest:)` counts them.
    public static func breakdown(of tree: SizeTree, under index: SizeTree.Index) -> [StorageKind: UInt64] {
        summary(of: tree, under: index, largest: 0).bytes
    }

    /// Bytes per kind below `index`, and each kind's `limit` largest items. A file counts by its
    /// name; an app, a developer folder or another package counts as one item of its kind
    /// (`kind(ofFolderNamed:)`), with everything inside it; any other folder through what it
    /// holds. Hidden items count too. These are the items Largest Items lists for a kind with
    /// hidden items shown, so the Overview's ring and that list agree.
    public static func summary(of tree: SizeTree, under index: SizeTree.Index, largest limit: Int) -> KindSummary {
        var summary = KindSummary()
        func note(_ item: SizeTree.Index, as kind: StorageKind) {
            let size = tree.allocatedSize(of: item)
            summary.bytes[kind, default: 0] &+= size
            guard limit > 0 else { return }
            let top = summary.largest[kind, default: []]
            guard top.count < limit || size > tree.allocatedSize(of: top[top.count - 1]) else { return }
            var updated = top
            updated.insert(item, at: top.firstIndex { tree.allocatedSize(of: $0) < size } ?? top.count)
            summary.largest[kind] = Array(updated.prefix(limit))
        }
        var stack = [index]
        while let current = stack.popLast() {
            for child in tree.children(of: current) {
                switch tree.kind(of: child) {
                case .directory:
                    if let kind = kind(ofFolderNamed: tree.name(of: child)) {
                        note(child, as: kind)
                    } else {
                        stack.append(child)
                    }
                case .file:
                    note(child, as: kind(ofFileNamed: tree.name(of: child)))
                case .symlink, .other:
                    note(child, as: .other)
                }
            }
        }
        return summary
    }
}

/// What the Overview's ring shows of a scan.
public struct KindSummary: Sendable, Equatable {
    /// Allocated bytes per kind.
    public var bytes: [StorageKind: UInt64] = [:]
    /// Each kind's largest items, largest first.
    public var largest: [StorageKind: [SizeTree.Index]] = [:]

    public init(bytes: [StorageKind: UInt64] = [:], largest: [StorageKind: [SizeTree.Index]] = [:]) {
        self.bytes = bytes
        self.largest = largest
    }
}

/// Adds up each kind's bytes while a scan reads folders, so the Overview's ring fills in before
/// the scan ends, then hands each folder on to the tree. It counts as `summary(of:under:largest:)`
/// does once the tree is built: a file by its name, a folder with a kind of its own as one item
/// with everything in it, other folders through what they hold, and a hard-linked file once.
final class KindTally: WalkSink {
    private let builder: TreeBuilder
    private let state = Mutex(State())

    private struct State {
        var bytes = [UInt64](repeating: 0, count: StorageKind.allCases.count)
        /// Folders inside an item with a kind of its own, by the walk's token, until they're read.
        var insideItems: [UInt32: StorageKind] = [:]
        var linkedFileIDs: Set<UInt64> = []
    }

    init(wrapping builder: TreeBuilder) {
        self.builder = builder
    }

    /// The bytes counted so far, per kind.
    var bytes: [StorageKind: UInt64] {
        let counted = state.withLock { $0.bytes }
        var totals: [StorageKind: UInt64] = [:]
        for (kind, bytes) in zip(StorageKind.allCases, counted) where bytes > 0 {
            totals[kind] = bytes
        }
        return totals
    }

    func begin(rootPath: String) -> UInt32 {
        state.withLock { $0 = State() }
        return builder.begin(rootPath: rootPath)
    }

    func directoryRead(token: UInt32, path: String, batch: EntryBatch, descend: [Int]) -> [UInt32] {
        let tokens = builder.directoryRead(token: token, path: path, batch: batch, descend: descend)
        let inherited = state.withLock { $0.insideItems.removeValue(forKey: token) }
        var added = [UInt64](repeating: 0, count: StorageKind.allCases.count)
        var linked: [(fileID: UInt64, position: Int, bytes: UInt64)] = []
        var folderKinds: [Int: StorageKind] = [:]
        for entry in 0 ..< batch.count {
            let kind: StorageKind
            switch batch.kinds[entry] {
            case .directory:
                // A folder's own entry holds no bytes in the tree; what's inside it counts.
                if let found = inherited ?? StorageKindClassifier.kind(ofFolderNamed: batch.name(at: entry)) {
                    folderKinds[entry] = found
                }
                continue
            case .file:
                kind = inherited ?? StorageKindClassifier.kind(ofFileNamed: batch.name(at: entry))
            case .symlink, .other:
                kind = inherited ?? .other
            }
            let position = StorageKind.allCases.firstIndex(of: kind) ?? 0
            if batch.flags[entry].contains(.multiplyLinked) {
                linked.append((batch.fileIDs[entry], position, batch.allocatedSizes[entry]))
            } else {
                added[position] &+= batch.allocatedSizes[entry]
            }
        }
        state.withLock { state in
            // Registered before the walk reads these folders: it does once this returns.
            for (offset, entry) in descend.enumerated() {
                if let kind = folderKinds[entry] { state.insideItems[tokens[offset]] = kind }
            }
            for file in linked where state.linkedFileIDs.insert(file.fileID).inserted {
                added[file.position] &+= file.bytes
            }
            for position in added.indices {
                state.bytes[position] &+= added[position]
            }
        }
        return tokens
    }

    func directoryFailed(token: UInt32, path: String, error: Int32) {
        builder.directoryFailed(token: token, path: path, error: error)
        _ = state.withLock { $0.insideItems.removeValue(forKey: token) }
    }
}
