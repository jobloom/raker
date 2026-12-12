import Darwin
import FileSystemKit
import Foundation
import RakerModel
import Testing
@testable import ScanEngine

private struct Opened: FileMetadataSource {
    var dates: [String: Date] = [:]
    func lastOpened(_ path: String) -> Date? { dates.first { path.hasSuffix($0.key) }?.value }
    func downloadSource(_ path: String) -> DownloadSource? { nil }
}

private struct CloudFiles: CloudFileChecking {
    var synced: Set<String> = []
    func status(of path: String) -> CloudStatus { synced.contains(path) ? .synced : .local }
}

/// Answers `mdfind` with the paths given, separated by NUL as `-0` makes it, and records what
/// it was asked.
private final class CannedSpotlight: ProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var received: [ProcessRunner.Command] = []
    private let paths: [String]?

    init(_ paths: [String]?) {
        self.paths = paths
    }

    var commands: [ProcessRunner.Command] { lock.withLock { received } }

    func run(_ command: ProcessRunner.Command) throws(ProcessRunner.Failure) -> ProcessRunner.Output {
        lock.withLock { received.append(command) }
        guard let paths else { throw .couldNotStart(path: command.executable, code: ENOENT) }
        let output = paths.reduce(into: Data()) { data, path in
            data.append(Data(path.utf8))
            data.append(0)
        }
        return ProcessRunner.Output(termination: .exited(0), standardOutput: output)
    }
}

private extension Finding {
    var path: String {
        if case .file(let ref) = subject { return ref.path }
        return ""
    }
}

/// A throwaway home folder holding screenshots, files that only look like them, and places
/// screenshots are never looked for. Every file is a fixture: nothing real is read.
private struct ScreenshotHome {
    let fixture: Fixture
    var home: String { fixture.path }

    init() throws {
        fixture = try Fixture()
        try FileManager.default.createDirectory(atPath: home + "/Desktop", withIntermediateDirectories: true)
    }

    /// A file, marked as a screen capture the way macOS marks one, taken at `taken`.
    @discardableResult
    func screenshot(_ relative: String, taken: Date = Date(timeIntervalSince1970: 1_765_000_000), bytes: Int = 20_000,
                    marked: Bool = true) throws -> String {
        try fixture.file(relative, bytes: bytes)
        let path = home + "/" + relative
        if marked {
            let value = try PropertyListSerialization.data(fromPropertyList: true, format: .binary, options: 0)
            let result = value.withUnsafeBytes { setxattr(path, ScreenCaptureAttribute.name, $0.baseAddress, value.count, 0, XATTR_NOFOLLOW) }
            #expect(result == 0)
        }
        var values = URLResourceValues()
        values.creationDate = taken
        var url = URL(fileURLWithPath: path)
        try url.setResourceValues(values)
        return path
    }

    var desktop: ScreenshotLocation { ScreenshotLocation(folder: home + "/Desktop", isChosen: false) }

    func finder(_ location: ScreenshotLocation? = nil, spotlight: [String]? = [], exclusions: [String] = [],
                lockedOriginals: [String] = [], synced: Set<String> = [], opened: [String: Date] = [:]) -> ScreenshotFinder {
        ScreenshotFinder(home: home, location: location ?? desktop, spotlight: spotlight.map { CannedSpotlight($0) },
                         metadata: Opened(dates: opened), exclusions: exclusions, lockedOriginals: lockedOriginals,
                         cloudFiles: CloudFiles(synced: synced))
    }

    func remove() {
        fixture.remove()
    }
}

private let december = Date(timeIntervalSince1970: 1_765_000_000)  // 2025-12-06
private let october = Date(timeIntervalSince1970: 1_760_000_000)  // 2025-10-09

@Suite("Screenshots")
struct ScreenshotFinderTests {
    @Test("The screenshot folder is the one in the Screenshot app's settings, else the Desktop")
    func location() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let home = fixture.path
        try FileManager.default.createDirectory(atPath: home + "/Pictures/Shots", withIntermediateDirectories: true)
        try fixture.file("Pictures/file", bytes: 10)
        #expect(ScreenshotLocation.resolve(setting: nil, home: home) == ScreenshotLocation(folder: home + "/Desktop", isChosen: false))
        #expect(ScreenshotLocation.resolve(setting: "  ", home: home).folder == home + "/Desktop")
        #expect(ScreenshotLocation.resolve(setting: "~/Pictures/Shots/", home: home)
            == ScreenshotLocation(folder: home + "/Pictures/Shots", isChosen: true))
        #expect(ScreenshotLocation.resolve(setting: home + "/Pictures/Shots", home: home).isChosen)
        // A folder that's gone, a file, or a relative path: macOS saves to the Desktop then.
        #expect(ScreenshotLocation.resolve(setting: "~/Gone", home: home).folder == home + "/Desktop")
        #expect(ScreenshotLocation.resolve(setting: "~/Pictures/file", home: home).folder == home + "/Desktop")
        #expect(ScreenshotLocation.resolve(setting: "Pictures/Shots", home: home).folder == home + "/Desktop")
        #expect(!ScreenshotLocation.resolve(setting: "~/Desktop", home: home).isChosen)

        // A folder macOS keeps Raker out of stays the one chosen, and the search says it's refused,
        // rather than look in the Desktop instead.
        try FileManager.default.createDirectory(atPath: home + "/Locked/Shots", withIntermediateDirectories: true)
        chmod(home + "/Locked", 0)
        defer { chmod(home + "/Locked", 0o755) }
        let locked = ScreenshotLocation.resolve(setting: "~/Locked/Shots", home: home)
        #expect(locked == ScreenshotLocation(folder: home + "/Locked/Shots", isChosen: true))
        let report = try #require(ScreenshotFinder(home: home, location: locked, spotlight: nil).find())
        #expect(report.folderRefused && report.findings.isEmpty)
    }

    @Test("Screenshots in the screenshot folder are found by macOS's mark, not by their names")
    func screenshotFolder() throws {
        let home = try ScreenshotHome()
        defer { home.remove() }
        let shot = try home.screenshot("Desktop/Screenshot 2025-12-06 at 10.12.00.png", taken: december)
        let recording = try home.screenshot("Desktop/Screen Recording 2025-10-09 at 09.00.00.mov", taken: october, bytes: 90_000)
        let older = try home.screenshot("Desktop/Old shots/2024/capture.png", taken: october)
        // Looks like one, isn't marked as one.
        try home.screenshot("Desktop/Screenshot of the contract.png", marked: false)
        // Hidden, in a package or too deep: never looked in.
        try home.screenshot("Desktop/.hidden/shot.png")
        try home.screenshot("Desktop/Tool.app/Contents/Resources/shot.png")
        try home.screenshot("Desktop/a/b/c/deep.png")
        // A link to a screenshot isn't one of its own.
        try FileManager.default.createSymbolicLink(atPath: home.home + "/Desktop/link.png", withDestinationPath: shot)

        let report = try #require(home.finder(spotlight: nil).find())
        #expect(report.findings.map(\.path) == [shot, older, recording] || report.findings.map(\.path) == [shot, recording, older])
        #expect(Set(report.findings.map(\.path)) == [shot, recording, older])
        #expect(!report.spotlightAnswered && !report.folderRefused && report.notRead == 0)
        let first = try #require(report.findings.first)
        #expect(first.path == shot)
        #expect(ScreenshotFinder.takenDate(of: first) == december)
        #expect(first.category == "screenshots.image")
        #expect(report.findings.first { $0.path == recording }?.category == "screenshots.recording")
        #expect(report.findings.first { $0.path == recording }?.explanation.hasPrefix("A screen recording macOS saved on") == true)
    }

    @Test("Spotlight's answers are checked on disk, and only loose files in the home folder count")
    func spotlightAnswers() throws {
        let home = try ScreenshotHome()
        defer { home.remove() }
        let pictures = try home.screenshot("Pictures/Trip/shot.png")
        let documents = try home.screenshot("Documents/Receipts/shot.png")
        let unmarked = try home.screenshot("Pictures/plain.png", marked: false)
        let library = try home.screenshot("Library/Containers/com.example/Data/shot.png")
        let trash = try home.screenshot(".Trash/shot.png")
        let package = try home.screenshot("Pictures/Album.photoslibrary/originals/shot.png")
        let deep = try home.screenshot("Desktop/a/b/c/deep.png")
        let outside = "/private/tmp/elsewhere/shot.png"
        let spotlight = [pictures, documents, unmarked, library, trash, package, deep, outside, home.home + "/Pictures/gone.png"]

        let finder = home.finder(spotlight: spotlight)
        // Documents isn't readable yet; everything else is.
        let report = try #require(finder.find(mayRead: { !$0.hasPrefix(home.home + "/Documents/") }))
        #expect(Set(report.findings.map(\.path)) == [pictures, deep])
        #expect(report.spotlightAnswered && report.notRead == 1)

        let everything = try #require(finder.find())
        #expect(Set(everything.findings.map(\.path)) == [pictures, documents, deep])
        #expect(everything.notRead == 0)
    }

    @Test("A screenshot folder that holds folders Raker may not read yet, such as the home folder, leaves them alone")
    func gatedSubfolders() throws {
        let home = try ScreenshotHome()
        defer { home.remove() }
        let loose = try home.screenshot("loose.png")
        let pictures = try home.screenshot("Pictures/shot.png")
        try home.screenshot("Documents/shot.png")
        let chosen = ScreenshotLocation(folder: home.home, isChosen: true)
        let closed: (String) -> Bool = { !$0.hasPrefix(home.home + "/Documents") }
        let report = try #require(home.finder(chosen, spotlight: nil).find(mayRead: closed))
        #expect(Set(report.findings.map(\.path)) == [loose, pictures])
        // Spotlight's answers in a closed folder stay unread, even inside the screenshot folder.
        let documents = home.home + "/Documents/shot.png"
        let asked = try #require(home.finder(chosen, spotlight: [documents, pictures]).find(mayRead: closed))
        #expect(Set(asked.findings.map(\.path)) == [loose, pictures])
        #expect(asked.notRead == 1)
    }

    @Test("Spotlight is asked about the home folder, by mdfind's absolute path with arguments, never through a shell")
    func spotlightCommand() throws {
        let home = try ScreenshotHome()
        defer { home.remove() }
        let spotlight = CannedSpotlight([])
        let finder = ScreenshotFinder(home: home.home, location: home.desktop, spotlight: spotlight, cloudFiles: CloudFiles())
        _ = finder.find()
        let command = try #require(spotlight.commands.first)
        #expect(command.executable == "/usr/bin/mdfind")
        #expect(command.arguments == ["-0", "-onlyin", home.home, "kMDItemIsScreenCapture == 1"])
        #expect(command.timeout <= .seconds(15))
    }

    @Test("Every screenshot is for review: never chosen, to the Trash; what the person keeps isn't listed")
    func reviewOnly() throws {
        let home = try ScreenshotHome()
        defer { home.remove() }
        let kept = try home.screenshot("Desktop/kept.png")
        let locked = try home.screenshot("Desktop/Originals/locked.png")
        let synced = try home.screenshot("Desktop/synced.png")
        let plain = try home.screenshot("Desktop/plain.png")
        let report = try #require(home.finder(exclusions: [kept], lockedOriginals: [home.home + "/Desktop/Originals"],
                                              synced: [synced], opened: ["plain.png": october]).find())
        #expect(Set(report.findings.map(\.path)) == [synced, plain])
        #expect(!report.findings.contains { $0.path == locked })
        #expect(report.findings.allSatisfy { $0.safety == .review && !$0.preselected && !$0.isRuleMarkedRebuildable })
        #expect(report.findings.first { $0.path == synced }?.constraints == [.synced(provider: "cloud")])
        #expect(report.findings.first { $0.path == plain }?.evidence.contains(.lastOpened(october)) == true)
        #expect(report.findings.allSatisfy { $0.id == "screenshots:" + $0.path })
    }

    @Test("A screenshot folder macOS keeps Raker out of says so")
    func refusedFolder() throws {
        let home = try ScreenshotHome()
        defer {
            chmod(home.home + "/Desktop", 0o755)
            home.remove()
        }
        try home.screenshot("Desktop/shot.png")
        chmod(home.home + "/Desktop", 0)
        let report = try #require(home.finder(spotlight: nil).find())
        #expect(report.folderRefused && report.findings.isEmpty)
    }

    @Test("macOS's mark is read as macOS writes it")
    func markValues() throws {
        func plist(_ value: Any) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
        }
        #expect(ScreenCaptureAttribute.isTrue(try plist(true)))
        #expect(ScreenCaptureAttribute.isTrue(try plist(1)))
        #expect(!ScreenCaptureAttribute.isTrue(try plist(false)))
        #expect(!ScreenCaptureAttribute.isTrue(try plist(0)))
        #expect(ScreenCaptureAttribute.isTrue(Data("1".utf8)))
        #expect(!ScreenCaptureAttribute.isTrue(Data("no".utf8)))
        #expect(!ScreenCaptureAttribute.isTrue(Data([0xFF, 0x00, 0x13])))
    }

    @Test("Music, TV and Podcasts downloads are measured from each app's folders, with Music's and TV's parts named")
    func downloadedMedia() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.file("Music/Music/Media.localized/Apple Music/Artist/Album/01 Song.m4p", bytes: 300_000)
        try fixture.file("Music/Music/Media.localized/Music/Artist/Album/02 Song.m4a", bytes: 100_000)
        try FileManager.default.createDirectory(atPath: fixture.path + "/Music/Music/Media.localized/Automatically Add to Music.localized",
                                                withIntermediateDirectories: true)
        try fixture.file("Music/Music/Music Library.musiclibrary/Library.musicdb", bytes: 50_000)
        try fixture.file("Movies/TV/Media.localized/Movies/Film (2024)/Film (2024).m4v", bytes: 500_000)
        try fixture.file("Library/Group Containers/243LU875E5.groups.com.apple.podcasts/Library/Cache/1A2B.mp3", bytes: 200_000)
        try fixture.file("Library/Group Containers/243LU875E5.groups.com.apple.podcasts/Library/Caches/thumbnails.db", bytes: 70_000)

        let media = try #require(DownloadedMedia.measure(home: fixture.path))
        #expect(media.map(\.app) == [.music, .tv, .podcasts])
        let music = media[0]
        #expect(music.folders == [fixture.path + "/Music/Music/Media.localized"])
        // The library's own database isn't a download.
        #expect(music.bytes >= 400_000 && music.bytes < 450_000)
        #expect(music.parts.map(\.name) == ["Apple Music", "Music"])
        #expect(media[1].parts.map(\.name) == ["Movies"] && media[1].bytes >= 500_000)
        #expect(media[2].bytes >= 200_000 && media[2].bytes < 270_000 && media[2].parts.isEmpty)
        #expect(media.allSatisfy { !$0.notRead && !$0.isRefused })

        // Podcasts' container is read only once macOS lets Raker read other apps' data.
        let guarded = try #require(DownloadedMedia.measure(home: fixture.path, mayRead: { !$0.contains("/Group Containers/") }))
        #expect(guarded[2].notRead && guarded[2].bytes == 0)
        #expect(guarded[0].bytes == music.bytes)

        // Nothing there: no folders and no bytes, and nothing to complain about.
        let empty = try Fixture()
        defer { empty.remove() }
        let none = try #require(DownloadedMedia.measure(home: empty.path))
        #expect(none.allSatisfy { $0.folders.isEmpty && $0.bytes == 0 && !$0.isRefused })
    }

    @Test("Each app says how to remove its downloads itself")
    func mediaApps() {
        #expect(MediaApp.allCases.map(\.bundleID) == ["com.apple.Music", "com.apple.TV", "com.apple.podcasts"])
        #expect(MediaApp.allCases.allSatisfy { $0.howToRemove.contains("Remove Download") })
    }
}
