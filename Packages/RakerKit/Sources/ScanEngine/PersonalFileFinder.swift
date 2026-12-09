import FileSystemKit
import Foundation
import RakerFoundation
import RakerModel
import SafetyPolicy
import SpaceIndex

/// Finds personal files worth a look: what's in Downloads, and large or long-unopened files
/// anywhere in a scan.
///
/// These are the user's own files, so every finding needs review: nothing is preselected and
/// everything goes to the Trash. Synced files are marked so they're never removed here. Data an
/// app manages, such as a Photos library or Music's songs, is listed for what it is, never as an
/// installer or an old download, and marked so the person is asked before staging it. A library
/// package is listed as one item and never looked inside.
public struct PersonalFileFinder: Sendable {
    public struct LargeFileCriteria: Sendable, Hashable {
        public var minimumSize: UInt64
        /// Only files not opened for this many days; nil for any.
        public var notOpenedForDays: Int?
        /// Only files of this kind; nil for any.
        public var kind: LargeFileKind?

        public init(minimumSize: UInt64 = 50_000_000, notOpenedForDays: Int? = nil, kind: LargeFileKind? = nil) {
            self.minimumSize = minimumSize
            self.notOpenedForDays = notOpenedForDays
            self.kind = kind
        }

        /// Lists only `kind`, starting at the size that's large for it; nil lists every kind
        /// and keeps the size.
        public mutating func choose(_ kind: LargeFileKind?) {
            self.kind = kind
            if let kind { minimumSize = kind.defaultMinimumSize }
        }
    }

    private let metadata: any FileMetadataSource
    private let installedAppNames: [String]
    private let policy: SafetyPolicy
    private let homeDirectory: String
    private let now: @Sendable () -> Date
    private let cloudFiles: any CloudFileChecking

    /// - Parameters:
    ///   - exclusions: Paths the user excluded; nothing at or inside them is listed.
    ///   - lockedOriginals: Originals the user locked; never suggested for removal.
    ///   - managedData: The rule pack's list of data apps manage, expanded for this Mac.
    public init(
        metadata: any FileMetadataSource,
        installedAppNames: [String],
        homeDirectory: String = NSHomeDirectory(),
        exclusions: [String] = [],
        lockedOriginals: [String] = [],
        managedData: [ManagedLocation] = [],
        now: @escaping @Sendable () -> Date = { Date() },
        cloudFiles: any CloudFileChecking = CloudFileProbe()
    ) {
        self.metadata = metadata
        self.installedAppNames = installedAppNames
        self.policy = SafetyPolicy(homeDirectory: homeDirectory, exclusions: exclusions, lockedOriginals: lockedOriginals,
                                   managedData: managedData)
        self.homeDirectory = homeDirectory
        self.now = now
        self.cloudFiles = cloudFiles
    }

    /// Everything at the top level of a scanned Downloads folder, largest first. Nothing once
    /// `cancellation` is triggered: a partial list would look complete.
    public func downloads(in tree: SizeTree, cancellation: CancellationFlag = CancellationFlag()) -> [Finding] {
        let findings = tree.largestChildren(of: tree.root).compactMap { index -> Finding? in
            guard !cancellation.isCancelled else { return nil }
            let name = tree.name(of: index)
            guard !tree.flags(of: index).contains(.hidden), name != "Icon\r" else { return nil }
            let kind = Self.kind(of: index, in: tree)
            return finding(
                index: index, in: tree, idPrefix: "downloads",
                category: "downloads.\(kind.rawValue)",
                explanation: Self.explanation(for: kind),
                matchesApp: kind == .installers || kind == .archives || kind == .apps
            )
        }
        return cancellation.isCancelled ? [] : findings
    }

    /// Folders where chat apps save files from conversations outside Downloads, that are in
    /// `home`. Both are in Documents, so ask only once Raker may read it: looking makes macOS ask.
    public static func chatDownloadFolders(home: String = NSHomeDirectory()) -> [ChatDownloadFolder] {
        ChatDownloadFolder.known.compactMap { app, relative in
            let path = Paths.join(home, relative)
            guard let status = try? FileStatus.of(path), status.isDirectory, !status.isSymlink else { return nil }
            return ChatDownloadFolder(app: app, path: path)
        }
    }

    /// Everything at the top level of a chat app's scanned download folder, largest first, from
    /// that app. Personal files: reviewed one by one, never chosen for you, to the Trash. Nothing
    /// once `cancellation` is triggered.
    public func chatDownloads(in tree: SizeTree, from folder: ChatDownloadFolder,
                              cancellation: CancellationFlag = CancellationFlag()) -> [Finding] {
        let findings = tree.largestChildren(of: tree.root).compactMap { index -> Finding? in
            guard !cancellation.isCancelled, !tree.flags(of: index).contains(.hidden) else { return nil }
            let kind = Self.kind(of: index, in: tree)
            guard var finding = finding(
                index: index, in: tree, idPrefix: "downloads", category: "downloads.\(kind.rawValue)",
                explanation: "Saved by \(folder.app) from a conversation. It may be your only copy, so check before removing it.",
                matchesApp: false
            ) else { return nil }
            if !finding.evidence.contains(where: { if case .downloadedFrom = $0 { true } else { false } }) {
                finding.evidence.append(.downloadedFrom(folder.app))
            }
            return finding
        }
        return cancellation.isCancelled ? [] : findings
    }

    /// Files at least `criteria.minimumSize` on disk, optionally not opened for a while or of one
    /// kind, largest first. App bundles, ~/Library and hidden folders are left out: they aren't
    /// loose personal files. A library package an app manages, such as a Photos library, is listed
    /// as one item, and nothing inside it is; so are a virtual machine and a disk image kept as a
    /// folder of parts.
    public func largeFiles(in tree: SizeTree, criteria: LargeFileCriteria, limit: Int = 500,
                           cancellation: CancellationFlag = CancellationFlag()) -> [Finding] {
        var candidates: [SizeTree.Index] = []
        var stack = [tree.root]
        let library = Paths.join(homeDirectory, "Library")
        while let current = stack.popLast() {
            if cancellation.isCancelled { return [] }
            for child in tree.children(of: current) {
                let flags = tree.flags(of: child)
                if flags.contains(.hidden) { continue }
                switch tree.kind(of: child) {
                case .directory:
                    let name = tree.name(of: child)
                    if policy.isLibraryPackage(named: name) {
                        if criteria.kind == nil, tree.allocatedSize(of: child) >= criteria.minimumSize { candidates.append(child) }
                        continue
                    }
                    // A virtual machine or a disk image kept as a folder of parts is one item.
                    if let kind = LargeFileKind(name: name, isFolder: true) {
                        if criteria.kind == nil || criteria.kind == kind,
                           tree.allocatedSize(of: child) >= criteria.minimumSize { candidates.append(child) }
                        continue
                    }
                    if Self.isPackage(name) || tree.path(of: child) == library { continue }
                    stack.append(child)
                case .file:
                    if criteria.kind.map({ LargeFileKind(name: tree.name(of: child), isFolder: false) == $0 }) ?? true,
                       tree.allocatedSize(of: child) >= criteria.minimumSize { candidates.append(child) }
                case .symlink, .other:
                    continue
                }
            }
        }
        candidates.sort { tree.allocatedSize(of: $0) > tree.allocatedSize(of: $1) }

        let cutoff = criteria.notOpenedForDays.map { now().addingTimeInterval(-Double($0) * 86_400) }
        var findings: [Finding] = []
        for index in candidates {
            if cancellation.isCancelled { return [] }
            if let cutoff {
                let path = tree.path(of: index)
                let used = metadata.lastOpened(path) ?? tree.modificationDate(of: index)
                guard used < cutoff else { continue }
            }
            let kind = StorageKindClassifier.kind(ofFileNamed: tree.name(of: index))
            guard let finding = finding(
                index: index, in: tree, idPrefix: "large", category: "large.\(kind.rawValue)",
                explanation: "A large file. Only you can tell whether you still need it.", matchesApp: false,
                extraEvidence: [.largerThan(bytes: criteria.minimumSize)]
                    + (criteria.notOpenedForDays.map { [.olderThan(days: $0)] } ?? [])
            ) else { continue }
            findings.append(finding)
            if findings.count == limit { break }
        }
        return findings
    }

    // MARK: - Building findings

    private func finding(
        index: SizeTree.Index,
        in tree: SizeTree,
        idPrefix: String,
        category: String,
        explanation: String,
        matchesApp: Bool,
        extraEvidence: [Evidence] = []
    ) -> Finding? {
        let path = tree.path(of: index)
        guard policy.evaluate(path).permitsUserSelection, let status = try? FileStatus.of(path), !status.isSymlink else {
            return nil
        }
        // App data is what it is: never an installer or an old download, whatever its name.
        let managed = policy.managedLocation(of: index, in: tree)
        var evidence = extraEvidence
        if let source = metadata.downloadSource(path), let site = source.site {
            evidence.append(.downloadedFrom(site))
        }
        if let opened = metadata.lastOpened(path) {
            evidence.append(.lastOpened(opened))
        }
        if managed == nil, matchesApp,
           let app = InstallerMatcher.installedApp(forFileNamed: tree.name(of: index), among: installedAppNames) {
            evidence.append(.appInstalled(name: app))
        }
        var constraints: [Constraint] = managed.map { [$0.constraint] } ?? []
        if tree.flags(of: index).contains(.dataless) || policy.evaluate(path) == .selectionOnly(.syncedFolder)
            || cloudFiles.mayBeSynced(path) {
            constraints.append(.synced(provider: "cloud"))
        }
        return Finding(
            id: "\(idPrefix):\(path)",
            subject: .file(FileRef(path: path, identity: status.identity)),
            category: CategoryID(rawValue: managed == nil ? category : "managed"),
            safety: .review,
            size: tree.size(of: index),
            evidence: evidence,
            explanation: managed?.findingExplanation ?? explanation,
            constraints: constraints
        )
    }

    static func kind(of index: SizeTree.Index, in tree: SizeTree) -> StorageKind {
        let name = tree.name(of: index)
        if tree.kind(of: index) == .directory {
            return Paths.pathExtension(name) == "app" ? .apps : .other
        }
        return StorageKindClassifier.kind(ofFileNamed: name)
    }

    static func explanation(for kind: StorageKind) -> String {
        switch kind {
        case .installers: "An installer. Once the app is installed, you can usually download it again if you need it."
        case .archives: "A compressed archive. It may be your only copy of what's inside, so check before removing it."
        case .apps: "An app that was never moved to Applications."
        case .media: "A photo, video or audio file."
        case .documents: "A document."
        case .developer, .other: "Something you downloaded."
        }
    }

    static func isPackage(_ name: String) -> Bool {
        ["app", "photoslibrary", "musiclibrary", "tvlibrary", "bundle", "framework", "plugin", "xcarchive", "pkg", "fcpbundle"]
            .contains(Paths.pathExtension(name))
    }
}

/// A chat app's own folder for files saved from conversations.
public struct ChatDownloadFolder: Sendable, Hashable {
    public let app: String
    public let path: String

    public init(app: String, path: String) {
        self.app = app
        self.path = path
    }

    /// Where chat apps save files outside Downloads, relative to the home folder. Others, such as
    /// Telegram Desktop, Slack and Discord, save to Downloads, which Raker lists anyway; files
    /// kept inside an app's own container are its data, never a download.
    static let known: [(app: String, relative: String)] = [
        ("Viber", "Documents/ViberDownloads"),
        ("Zoom", "Documents/Zoom"),
    ]
}

/// The kinds Large & Old can narrow to, each with a size that counts as large for it.
public enum LargeFileKind: String, CaseIterable, Sendable, Hashable, Codable {
    case video
    case audio
    case archives
    case diskImages
    case documents
    case virtualMachines

    /// The size the list starts at when this kind is chosen: a video over 1 GB is large, a song
    /// over 50 MB is.
    public var defaultMinimumSize: UInt64 {
        switch self {
        case .video, .virtualMachines: 1_000_000_000
        case .archives, .diskImages: 500_000_000
        case .audio, .documents: 50_000_000
        }
    }

    /// The kind of a file, or of a folder that macOS shows as one file, such as a Parallels
    /// virtual machine or a sparse bundle; nil for anything else.
    public init?(name: String, isFolder: Bool) {
        let pathExtension = Paths.pathExtension(name)
        let table = isFolder ? Self.folderExtensions : Self.fileExtensions
        guard let kind = table.first(where: { $0.value.contains(pathExtension) })?.key else { return nil }
        self = kind
    }

    static let fileExtensions: [LargeFileKind: Set<String>] = [
        .video: ["mov", "mp4", "m4v", "mkv", "avi", "webm", "mpg", "mpeg", "wmv", "flv", "3gp", "mts", "m2ts", "vob", "ogv"],
        .audio: ["mp3", "m4a", "m4b", "aac", "wav", "aif", "aiff", "flac", "ogg", "opus", "wma", "caf", "amr"],
        .archives: ["zip", "tar", "gz", "tgz", "bz2", "tbz", "xz", "txz", "7z", "rar", "zst", "lz", "lzma"],
        .diskImages: ["dmg", "iso", "img", "sparseimage", "cdr", "toast"],
        .documents: ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "txt", "rtf",
                     "md", "csv", "epub", "odt", "ods", "odp"],
        .virtualMachines: ["vmdk", "vdi", "qcow2", "vhd", "vhdx", "hdd"],
    ]

    static let folderExtensions: [LargeFileKind: Set<String>] = [
        .diskImages: ["sparsebundle"],
        .virtualMachines: ["pvm", "vmwarevm", "utm"],
    ]
}

/// Matches installer and archive names such as "Docker.dmg" or "Figma-125.0.dmg" to installed
/// apps by whole words, so "Archive-2019.zip" never matches an app called "Arc".
enum InstallerMatcher {
    static func installedApp(forFileNamed fileName: String, among apps: [String]) -> String? {
        let fileWords = words(ofFileNamed: fileName)
        guard !fileWords.isEmpty else { return nil }
        let joinedFile = fileWords.joined()
        for app in apps {
            let appWords = words(of: app)
            guard !appWords.isEmpty, appWords.joined().count >= 3 else { continue }
            if appWords.joined() == joinedFile || fileWords.starts(with: appWords) {
                return app
            }
        }
        return nil
    }

    /// Lowercased words of a file name up to the first version number or platform word.
    static func words(ofFileNamed fileName: String) -> [String] {
        var base = fileName
        for suffix in [".tar.gz", ".tar.bz2", ".tar.xz"] where base.lowercased().hasSuffix(suffix) {
            base = String(base.dropLast(suffix.count))
        }
        if base == fileName, let dot = base.lastIndex(of: "."), dot != base.startIndex {
            base = String(base[..<dot])
        }
        let stopWords: Set = ["darwin", "mac", "macos", "osx", "universal", "arm", "amd", "aarch", "x", "intel",
                              "apple", "silicon", "installer", "setup", "latest", "release", "stable", "v"]
        var result: [String] = []
        for word in words(of: base) {
            if word.first?.isNumber == true || stopWords.contains(word) { break }
            result.append(word)
        }
        return result
    }

    /// Words split at non-alphanumerics and lower-to-upper case changes ("GoogleChrome" → google, chrome).
    static func words(of text: String) -> [String] {
        var words: [String] = []
        var current = ""
        var previous: Character?
        for character in text {
            if character.isLetter || character.isNumber {
                let startsWord = previous.map { $0.isLowercase && character.isUppercase || $0.isLetter != character.isLetter } ?? false
                if startsWord, !current.isEmpty {
                    words.append(current.lowercased())
                    current = ""
                }
                current.append(character)
            } else if !current.isEmpty {
                words.append(current.lowercased())
                current = ""
            }
            previous = character
        }
        if !current.isEmpty { words.append(current.lowercased()) }
        return words
    }
}
