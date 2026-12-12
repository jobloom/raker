import CoreFoundation
import Darwin
import FileSystemKit
import Foundation
import RakerFoundation
import RakerModel
import SafetyPolicy

// Screenshots pile up where the Screenshot app saves them, the Desktop unless the person chose
// another folder, and wherever they were moved since. macOS marks each screenshot it saves with
// the com.apple.metadata:kMDItemIsScreenCapture attribute, which Spotlight indexes. Raker looks
// in the screenshot folder, asks Spotlight for the rest, and confirms each file's mark on disk,
// so the list is right even with Spotlight off.

/// Where the Screenshot app saves screenshots and screen recordings: the folder chosen in its
/// Options menu, kept as com.apple.screencapture's `location` setting, else the Desktop.
public struct ScreenshotLocation: Sendable, Hashable, Codable {
    public let folder: String
    /// The person chose the folder; otherwise it's the Desktop, macOS's default.
    public let isChosen: Bool

    public init(folder: String, isChosen: Bool) {
        self.folder = folder
        self.isChosen = isChosen
    }

    /// What's at a path the setting names.
    public enum FolderState: Sendable, Hashable {
        case folder
        /// Nothing, or something that isn't a folder.
        case missing
        /// macOS kept Raker from looking, as in Documents before it was allowed.
        case refused
    }

    /// The folder a `location` setting names, in `home`. Without one, or when it names something
    /// that isn't a folder, screenshots go to the Desktop, as they do in macOS. A folder macOS
    /// keeps Raker out of stays the one chosen, so the search says so rather than look in the
    /// Desktop, which the person didn't choose.
    public static func resolve(setting: String?, home: String,
                               state: (String) -> FolderState = ScreenshotLocation.state) -> ScreenshotLocation {
        let desktop = Paths.join(home, "Desktop")
        guard var path = setting?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else {
            return ScreenshotLocation(folder: desktop, isChosen: false)
        }
        if path == "~" {
            path = home
        } else if path.hasPrefix("~/") {
            path = Paths.join(home, String(path.dropFirst(2)))
        }
        guard let folder = PathCanonicalizer.canonicalize(path), state(folder) != .missing else {
            return ScreenshotLocation(folder: desktop, isChosen: false)
        }
        return ScreenshotLocation(folder: folder, isChosen: folder != desktop)
    }

    /// This Mac's setting.
    public static func current(home: String = NSHomeDirectory()) -> ScreenshotLocation {
        let setting = CFPreferencesCopyAppValue("location" as CFString, "com.apple.screencapture" as CFString) as? String
        return resolve(setting: setting, home: home)
    }

    /// Whether a folder, not a link to one, is at `path`, or macOS kept Raker from looking.
    public static func state(_ path: String) -> FolderState {
        do {
            let status = try FileStatus.of(path)
            return status.isDirectory && !status.isSymlink ? .folder : .missing
        } catch {
            return error.code == .EPERM || error.code == .EACCES ? .refused : .missing
        }
    }
}

/// Tells whether a file is a screen capture. Tests read the same mark on fixture files.
public protocol ScreenCaptureFlagReading: Sendable {
    func isScreenCapture(_ path: String) -> Bool
}

/// The mark macOS gives every screenshot and screen recording it saves: the extended attribute
/// Spotlight reads as kMDItemIsScreenCapture, a property list holding true. Read without
/// following a symlink.
public struct ScreenCaptureAttribute: ScreenCaptureFlagReading {
    public static let name = "com.apple.metadata:kMDItemIsScreenCapture"

    public init() {}

    public func isScreenCapture(_ path: String) -> Bool {
        let size = getxattr(path, Self.name, nil, 0, 0, XATTR_NOFOLLOW)
        guard size > 0, size <= 4_096 else { return false }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(path, Self.name, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }
        guard read > 0 else { return false }
        return Self.isTrue(data.prefix(read))
    }

    /// Whether the attribute's value says yes: a property list holding true or 1, as macOS
    /// writes it, or the same as text.
    static func isTrue(_ data: Data) -> Bool {
        let value = try? PropertyListSerialization.propertyList(from: data, format: nil)
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.boolValue }
        let text = ((value as? String) ?? String(decoding: data, as: UTF8.self))
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)).lowercased()
        return text == "1" || text == "true" || text == "yes"
    }
}

/// Asks Spotlight which files in a folder it knows as screen captures, by running `mdfind` with
/// a time limit and a cap on what it reads. Its answers are hints: each is checked on disk.
public struct SpotlightScreenCaptures: Sendable {
    public static let query = "kMDItemIsScreenCapture == 1"

    let runner: any ProcessRunning

    public init(runner: any ProcessRunning = ProcessRunner()) {
        self.runner = runner
    }

    /// The command that asks, for the files in `folder` and the folders inside it.
    public static func command(in folder: String) -> ProcessRunner.Command {
        // Separated by NUL, because a path can hold a line break.
        ProcessRunner.Command("/usr/bin/mdfind", ["-0", "-onlyin", folder, query], timeout: .seconds(15), outputLimit: 8_000_000)
    }

    /// The paths Spotlight gave, or nil when it couldn't be asked, failed or didn't answer in
    /// time. When its answer was longer than the cap, the paths that ended before it count.
    public func paths(in folder: String) -> [String]? {
        guard let output = try? runner.run(Self.command(in: folder)), output.succeeded else { return nil }
        var data = output.standardOutput
        if output.truncated {
            guard let last = data.lastIndex(of: 0) else { return [] }
            data = data.prefix(through: last)
        }
        return data.split(separator: 0).compactMap { String(bytes: $0, encoding: .utf8) }
    }
}

/// Finds screenshots and screen recordings (architecture §10.2): in the screenshot folder, and
/// wherever else Spotlight knows of them in the home folder.
///
/// They're the person's own files, so every finding is for review: nothing is chosen for them,
/// everything goes to the Trash, and synced files are marked so they're never removed here. What
/// the person excluded or locked isn't listed. The Library, the Trash, hidden folders and the
/// inside of packages aren't looked in: they don't hold loose screenshots.
public struct ScreenshotFinder: Sendable {
    /// What a search found.
    public struct Report: Sendable {
        /// Screenshots and screen recordings, the newest first.
        public var findings: [Finding]
        public var location: ScreenshotLocation
        /// macOS kept Raker out of the screenshot folder.
        public var folderRefused: Bool
        /// Whether Spotlight answered. Without it, only the screenshot folder was looked in.
        public var spotlightAnswered: Bool
        /// Screen captures Spotlight knows of in folders Raker doesn't read until macOS lets it,
        /// such as Documents before it was allowed, which aren't listed.
        public var notRead: Int
    }

    /// How deep below the screenshot folder Raker looks: the folder, and folders two levels in.
    public static let folderDepth = 3
    /// The most items looked at in the screenshot folder, so a folder such as the home folder
    /// can't hold the search up.
    public static let folderLimit = 100_000
    /// The kind of evidence that carries when a screenshot was taken, as ISO 8601.
    public static let takenEvidence = "screenshot.taken"

    private let home: String
    private let location: ScreenshotLocation
    private let spotlight: SpotlightScreenCaptures?
    private let flag: any ScreenCaptureFlagReading
    private let metadata: (any FileMetadataSource)?
    private let policy: SafetyPolicy
    private let cloudFiles: any CloudFileChecking

    /// - Parameters:
    ///   - spotlight: Runs `mdfind`; nil looks in the screenshot folder only.
    ///   - metadata: When each file was last opened; nil leaves that out.
    ///   - exclusions, lockedOriginals: The person's rules: nothing they name is listed.
    ///   - managedData: The rule pack's list of data apps manage, expanded for this Mac.
    public init(
        home: String = NSHomeDirectory(), location: ScreenshotLocation, spotlight: (any ProcessRunning)? = ProcessRunner(),
        flag: any ScreenCaptureFlagReading = ScreenCaptureAttribute(), metadata: (any FileMetadataSource)? = nil,
        exclusions: [String] = [], lockedOriginals: [String] = [], managedData: [ManagedLocation] = [],
        cloudFiles: any CloudFileChecking = CloudFileProbe()
    ) {
        self.home = home
        self.location = location
        self.spotlight = spotlight.map { SpotlightScreenCaptures(runner: $0) }
        self.flag = flag
        self.metadata = metadata
        policy = SafetyPolicy(homeDirectory: home, exclusions: exclusions, lockedOriginals: lockedOriginals, managedData: managedData)
        self.cloudFiles = cloudFiles
    }

    /// Looks in the screenshot folder and asks Spotlight for the rest. Reads metadata and one
    /// extended attribute per file; changes nothing. Blocks; call it off the main thread.
    /// - Parameter mayRead: Whether a file Spotlight found, or a folder inside the screenshot
    ///   folder, may be read now. The app answers no for Desktop, Documents and Downloads until
    ///   macOS lets Raker in, except for the one holding the screenshot folder, so a search never
    ///   makes macOS ask about a folder the person didn't choose. The screenshot folder itself is
    ///   read anyway: looking there is what the person asked for.
    /// - Returns: Nil when cancelled.
    public func find(mayRead: (String) -> Bool = { _ in true }, cancellation: CancellationFlag = CancellationFlag()) -> Report? {
        guard let (candidates, refused) = folderCandidates(mayRead: mayRead, cancellation: cancellation) else { return nil }
        var paths = candidates
        var seen = Set(candidates)
        var notRead = 0
        let answer = spotlight?.paths(in: home)
        for path in answer ?? [] where seen.insert(path).inserted {
            guard isLooseFile(path) else { continue }
            // Only where macOS lets Raker in: the app opens the screenshot folder's own area, but
            // a screenshot folder such as the home folder holds others, which stay closed.
            guard mayRead(path) else {
                notRead += 1
                continue
            }
            paths.append(path)
        }
        var findings: [Finding] = []
        for path in paths {
            guard !cancellation.isCancelled else { return nil }
            if let finding = finding(at: path) { findings.append(finding) }
        }
        findings.sort { first, second in
            let a = Self.takenDate(of: first) ?? .distantPast
            let b = Self.takenDate(of: second) ?? .distantPast
            return a != b ? a > b : first.id < second.id
        }
        return Report(findings: findings, location: location, folderRefused: refused, spotlightAnswered: answer != nil,
                      notRead: notRead)
    }

    /// When a screenshot was taken, from its finding.
    public static func takenDate(of finding: Finding) -> Date? {
        for evidence in finding.evidence {
            if case .custom(let kind, let values) = evidence, kind == takenEvidence, let text = values.first {
                return try? Date(text, strategy: .iso8601)
            }
        }
        return nil
    }

    /// Whether the file is a screen recording rather than a screenshot, by its kind of file.
    public static func isRecording(_ path: String) -> Bool {
        ["mov", "mp4", "m4v"].contains(Paths.pathExtension(path).lowercased())
    }

    // MARK: Where

    /// The files in the screenshot folder and the folders in it, `folderDepth` deep, without
    /// hidden items, packages, the Library, links or folders Raker may not read yet. Nil when
    /// cancelled.
    private func folderCandidates(mayRead: (String) -> Bool, cancellation: CancellationFlag) -> (paths: [String], refused: Bool)? {
        let library = Paths.join(home, "Library")
        var paths: [String] = []
        var refused = false
        var looked = 0
        var stack = [(folder: location.folder, depth: 1)]
        while let (folder, depth) = stack.popLast() {
            guard !cancellation.isCancelled else { return nil }
            let names: [String]
            switch DeviceBackups.entries(of: folder) {
            case .success(let found): names = found
            case .failure(let problem):
                if folder == location.folder, problem == .refused { refused = true }
                continue
            }
            for name in names.sorted() where !name.hasPrefix(".") {
                looked += 1
                guard looked <= Self.folderLimit else { return (paths, refused) }
                let path = Paths.join(folder, name)
                guard let status = try? FileStatus.of(path), !status.isSymlink else { continue }
                if status.isDirectory {
                    if depth < Self.folderDepth, path != library, !isPackage(name), mayRead(path) { stack.append((path, depth + 1)) }
                } else {
                    paths.append(path)
                }
            }
        }
        return (paths, refused)
    }

    /// Whether a path Spotlight gave is a loose file of the person's: in the home folder, and
    /// not in the Library, the Trash, a hidden folder or a package.
    private func isLooseFile(_ path: String) -> Bool {
        let prefix = home.hasSuffix("/") ? home : home + "/"
        guard path.hasPrefix(prefix) else { return false }
        let components = path.dropFirst(prefix.count).split(separator: "/")
        guard let first = components.first, first != "Library" else { return false }
        return !components.contains { $0.hasPrefix(".") } && !components.dropLast().contains { isPackage(String($0)) }
    }

    private func isPackage(_ name: String) -> Bool {
        PersonalFileFinder.isPackage(name) || policy.isLibraryPackage(named: name)
            || ["photoslibrary", "musiclibrary", "tvlibrary", "imovielibrary", "rtfd", "pages", "key", "numbers"]
            .contains(Paths.pathExtension(name).lowercased())
    }

    // MARK: Findings

    /// The finding for a screen capture at `path`; nil when it isn't one, isn't a file of its
    /// own, or the person's rules keep it.
    private func finding(at path: String) -> Finding? {
        guard policy.evaluate(path).permitsUserSelection else { return nil }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, flag.isScreenCapture(path),
              let status = try? FileStatus.of(path), !status.isSymlink
        else { return nil }
        let taken = Date(timeIntervalSince1970: TimeInterval(info.st_birthtimespec.tv_sec)
            + TimeInterval(info.st_birthtimespec.tv_nsec) / 1_000_000_000)
        let recording = Self.isRecording(path)
        var evidence: [Evidence] = [.custom(kind: Self.takenEvidence, values: [taken.formatted(.iso8601)])]
        if let opened = metadata?.lastOpened(path) { evidence.append(.lastOpened(opened)) }
        let managed = policy.managedLocation(of: path)
        var constraints: [Constraint] = managed.map { [$0.constraint] } ?? []
        if status.isDataless || policy.evaluate(path) == .selectionOnly(.syncedFolder) || cloudFiles.mayBeSynced(path) {
            constraints.append(.synced(provider: "cloud"))
        }
        let what = recording ? "A screen recording" : "A screenshot"
        return Finding(
            id: "screenshots:" + path,
            subject: .file(FileRef(path: path, identity: status.identity)),
            category: CategoryID(rawValue: managed == nil ? (recording ? "screenshots.recording" : "screenshots.image") : "managed"),
            safety: .review,
            size: SizeEstimate(logical: status.size, allocated: status.allocatedSize, reclaimable: status.allocatedSize),
            evidence: evidence,
            explanation: managed?.findingExplanation
                ?? "\(what) macOS saved on \(taken.formatted(date: .abbreviated, time: .shortened)). Only you can tell whether you still need it.",
            constraints: constraints,
            preselected: false)
    }
}

// MARK: - Downloaded media

/// An app that keeps what it downloads in a folder of its own and removes it itself: Music, TV
/// and Podcasts. Raker shows how much each keeps, and points to the app to remove it; it never
/// removes these files itself, since each app keeps its own record of them.
public enum MediaApp: String, CaseIterable, Sendable, Codable, Hashable {
    case music
    case tv
    case podcasts

    public var name: String {
        switch self {
        case .music: "Music"
        case .tv: "TV"
        case .podcasts: "Podcasts"
        }
    }

    public var bundleID: String {
        switch self {
        case .music: "com.apple.Music"
        case .tv: "com.apple.TV"
        case .podcasts: "com.apple.podcasts"
        }
    }

    /// What the app keeps there.
    public var whatsKept: String {
        switch self {
        case .music: "Songs and videos you downloaded from Apple Music or bought, and the music you added to Music."
        case .tv: "Movies and shows you downloaded or bought in the TV app."
        case .podcasts: "Podcast episodes you downloaded."
        }
    }

    /// How to remove downloads in the app itself.
    public var howToRemove: String {
        switch self {
        case .music:
            "In Music, Control-click a downloaded song, album or playlist and choose Remove Download. It stays in your library and plays from the internet."
        case .tv:
            "In TV, choose Downloaded in the sidebar, then Control-click a movie or an episode and choose Remove Download."
        case .podcasts:
            "In Podcasts, Control-click a downloaded episode and choose Remove Download, or turn on Remove Played Downloads in its settings."
        }
    }

    /// Where the app keeps what it downloaded, in the home folder: the media folders of Music and
    /// TV (and of iTunes before them), and Podcasts' downloads in its group container.
    public var folders: [String] {
        switch self {
        case .music: ["Music/Music/Media.localized", "Music/Music/Media", "Music/iTunes/iTunes Media"]
        case .tv: ["Movies/TV/Media.localized", "Movies/TV/Media"]
        case .podcasts: ["Library/Group Containers/243LU875E5.groups.com.apple.podcasts/Library/Cache"]
        }
    }

    /// Whether the folder's parts are worth naming: Music's and TV's are, such as Apple Music
    /// and Movies; Podcasts' files are named by number.
    var namesParts: Bool { self != .podcasts }
}

/// How much one app keeps downloaded.
public struct MediaDownloads: Sendable, Hashable, Identifiable {
    public struct Part: Sendable, Hashable, Codable {
        public let name: String
        public let bytes: UInt64
    }

    public let app: MediaApp
    /// The app's folders that are there.
    public var folders: [String] = []
    /// Space on disk.
    public var bytes: UInt64 = 0
    /// What's in the folders, the largest first, such as Apple Music and Movies.
    public var parts: [Part] = []
    /// Part of it couldn't be read, so it may be larger.
    public var isPartial = false
    /// macOS kept Raker out of a folder.
    public var isRefused = false
    /// Raker didn't look, since macOS hasn't let it read other apps' data yet.
    public var notRead = false

    public init(app: MediaApp) {
        self.app = app
    }

    public var id: MediaApp { app }
}

/// Measures what Music, TV and Podcasts keep downloaded (architecture §10.2). Reads metadata
/// only; Raker never removes these files: the apps do.
public enum DownloadedMedia {
    /// Measures each app's folders in `home`. Blocks; call it off the main thread.
    /// - Parameter mayRead: Whether a folder may be read now. The app answers no for Podcasts'
    ///   container until macOS lets Raker read other apps' data, so measuring never makes macOS ask.
    /// - Returns: Nil when cancelled.
    public static func measure(home: String = NSHomeDirectory(), mayRead: (String) -> Bool = { _ in true },
                               cancellation: CancellationFlag = CancellationFlag()) -> [MediaDownloads]? {
        var result: [MediaDownloads] = []
        for app in MediaApp.allCases {
            var media = MediaDownloads(app: app)
            var parts: [String: UInt64] = [:]
            for relative in app.folders {
                guard !cancellation.isCancelled else { return nil }
                let folder = Paths.join(home, relative)
                guard mayRead(folder) else {
                    media.notRead = true
                    continue
                }
                guard let status = try? FileStatus.of(folder) else {
                    if SystemDataExplainer.isRefused(folder) { media.isRefused = true }
                    continue
                }
                guard status.isDirectory, !status.isSymlink else { continue }
                media.folders.append(folder)
                guard app.namesParts else {
                    guard let measured = PathMeasurer.measure(folder, cancellation: cancellation) else {
                        if cancellation.isCancelled { return nil }
                        continue
                    }
                    media.bytes &+= measured.size.allocated
                    media.isPartial = media.isPartial || measured.isPartial
                    media.isRefused = media.isRefused || measured.isRefused
                    continue
                }
                switch DeviceBackups.entries(of: folder) {
                case .success(let names):
                    for name in names where !name.hasPrefix(".") {
                        guard let measured = PathMeasurer.measure(Paths.join(folder, name), cancellation: cancellation) else {
                            if cancellation.isCancelled { return nil }
                            continue
                        }
                        media.bytes &+= measured.size.allocated
                        media.isPartial = media.isPartial || measured.isPartial || measured.isRefused
                        parts[partName(name), default: 0] &+= measured.size.allocated
                    }
                case .failure(let problem):
                    if problem == .refused { media.isRefused = true }
                }
            }
            media.parts = parts.filter { $0.value > 0 }.map { MediaDownloads.Part(name: $0.key, bytes: $0.value) }
                .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.name < $1.name }
            result.append(media)
        }
        return result
    }

    /// A media folder's part as Finder names it: "Automatically Add to Music.localized" is
    /// "Automatically Add to Music".
    static func partName(_ name: String) -> String {
        name.hasSuffix(".localized") ? String(name.dropLast(".localized".count)) : name
    }
}
