import FileSystemKit
import Foundation
import RakerModel
import Testing
@testable import ScanEngine

private struct FakeMetadata: FileMetadataSource {
    var opened: [String: Date] = [:]
    var sources: [String: DownloadSource] = [:]

    func lastOpened(_ path: String) -> Date? {
        opened.first { path.hasSuffix($0.key) }?.value
    }

    func downloadSource(_ path: String) -> DownloadSource? {
        sources.first { path.hasSuffix($0.key) }?.value
    }
}

private struct SyncedFiles: CloudFileChecking {
    var paths: Set<String>
    var unreadable: Set<String> = []
    func status(of path: String) -> CloudStatus {
        paths.contains(path) ? .synced : unreadable.contains(path) ? .unknown : .local
    }
}

@Suite("PersonalFileFinder")
struct PersonalFileFinderTests {
    @Test("Downloaded iCloud files, and files whose cloud status can't be read, stay visible but marked synced")
    func materializedCloudFile() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.file("Downloads/report.pdf", bytes: 100_000)
        try fixture.file("Downloads/unreadable.pdf", bytes: 100_000)
        let path = fixture.path + "/Downloads/report.pdf"
        let finder = PersonalFileFinder(metadata: FakeMetadata(), installedAppNames: [], homeDirectory: fixture.path,
                                        cloudFiles: SyncedFiles(paths: [path], unreadable: [fixture.path + "/Downloads/unreadable.pdf"]))
        let tree = try await ScanEngine().scan(ScanScope(path: fixture.path + "/Downloads")).tree
        let downloads = finder.downloads(in: tree)
        let large = finder.largeFiles(in: tree, criteria: .init(minimumSize: 1))
        #expect(downloads.count == 2)
        #expect(large.count == 2)
        #expect((downloads + large).allSatisfy { $0.constraints.contains(.synced(provider: "cloud")) && !$0.preselected })
    }

    @Test("Lists what's in Downloads with its origin, and matches installers to installed apps")
    func downloads() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.file("Downloads/Docker.dmg", bytes: 60_000)
        try fixture.file("Downloads/Figma-125.0.dmg", bytes: 40_000)
        try fixture.file("Downloads/Archive-2019.zip", bytes: 30_000)
        try fixture.file("Downloads/notes.txt", bytes: 1_000)
        try fixture.file("Downloads/.DS_Store", bytes: 6_000)
        try fixture.file("Downloads/Example.app/Contents/MacOS/Example", bytes: 20_000)
        let metadata = FakeMetadata(
            opened: ["notes.txt": Date(timeIntervalSince1970: 1_700_000_000)],
            sources: ["Docker.dmg": DownloadSource(
                urls: ["https://desktop.docker.com/mac/Docker.dmg", "https://www.docker.com/products/docker-desktop/"],
                agent: "Safari", downloadedAt: nil
            )]
        )
        let finder = PersonalFileFinder(metadata: metadata, installedAppNames: ["Docker", "Figma", "Arc", "Example"],
                                        homeDirectory: fixture.path)

        let tree = try await ScanEngine().scan(ScanScope(path: fixture.path + "/Downloads")).tree
        let findings = finder.downloads(in: tree)
        let byName = Dictionary(uniqueKeysWithValues: findings.map { (($0.id as NSString).lastPathComponent, $0) })

        #expect(byName.keys.sorted() == ["Archive-2019.zip", "Docker.dmg", "Example.app", "Figma-125.0.dmg", "notes.txt"])
        #expect(byName["Docker.dmg"]?.evidence.contains(.appInstalled(name: "Docker")) == true)
        #expect(byName["Docker.dmg"]?.evidence.contains(.downloadedFrom("docker.com")) == true)
        #expect(byName["Figma-125.0.dmg"]?.evidence.contains(.appInstalled(name: "Figma")) == true)
        #expect(byName["Archive-2019.zip"]?.evidence.contains { if case .appInstalled = $0 { true } else { false } } == false)
        #expect(byName["Example.app"]?.category == "downloads.apps")
        #expect(byName["notes.txt"]?.evidence.contains(.lastOpened(Date(timeIntervalSince1970: 1_700_000_000))) == true)
        #expect(findings.allSatisfy { $0.safety == .review && !$0.preselected })
        #expect(findings.first.map { ($0.id as NSString).lastPathComponent } == "Docker.dmg")
    }

    @Test("Finds large files, leaving out apps, ~/Library and hidden folders")
    func largeFiles() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.file("Movies/holiday.mov", bytes: 300_000)
        try fixture.file("Documents/big.pdf", bytes: 150_000)
        try fixture.file("Documents/small.pdf", bytes: 10_000)
        try fixture.file("Library/Containers/vm.img", bytes: 400_000)
        try fixture.file("Tools.app/Contents/Resources/payload.bin", bytes: 500_000)
        try fixture.file(".hidden/secret.bin", bytes: 600_000)
        let finder = PersonalFileFinder(metadata: FakeMetadata(), installedAppNames: [], homeDirectory: fixture.path)

        let tree = try await ScanEngine().scan(ScanScope(path: fixture.path)).tree
        let names = finder.largeFiles(in: tree, criteria: .init(minimumSize: 100_000)).map { ($0.id as NSString).lastPathComponent }

        #expect(names == ["holiday.mov", "big.pdf"])
    }

    @Test("Leaves out what the user excluded or locked")
    func userRules() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.file("Downloads/Project/archive.zip", bytes: 50_000)
        try fixture.file("Downloads/Keep.dmg", bytes: 40_000)
        try fixture.file("Downloads/Other.dmg", bytes: 30_000)
        let finder = PersonalFileFinder(
            metadata: FakeMetadata(), installedAppNames: [], homeDirectory: fixture.path,
            exclusions: [fixture.path + "/Downloads/Project"], lockedOriginals: [fixture.path + "/Downloads/Keep.dmg"]
        )

        let tree = try await ScanEngine().scan(ScanScope(path: fixture.path + "/Downloads")).tree
        let names = finder.downloads(in: tree).map { ($0.id as NSString).lastPathComponent }

        #expect(names == ["Other.dmg"])
    }

    @Test("Can limit large files to ones not opened for a while")
    func notOpenedFilter() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.file("Movies/old.mov", bytes: 300_000)
        try fixture.file("Movies/recent.mov", bytes: 300_000)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let metadata = FakeMetadata(opened: [
            "old.mov": now.addingTimeInterval(-400 * 86_400),
            "recent.mov": now.addingTimeInterval(-10 * 86_400),
        ])
        let finder = PersonalFileFinder(metadata: metadata, installedAppNames: [], homeDirectory: fixture.path, now: { now })

        let tree = try await ScanEngine().scan(ScanScope(path: fixture.path)).tree
        let findings = finder.largeFiles(in: tree, criteria: .init(minimumSize: 100_000, notOpenedForDays: 365))

        #expect(findings.map { ($0.id as NSString).lastPathComponent } == ["old.mov"])
        #expect(findings.first?.evidence.contains(.olderThan(days: 365)) == true)
    }
}

@Suite("InstallerMatcher")
struct InstallerMatcherTests {
    @Test("Narrows large files to one kind, from that kind's size, with a virtual machine as one item")
    func kinds() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.file("Movies/trip.mov", bytes: 300_000)
        try fixture.file("Music/song.mp3", bytes: 200_000)
        try fixture.file("Backups/old.zip", bytes: 250_000)
        try fixture.file("Installers/tool.dmg", bytes: 150_000)
        try fixture.file("Papers/thesis.pdf", bytes: 120_000)
        try fixture.file("Machines/Windows.pvm/Windows.hdd/disk.hds", bytes: 400_000)
        try fixture.file("Machines/Windows.pvm/config.pvs", bytes: 10_000)
        let finder = PersonalFileFinder(metadata: FakeMetadata(), installedAppNames: [], homeDirectory: fixture.path)
        let tree = try await ScanEngine().scan(ScanScope(path: fixture.path)).tree
        func names(_ kind: LargeFileKind?) -> [String] {
            finder.largeFiles(in: tree, criteria: .init(minimumSize: 1, kind: kind)).map { ($0.id as NSString).lastPathComponent }
        }

        #expect(names(nil) == ["Windows.pvm", "trip.mov", "old.zip", "song.mp3", "tool.dmg", "thesis.pdf"])
        #expect(names(.video) == ["trip.mov"])
        #expect(names(.audio) == ["song.mp3"])
        #expect(names(.archives) == ["old.zip"])
        #expect(names(.diskImages) == ["tool.dmg"])
        #expect(names(.documents) == ["thesis.pdf"])
        #expect(names(.virtualMachines) == ["Windows.pvm"])

        var criteria = PersonalFileFinder.LargeFileCriteria(minimumSize: 10_000_000)
        criteria.choose(.video)
        #expect(criteria.kind == .video && criteria.minimumSize == 1_000_000_000)
        criteria.choose(.audio)
        #expect(criteria.minimumSize == 50_000_000)
        criteria.choose(nil)
        #expect(criteria.kind == nil && criteria.minimumSize == 50_000_000)
        #expect(LargeFileKind.allCases.allSatisfy { $0.defaultMinimumSize >= 50_000_000 })
    }

    @Test("Lists what chat apps saved outside Downloads, from that app, for review only")
    func chatDownloads() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.file("Documents/ViberDownloads/photo.jpg", bytes: 120_000)
        try fixture.file("Documents/ViberDownloads/contract.pdf", bytes: 80_000)
        try fixture.file("Documents/ViberDownloads/.hidden", bytes: 1_000)
        try fixture.file("Documents/Zoom/2026-11-02 Standup/recording.mp4", bytes: 300_000)
        let folders = PersonalFileFinder.chatDownloadFolders(home: fixture.path)
        #expect(folders.map(\.app) == ["Viber", "Zoom"])
        #expect(PersonalFileFinder.chatDownloadFolders(home: fixture.path + "/Documents").isEmpty)

        let finder = PersonalFileFinder(metadata: FakeMetadata(), installedAppNames: ["Contract"], homeDirectory: fixture.path)
        let viber = try #require(folders.first)
        let tree = try await ScanEngine().scan(ScanScope(path: viber.path)).tree
        let findings = finder.chatDownloads(in: tree, from: viber)
        #expect(findings.map { ($0.id as NSString).lastPathComponent } == ["photo.jpg", "contract.pdf"])
        #expect(findings.allSatisfy {
            $0.id.hasPrefix("downloads:") && $0.safety == .review && !$0.preselected && !$0.isRuleMarkedRebuildable
                && $0.evidence.contains(.downloadedFrom("Viber"))
                && !$0.evidence.contains { if case .appInstalled = $0 { true } else { false } }
        })

        let zoom = try #require(folders.last)
        let zoomTree = try await ScanEngine().scan(ScanScope(path: zoom.path)).tree
        let meeting = try #require(finder.chatDownloads(in: zoomTree, from: zoom).first)
        #expect((meeting.id as NSString).lastPathComponent == "2026-11-02 Standup")
        #expect(meeting.explanation.contains("Zoom"))
    }

    @Test("Reads the app name out of installer file names", arguments: [
        ("Docker.dmg", ["docker"]),
        ("Figma-125.0.dmg", ["figma"]),
        ("Xcode_26.4.xip", ["xcode"]),
        ("GoogleChrome.dmg", ["google", "chrome"]),
        ("VSCode-darwin-universal.zip", ["vscode"]),
        ("Slack-4.46.dmg", ["slack"]),
        ("tool-v2.1.tar.gz", ["tool"]),
        ("Raycast_arm64.dmg", ["raycast"]),
    ])
    func words(fileName: String, expected: [String]) {
        #expect(InstallerMatcher.words(ofFileNamed: fileName) == expected)
    }

    @Test("Matches whole words only")
    func matching() {
        let apps = ["Arc", "Google Chrome", "Docker"]
        #expect(InstallerMatcher.installedApp(forFileNamed: "googlechrome.dmg", among: apps) == "Google Chrome")
        #expect(InstallerMatcher.installedApp(forFileNamed: "Docker-Desktop-4.40.dmg", among: apps) == "Docker")
        #expect(InstallerMatcher.installedApp(forFileNamed: "Archive-2019.zip", among: apps) == nil)
        #expect(InstallerMatcher.installedApp(forFileNamed: "Go.pkg", among: ["Go"]) == nil)
    }

    @Test("Personal-file review stops without returning partial findings when cancelled")
    func cancelledFindings() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.file("download.bin", bytes: 100_000)
        let tree = try await ScanEngine().scan(ScanScope(path: fixture.path)).tree
        let finder = PersonalFileFinder(metadata: FakeMetadata(), installedAppNames: [], homeDirectory: fixture.path)
        let cancellation = CancellationFlag()
        cancellation.cancel()
        #expect(finder.downloads(in: tree, cancellation: cancellation).isEmpty)
        #expect(finder.largeFiles(in: tree, criteria: .init(minimumSize: 1), cancellation: cancellation).isEmpty)
    }

    @Test("Stopping review midway returns nothing rather than part of the list")
    func cancelledMidway() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for index in 0 ..< 6 {
            try fixture.file("download-\(index).bin", bytes: 100_000 + index * 1_000)
        }
        let tree = try await ScanEngine().scan(ScanScope(path: fixture.path)).tree
        let downloadsStop = StopMidway()
        let downloadsFinder = PersonalFileFinder(metadata: downloadsStop, installedAppNames: [], homeDirectory: fixture.path)
        #expect(downloadsFinder.downloads(in: tree, cancellation: downloadsStop.cancellation).isEmpty)
        #expect(downloadsStop.cancellation.isCancelled)

        let largeStop = StopMidway()
        let largeFinder = PersonalFileFinder(metadata: largeStop, installedAppNames: [], homeDirectory: fixture.path)
        let criteria = PersonalFileFinder.LargeFileCriteria(minimumSize: 1, notOpenedForDays: 1)
        #expect(largeFinder.largeFiles(in: tree, criteria: criteria, cancellation: largeStop.cancellation).isEmpty)
        #expect(largeStop.cancellation.isCancelled)
    }
}

/// Presses Stop while the finder is working through its list: the second time it asks
/// about a file, after the first finding is already built.
private final class StopMidway: FileMetadataSource, @unchecked Sendable {
    let cancellation = CancellationFlag()
    private let lock = NSLock()
    private var questions = 0

    func lastOpened(_ path: String) -> Date? {
        count()
        return nil
    }

    func downloadSource(_ path: String) -> DownloadSource? {
        count()
        return nil
    }

    private func count() {
        lock.lock()
        questions += 1
        let stop = questions == 2
        lock.unlock()
        if stop { cancellation.cancel() }
    }
}
