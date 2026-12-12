import Darwin
import FileSystemKit
import Foundation
import RakerModel
import Testing
@testable import ScanEngine

private let gigabyte: UInt64 = 1_000_000_000

/// A measurement put together by hand: places with the sizes a walk would have found.
private struct Canned {
    var environment = SystemDataEnvironment(home: "/Users/alex", volumes: StartupDisk.Volumes(
        diskName: "Macintosh HD", system: 12 * gigabyte,
        others: [.init(mountPath: "/System/Volumes/VM", usedBytes: 3 * gigabyte),
                 .init(mountPath: "/System/Volumes/Preboot", usedBytes: 7 * gigabyte)]))
    var locations: [SystemDataLocation] = []
    var sizes: [SystemDataLocation.Place: SystemDataSize] = [:]
    /// 500 GB, 300 GB available of which 20 GB is purgeable: System Settings shows 200 GB used.
    var space = VolumeSpace(total: 500 * gigabyte, free: 280 * gigabyte, availableIncludingPurgeable: 300 * gigabyte)

    mutating func add(_ owner: SystemDataLocation.Owner, _ path: String, allocated: UInt64, own: UInt64? = nil,
                      partial: Bool = false, refused: Bool = false) {
        locations.append(SystemDataLocation(owner, .path(path)))
        sizes[.path(path)] = SystemDataSize(allocated: allocated, own: own ?? allocated, isPartial: partial, isRefused: refused)
    }

    mutating func addVolume(_ owner: SystemDataLocation.Owner, _ mount: String, bytes: UInt64) {
        locations.append(SystemDataLocation(owner, .volume(mount)))
        sizes[.volume(mount)] = SystemDataSize(allocated: bytes, own: bytes, source: .volume)
    }

    var measurement: SystemDataMeasurement {
        SystemDataMeasurement(environment: environment, locations: locations, sizes: sizes, space: space, snapshots: .success([]))
    }
}

/// The report's arithmetic, which every report must keep.
private func expectAddsUp(_ report: SystemDataReport, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(report.used == report.space.total - report.space.availableIncludingPurgeable, sourceLocation: sourceLocation)
    #expect(report.categoriesBytes == report.categories.reduce(0) { $0 + $1.bytes }, sourceLocation: sourceLocation)
    #expect(report.estimate == (report.used > report.categoriesBytes ? report.used - report.categoriesBytes : 0),
            sourceLocation: sourceLocation)
    #expect(report.partsBytes == report.segments.reduce(0) { $0 + $1.bytes }, sourceLocation: sourceLocation)
    #expect(report.total == report.partsBytes + report.unaccounted, sourceLocation: sourceLocation)
    #expect(report.total == max(report.estimate, report.partsBytes), sourceLocation: sourceLocation)
    for segment in report.segments {
        #expect(segment.bytes == segment.locations.reduce(0) { $0 + $1.bytes }, sourceLocation: sourceLocation)
    }
}

@Suite("System Data explainer")
struct SystemDataExplainerTests {
    // MARK: The arithmetic

    @Test("System Data is what's used less what System Settings counts apart; the parts and the rest add up to it")
    func addsUp() {
        var canned = Canned()
        canned.addVolume(.category(.macOS), "/", bytes: 12 * gigabyte)
        canned.add(.category(.applications), "/Applications", allocated: 30 * gigabyte)
        canned.add(.category(.personalFiles), "/Users/alex/Documents", allocated: 60 * gigabyte)
        canned.addVolume(.part(.swap), "/System/Volumes/VM", bytes: 3 * gigabyte)
        canned.add(.part(.caches), "/Users/alex/Library/Caches", allocated: 9 * gigabyte)
        canned.add(.part(.logs), "/private/var/log", allocated: 1 * gigabyte)
        canned.addVolume(.part(.macOSVolumes), "/System/Volumes/Preboot", bytes: 7 * gigabyte)
        let report = canned.measurement.report
        expectAddsUp(report)
        #expect(report.used == 200 * gigabyte)
        #expect(report.categoriesBytes == 102 * gigabyte)
        #expect(report.estimate == 98 * gigabyte)
        #expect(report.segment(.caches)?.bytes == 9 * gigabyte)
        #expect(report.segment(.swap)?.bytes == 3 * gigabyte)
        #expect(report.segment(.macOSVolumes)?.bytes == 7 * gigabyte)
        #expect(report.partsBytes == 20 * gigabyte)
        #expect(report.unaccounted == 78 * gigabyte)
        #expect(report.total == 98 * gigabyte)
        #expect(!report.partsExceedEstimate)
        #expect(report.largestSegments.map(\.part) == [.caches, .macOSVolumes, .swap, .logs])
    }

    @Test("A place inside another counts once: with the one attributed first, and taken out of the one around it")
    func nestedPlacesCountOnce() {
        var canned = Canned()
        // App data holds container caches and a VM disk, which count as caches and VM disks.
        canned.add(.part(.appData), "/Users/alex/Library/Containers", allocated: 10 * gigabyte)
        canned.add(.part(.caches), "/Users/alex/Library/Containers/com.example/Data/Library/Caches", allocated: 3 * gigabyte)
        canned.add(.part(.virtualMachines), "/Users/alex/Library/Containers/com.docker.docker/Data/vms", allocated: 4 * gigabyte)
        // Inside the caches, a folder only listed later: already counted, so it adds nothing.
        canned.add(.part(.appData), "/Users/alex/Library/Containers/com.example/Data/Library/Caches/inner", allocated: 1 * gigabyte)
        // The Trash is hidden, and is a category: it counts there, never among hidden items.
        canned.add(.category(.trash), "/Users/alex/.Trash", allocated: 2 * gigabyte)
        canned.add(.part(.hiddenItems), "/Users/alex/.Trash", allocated: 2 * gigabyte)
        canned.add(.part(.hiddenItems), "/Users/alex/.npm", allocated: 1 * gigabyte)
        // iPhone backups inside Application Support are iOS Files, outside System Data.
        canned.add(.category(.iOSFiles), "/Users/alex/Library/Application Support/MobileSync/Backup", allocated: 5 * gigabyte)
        canned.add(.part(.appData), "/Users/alex/Library/Application Support", allocated: 8 * gigabyte)
        let report = canned.measurement.report
        expectAddsUp(report)
        #expect(report.segment(.caches)?.bytes == 3 * gigabyte)
        #expect(report.segment(.virtualMachines)?.bytes == 4 * gigabyte)
        #expect(report.segment(.appData)?.bytes == 3 * gigabyte + 3 * gigabyte)
        #expect(report.segment(.appData)?.locations.map(\.path)
            == ["/Users/alex/Library/Application Support", "/Users/alex/Library/Containers"])
        #expect(report.category(.trash)?.bytes == 2 * gigabyte)
        #expect(report.segment(.hiddenItems)?.bytes == 1 * gigabyte)
        #expect(report.segment(.hiddenItems)?.locations.map(\.path) == ["/Users/alex/.npm"])
        #expect(report.category(.iOSFiles)?.bytes == 5 * gigabyte)
    }

    @Test("A volume holds what's below its mount point; the system volume holds none of the paths")
    func volumesHoldTheirPaths() {
        var canned = Canned()
        canned.addVolume(.category(.macOS), "/", bytes: 12 * gigabyte)
        canned.addVolume(.part(.swap), "/System/Volumes/VM", bytes: 3 * gigabyte)
        canned.add(.part(.sleepImage), "/System/Volumes/VM/sleepimage", allocated: 1 * gigabyte)
        canned.add(.part(.caches), "/Library/Caches", allocated: 2 * gigabyte)
        let report = canned.measurement.report
        expectAddsUp(report)
        // The sleep image is attributed before swap, and swap is the rest of the volume.
        #expect(report.segment(.sleepImage)?.bytes == 1 * gigabyte)
        #expect(report.segment(.swap)?.bytes == 2 * gigabyte)
        #expect(report.segment(.caches)?.bytes == 2 * gigabyte)
        #expect(report.category(.macOS)?.bytes == 12 * gigabyte)
    }

    @Test("Parts count what's their own, so a clone of an app counts with the app; categories count every block")
    func clonesCountWithTheApp() {
        var canned = Canned()
        canned.add(.category(.applications), "/Applications/Browser.app", allocated: 2 * gigabyte, own: 1 * gigabyte)
        canned.add(.part(.caches), "/private/var/folders", allocated: 16 * gigabyte, own: 3 * gigabyte)
        let report = canned.measurement.report
        expectAddsUp(report)
        #expect(report.category(.applications)?.bytes == 2 * gigabyte)
        #expect(report.segment(.caches)?.bytes == 3 * gigabyte)
    }

    @Test("When the parts measure more than the estimate leaves, the total is the parts and nothing is unattributed")
    func partsExceedingTheEstimate() {
        var canned = Canned()
        canned.space = VolumeSpace(total: 100 * gigabyte, free: 40 * gigabyte, availableIncludingPurgeable: 50 * gigabyte)
        canned.add(.category(.personalFiles), "/Users/alex/Documents", allocated: 45 * gigabyte)
        canned.add(.part(.caches), "/Users/alex/Library/Caches", allocated: 8 * gigabyte)
        let report = canned.measurement.report
        expectAddsUp(report)
        #expect(report.estimate == 5 * gigabyte)
        #expect(report.total == 8 * gigabyte)
        #expect(report.unaccounted == 0)
        #expect(report.partsExceedEstimate)

        // Categories bigger than the used space leave an estimate of nothing, never less.
        canned.add(.category(.applications), "/Applications", allocated: 90 * gigabyte)
        let over = canned.measurement.report
        expectAddsUp(over)
        #expect(over.estimate == 0)
        #expect(over.total == 8 * gigabyte)
    }

    @Test("A place that isn't there adds nothing and swallows nothing inside it")
    func missingPlaces() {
        var canned = Canned()
        canned.locations.append(SystemDataLocation(.part(.virtualMachines), .path("/Users/alex/.colima")))
        canned.add(.part(.hiddenItems), "/Users/alex/.colima/default", allocated: 1 * gigabyte)
        let report = canned.measurement.report
        expectAddsUp(report)
        #expect(report.segment(.virtualMachines)?.bytes == 0)
        #expect(report.segment(.virtualMachines)?.locations.isEmpty == true)
        #expect(report.segment(.hiddenItems)?.bytes == 1 * gigabyte)
    }

    // MARK: Root-only folders

    @Test("Root is offered the folders outside the home folder it may measure and the person couldn't read in full")
    func rootFolders() {
        var canned = Canned()
        canned.add(.part(.caches), "/Library/Caches", allocated: 1 * gigabyte, partial: true)
        canned.add(.part(.indexes), "/System/Volumes/Data/.Spotlight-V100", allocated: 0, refused: true)
        canned.add(.category(.otherUsers), "/Users/sam", allocated: 0, refused: true)
        // Read in full: nothing to offer.
        canned.add(.part(.logs), "/private/var/log", allocated: 1 * gigabyte)
        // The home folder is for Full Disk Access to open, not root.
        canned.add(.category(.mail), "/Users/alex/Library/Mail", allocated: 0, refused: true)
        // Folders root operations never touch, and the SIP-marked per-user folders.
        canned.add(.part(.logs), "/private/var/db/diagnostics", allocated: 1 * gigabyte, partial: true)
        canned.add(.part(.caches), "/System/Library/Caches", allocated: 1 * gigabyte, partial: true)
        canned.add(.part(.caches), "/private/var/folders", allocated: 1 * gigabyte, partial: true)
        let report = canned.measurement.report
        #expect(report.rootFolders == ["/Library/Caches", "/System/Volumes/Data/.Spotlight-V100", "/Users/sam"])
        #expect(report.refusedInHome == ["/Users/alex/Library/Mail"])
        #expect(SystemDataExplainer.rootMeasureArguments(personUID: 501, folders: report.rootFolders)
            == ["root", "measure", "--json", "--user", "501", "/Library/Caches", "/System/Volumes/Data/.Spotlight-V100", "/Users/sam"])
    }

    @Test("What root measured is taken in: more than the person read counts, less never replaces it, refusals are kept")
    func mergesRootMeasurements() throws {
        var canned = Canned()
        canned.add(.part(.caches), "/Library/Caches", allocated: 10 * gigabyte, own: 8 * gigabyte, partial: true)
        canned.add(.part(.indexes), "/System/Volumes/Data/.Spotlight-V100", allocated: 0, refused: true)
        canned.add(.part(.caches), "/private/tmp", allocated: 5 * gigabyte, partial: true)
        canned.add(.part(.indexes), "/System/Volumes/Data/.fseventsd", allocated: 0, refused: true)
        var measurement = canned.measurement
        let json = """
        [
          {"allocatedBytes": 15000000000, "items": 900, "logicalBytes": 14000000000, "partial": false, "path": "/Library/Caches"},
          {"allocatedBytes": 2000000000, "items": 40, "logicalBytes": 2000000000, "partial": true, "path": "/System/Volumes/Data/.Spotlight-V100"},
          {"allocatedBytes": 1000000000, "items": 3, "logicalBytes": 1000000000, "partial": false, "path": "/private/tmp"},
          {"path": "/System/Volumes/Data/.fseventsd", "refusal": "System Integrity Protection keeps it"},
          {"allocatedBytes": 9000000000, "items": 1, "path": "/Somewhere/Else"}
        ]
        """
        measurement.merge(try RootFolderMeasurement.decode(json))
        let caches = try #require(measurement.sizes[.path("/Library/Caches")])
        #expect(caches.allocated == 15 * gigabyte)
        #expect(caches.own == 13 * gigabyte)
        #expect(!caches.isPartial && caches.source == .administrator)
        let spotlight = try #require(measurement.sizes[.path("/System/Volumes/Data/.Spotlight-V100")])
        #expect(spotlight.allocated == 2 * gigabyte && spotlight.own == 2 * gigabyte)
        #expect(spotlight.isPartial && !spotlight.isRefused && spotlight.source == .administrator)
        // Root read less of /private/tmp than the person: the person's size stays.
        #expect(measurement.sizes[.path("/private/tmp")]?.allocated == 5 * gigabyte)
        #expect(measurement.sizes[.path("/private/tmp")]?.source == .person)
        #expect(measurement.rootRefusals == ["/System/Volumes/Data/.fseventsd": "System Integrity Protection keeps it"])
        #expect(measurement.sizes[.path("/Somewhere/Else")] == nil)

        let report = measurement.report
        expectAddsUp(report)
        #expect(report.segment(.caches)?.bytes == 13 * gigabyte + 5 * gigabyte)
        #expect(report.segment(.indexes)?.bytes == 2 * gigabyte)
        #expect(report.segment(.indexes)?.measuredByAdministrator == true)
        // What root measured, or refused, isn't offered again; what root read less of still is.
        #expect(report.rootFolders == ["/private/tmp"])
        #expect(throws: (any Error).self) { try RootFolderMeasurement.decode("Not JSON") }
    }

    // MARK: On a disk

    @Test("On a stand-in disk: each part found where it is, the categories apart, and the parts adding up")
    func onDisk() throws {
        let disk = try StandInDisk()
        defer { disk.remove() }
        try disk.file("/Applications/Example.app/Contents/MacOS/Example", bytes: 400_000)
        try disk.file("/Users/alex/Documents/report.pdf", bytes: 300_000)
        try disk.file("/Users/alex/Library/Caches/com.example/cache.db", bytes: 200_000)
        try disk.file("/Users/alex/Library/Containers/com.example.sandboxed/Data/Library/Caches/blob", bytes: 120_000)
        try disk.file("/Users/alex/Library/Containers/com.example.sandboxed/Data/Documents/settings.plist", bytes: 30_000)
        try disk.file("/Users/alex/Library/Application Support/Example/store.sqlite", bytes: 90_000)
        try disk.file("/Users/alex/Library/Application Support/MobileSync/Backup/0000/Info.plist", bytes: 70_000)
        try disk.file("/Users/alex/Library/Containers/com.apple.mail/Data/Library/Mail Downloads/attachment.zip", bytes: 60_000)
        try disk.file("/Users/alex/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw", bytes: 500_000)
        try disk.file("/Users/alex/Library/Logs/example.log", bytes: 20_000)
        try disk.file("/Users/alex/.npm/_cacache/index", bytes: 80_000)
        try disk.file("/Users/alex/.Trash/old.dmg", bytes: 150_000)
        try disk.file("/Library/Caches/com.example.shared/data", bytes: 110_000)
        try disk.file("/Library/Application Support/Example/helper", bytes: 25_000)
        try disk.file("/Library/Developer/CoreSimulator/Images/runtime.dmg", bytes: 600_000)
        try disk.file("/private/var/log/system.log", bytes: 40_000)
        try disk.file("/private/var/vm/sleepimage", bytes: 250_000)
        try disk.file("/private/var/vm/swapfile0", bytes: 100_000)
        try disk.file("/private/var/db/receipts/com.example.bom", bytes: 15_000)
        try disk.file("/System/Library/AssetsV2/com_apple_MobileAsset_Font/font.ttf", bytes: 45_000)
        try disk.file("/System/Library/AssetsV2/com_apple_MobileAsset_iOSSimulatorRuntime/runtime.dmg", bytes: 330_000)
        try disk.file("/opt/homebrew/bin/tool", bytes: 35_000)
        try disk.file("/Users/sam/Documents/theirs.txt", bytes: 10_000)

        let measurement = try #require(SystemDataExplainer.measure(
            environment: disk.environment, space: disk.space(used: 10_000_000), snapshots: .success([])))
        let report = measurement.report
        expectAddsUp(report)

        #expect(report.category(.macOS)?.locations.map(\.path).sorted()
            == ["/", "/System/Library/AssetsV2/com_apple_MobileAsset_Font"])
        #expect(report.category(.applications)?.bytes == (try disk.allocated("/Applications/Example.app/Contents/MacOS/Example")))
        #expect(report.category(.personalFiles)?.locations.map(\.path) == ["/Users/alex/Documents"])
        #expect(report.category(.iOSFiles)?.bytes == (try disk.allocated("/Users/alex/Library/Application Support/MobileSync/Backup/0000/Info.plist")))
        #expect(report.category(.trash)?.bytes == (try disk.allocated("/Users/alex/.Trash/old.dmg")))
        #expect(report.category(.otherUsers)?.locations.map(\.path) == ["/Users/sam"])

        #expect(report.segment(.caches)?.locations.map(\.path).sorted() == [
            "/Library/Caches", "/Users/alex/Library/Caches",
            "/Users/alex/Library/Containers/com.example.sandboxed/Data/Library/Caches",
        ])
        #expect(report.segment(.virtualMachines)?.bytes
            == (try disk.allocated("/Users/alex/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw")))
        #expect(report.segment(.mailDownloads)?.locations.map(\.path)
            == ["/Users/alex/Library/Containers/com.apple.mail/Data/Library/Mail Downloads"])
        #expect(report.segment(.simulatorRuntimes)?.locations.map(\.path).sorted() == [
            "/Library/Developer/CoreSimulator/Images", "/System/Library/AssetsV2/com_apple_MobileAsset_iOSSimulatorRuntime",
        ])
        #expect(report.segment(.sleepImage)?.bytes == (try disk.allocated("/private/var/vm/sleepimage")))
        #expect(report.segment(.swap)?.locations.map(\.path) == ["/System/Volumes/VM", "/private/var/vm/swapfile0"])
        #expect(report.segment(.logs)?.locations.map(\.path).sorted() == ["/Users/alex/Library/Logs", "/private/var/log"])
        #expect(report.segment(.systemDatabases)?.bytes == (try disk.allocated("/private/var/db/receipts/com.example.bom")))
        #expect(report.segment(.packages)?.locations.map(\.path) == ["/opt"])
        #expect(report.segment(.hiddenItems)?.locations.map(\.path) == ["/Users/alex/.npm"])
        #expect(report.segment(.libraryData)?.locations.map(\.path) == ["/Library/Application Support"])
        // App data is what's left of the Library: the sandboxed app's settings and Example's store.
        let appData = try disk.allocated("/Users/alex/Library/Containers/com.example.sandboxed/Data/Documents/settings.plist")
            + disk.allocated("/Users/alex/Library/Application Support/Example/store.sqlite")
        #expect(report.segment(.appData)?.bytes == appData)
        #expect(report.segment(.macOSVolumes)?.locations.map(\.path) == ["/System/Volumes/Preboot"])
        #expect(report.segment(.indexes)?.bytes == 0)
    }

    @Test("A clone of an app's file in a cache takes no space of its own, so it counts with the app")
    func realClone() throws {
        let disk = try StandInDisk()
        defer { disk.remove() }
        let app = try disk.file("/Applications/Browser.app/Contents/Frameworks/engine", bytes: 2_000_000)
        let clone = disk.disk("/private/var/folders/xx/user/X/code_sign_clone/engine")
        try FileManager.default.createDirectory(atPath: (clone as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        guard clonefile(app, clone, 0) == 0 else {
            // Not on APFS: nothing to check.
            return
        }
        let measurement = try #require(SystemDataExplainer.measure(
            environment: disk.environment, space: disk.space(used: 10_000_000), snapshots: .success([])))
        let report = measurement.report
        expectAddsUp(report)
        #expect(report.category(.applications)?.bytes == (try disk.allocated("/Applications/Browser.app/Contents/Frameworks/engine")))
        let folders = try #require(measurement.sizes[.path("/private/var/folders")])
        #expect(folders.allocated == (try disk.allocated("/private/var/folders/xx/user/X/code_sign_clone/engine")))
        #expect(folders.own == 0)
        #expect(report.segment(.caches)?.bytes == 0)
    }

    @Test("A folder the person can't read is named: a part of it only lowers the size, all of it is refused")
    func unreadableFolders() throws {
        let disk = try StandInDisk()
        defer { disk.remove() }
        try disk.file("/Library/Caches/readable/data", bytes: 50_000)
        try disk.file("/Library/Caches/closed/data", bytes: 50_000)
        try disk.file("/Users/sam/Documents/theirs.txt", bytes: 10_000)
        let closed = disk.disk("/Library/Caches/closed")
        let sam = disk.disk("/Users/sam")
        chmod(closed, 0)
        chmod(sam, 0)
        defer {
            chmod(closed, 0o755)
            chmod(sam, 0o755)
        }
        let measurement = try #require(SystemDataExplainer.measure(
            environment: disk.environment, space: disk.space(used: 10_000_000), snapshots: .success([])))
        let caches = try #require(measurement.sizes[.path("/Library/Caches")])
        #expect(caches.isPartial && !caches.isRefused)
        #expect(caches.allocated == (try disk.allocated("/Library/Caches/readable/data")))
        #expect(measurement.sizes[.path("/Users/sam")]?.isRefused == true)
        let report = measurement.report
        expectAddsUp(report)
        #expect(report.rootFolders.contains("/Library/Caches"))
        #expect(report.rootFolders.contains("/Users/sam"))
        #expect(report.category(.otherUsers)?.isPartial == true)
    }

    @Test("Measuring stops when cancelled")
    func cancels() throws {
        let disk = try StandInDisk()
        defer { disk.remove() }
        let cancellation = CancellationFlag()
        cancellation.cancel()
        #expect(SystemDataExplainer.measure(environment: disk.environment, space: disk.space(used: 1), snapshots: nil,
                                            cancellation: cancellation) == nil)
    }
}

/// A folder laid out like a startup disk, which stands in for "/": its Users/alex is the person's
/// home folder. The volumes are canned, as macOS would report them.
private struct StandInDisk {
    let root: String

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-systemdata-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try FileStatus.resolvedPath(base.path)
        try FileManager.default.createDirectory(atPath: root + "/Users/alex/Library", withIntermediateDirectories: true)
    }

    var environment: SystemDataEnvironment {
        SystemDataEnvironment(home: "/Users/alex", rootPrefix: root, volumes: StartupDisk.Volumes(
            diskName: "Macintosh HD", system: 4_000_000,
            others: [.init(mountPath: "/System/Volumes/VM", usedBytes: 1_000_000),
                     .init(mountPath: "/System/Volumes/Preboot", usedBytes: 2_000_000)]))
    }

    func space(used: UInt64) -> VolumeSpace {
        VolumeSpace(total: 100_000_000_000, free: 100_000_000_000 - used, availableIncludingPurgeable: 100_000_000_000 - used)
    }

    func disk(_ path: String) -> String { root + path }

    @discardableResult
    func file(_ path: String, bytes: Int) throws -> String {
        let url = URL(fileURLWithPath: disk(path))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: bytes).write(to: url)
        return url.path
    }

    func allocated(_ path: String) throws -> UInt64 {
        try FileStatus.of(disk(path)).allocatedSize
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: root)
    }
}
