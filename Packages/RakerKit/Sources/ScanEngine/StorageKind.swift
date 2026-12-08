import FileSystemKit
import RakerFoundation
import SpaceIndex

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

    /// Allocated bytes per kind below `index`. Apps and developer folders count as one item each.
    public static func breakdown(of tree: SizeTree, under index: SizeTree.Index) -> [StorageKind: UInt64] {
        var totals: [StorageKind: UInt64] = [:]
        var stack = [index]
        while let current = stack.popLast() {
            for child in tree.children(of: current) {
                let name = tree.name(of: child)
                switch tree.kind(of: child) {
                case .directory:
                    if Paths.pathExtension(name) == "app" {
                        totals[.apps, default: 0] &+= tree.allocatedSize(of: child)
                    } else if developerFolders.contains(name) {
                        totals[.developer, default: 0] &+= tree.allocatedSize(of: child)
                    } else {
                        stack.append(child)
                    }
                case .file:
                    totals[kind(ofFileNamed: name), default: 0] &+= tree.allocatedSize(of: child)
                case .symlink, .other:
                    totals[.other, default: 0] &+= tree.allocatedSize(of: child)
                }
            }
        }
        return totals
    }
}
