import Darwin
import Foundation
import RakerModel
import SafetyPolicy
import Testing
@testable import FileSystemKit
@testable import ScanEngine
@testable import SpaceIndex

/// A folder laid out like the startup disk. Its root plays "/", and System/Volumes/Data plays the
/// Data volume. The root's Users, Applications, Library, private and Volumes are links to the Data
/// volume's own folders: like firmlinks, they make one folder reachable from two places. The
/// root's own System and usr hold files of their own, as the sealed system volume does, and the
/// Data volume has a System and a usr too, holding only what firmlinks show further down.
struct FirmlinkFixture {
    let root: String
    var data: String { root + "/System/Volumes/Data" }

    /// The Data volume's files, below the Data volume.
    static let dataFiles: [(path: String, bytes: Int)] = [
        ("Users/alex/Documents/report.pdf", 300_000),
        ("Users/alex/Library/Caches/com.example.app/cache.db", 200_000),
        ("Applications/Example.app/Contents/MacOS/Example", 150_000),
        ("Library/Logs/install.log", 50_000),
        ("private/var/log/system.log", 40_000),
        ("System/Library/Caches/com.apple.cache", 30_000),
        ("usr/local/bin/tool", 20_000),
        (".fseventsd/0000000000000001", 10_000),
    ]

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-disk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try FileStatus.resolvedPath(base.path)
        for file in Self.dataFiles {
            try write("System/Volumes/Data/" + file.path, bytes: file.bytes)
        }
        try FileManager.default.createDirectory(atPath: data + "/Volumes", withIntermediateDirectories: true)
        // The sealed system volume's own files, which a scan of the disk never reads.
        try write("System/Library/CoreServices/SystemVersion.plist", bytes: 900_000)
        try write("usr/bin/zsh", bytes: 800_000)
        for name in ["Users", "Applications", "Library", "private", "Volumes"] {
            try FileManager.default.createSymbolicLink(atPath: root + "/" + name, withDestinationPath: "System/Volumes/Data/" + name)
        }
    }

    func write(_ relative: String, bytes: Int) throws {
        let url = URL(fileURLWithPath: root + "/" + relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: bytes).write(to: url)
    }

    /// Blocks on disk for a file below the Data volume.
    func allocated(_ relative: String) throws -> UInt64 {
        try FileStatus.of(data + "/" + relative).allocatedSize
    }

    /// The disk, with volumes as macOS would report them.
    func disk(system: UInt64? = 5_000_000, others: [StartupDisk.Volume]? = nil) -> StartupDisk {
        StartupDisk(root: root, dataVolume: data, volumes: .init(
            diskName: "Test HD", system: system,
            others: others ?? [.init(mountPath: root + "/System/Volumes/Preboot", usedBytes: 2_000_000),
                               .init(mountPath: root + "/System/Volumes/VM", usedBytes: 1_000_000)]))
    }

    func remove() {
        if let enumerator = FileManager.default.enumerator(atPath: root) {
            for case let relative as String in enumerator {
                chmod(root + "/" + relative, 0o755)
            }
        }
        try? FileManager.default.removeItem(atPath: root)
    }
}

extension EntryBatch {
    /// Adds an entry the way the walker would have read it.
    mutating func add(_ name: String, kind: EntryKind, flags: EntryFlags = [], bytes: UInt64 = 0) {
        var name = name
        name.withUTF8 { utf8 in
            append(name: UnsafeRawBufferPointer(utf8), kind: kind, flags: flags, fileID: 0, linkCount: 1,
                   logicalSize: bytes, allocatedSize: bytes, privateSize: bytes, modificationTime: 0)
        }
    }
}

@Suite("Scanning the whole startup disk")
struct WholeDiskTests {
    @Test("Walks the Data volume once: each folder the root shows is below the root, once, and nothing of the system volume is read")
    func dataVolumeOnce() async throws {
        let fixture = try FirmlinkFixture()
        defer { fixture.remove() }

        let report = try await ScanEngine(homeDirectory: "/nonexistent").scan(.wholeDisk(fixture.disk()))
        let tree = report.tree

        #expect(report.completed)
        #expect(tree.rootPath == fixture.root)
        #expect(tree.rootName == "Test HD")
        let atRoot = Set(tree.children(of: tree.root).map { tree.name(of: $0) })
        #expect(atRoot == ["Users", "Applications", "Library", "private", "Volumes", "macOS", "System/Volumes"])

        // Users is counted once, where the root shows it, and not again in the Data volume's own path.
        let users = try #require(tree.index(ofPath: fixture.root + "/Users"))
        let usersFiles = try fixture.allocated("Users/alex/Documents/report.pdf")
            + fixture.allocated("Users/alex/Library/Caches/com.example.app/cache.db")
        #expect(tree.allocatedSize(of: users) == usersFiles)
        let pdf = try #require(tree.index(ofPath: fixture.root + "/Users/alex/Documents/report.pdf"))
        #expect(tree.path(of: pdf) == fixture.root + "/Users/alex/Documents/report.pdf")

        // The Data volume's other folders are at its own path: System and usr hold only what
        // firmlinks show further down, so they aren't the root's System and usr.
        let data = try #require(tree.index(ofPath: fixture.data))
        #expect(tree.name(of: data) == "Data")
        #expect(Set(tree.children(of: data).map { tree.name(of: $0) }) == ["System", "usr", ".fseventsd"])
        let cache = try #require(tree.index(ofPath: fixture.data + "/System/Library/Caches/com.apple.cache"))
        #expect(tree.path(of: cache) == fixture.data + "/System/Library/Caches/com.apple.cache")

        // Every file of the Data volume once, plus the volumes measured as one item each; none of
        // the sealed system volume's own files.
        var files: UInt64 = 0
        for file in FirmlinkFixture.dataFiles { files += try fixture.allocated(file.path) }
        #expect(tree.allocatedSize(of: tree.root) == files + 5_000_000 + 2_000_000 + 1_000_000)
        #expect(tree.index(ofPath: fixture.root + "/usr/bin/zsh") == nil)
        #expect((0 ..< tree.count).allSatisfy { tree.name(of: $0) != "SystemVersion.plist" && tree.name(of: $0) != "zsh" })

        // Kinds add up to the total, the volumes counting as other.
        let kinds = StorageKindClassifier.breakdown(of: tree, under: tree.root)
        #expect(kinds.values.reduce(0, +) == tree.allocatedSize(of: tree.root))
        #expect((kinds[.other] ?? 0) >= 8_000_000)
    }

    @Test("Shows the sealed system volume as one item, macOS, at /System, and the disk's other volumes beside the Data volume")
    func volumesAsItems() async throws {
        let fixture = try FirmlinkFixture()
        defer { fixture.remove() }

        let report = try await ScanEngine(homeDirectory: "/nonexistent").scan(.wholeDisk(fixture.disk()), tallyingKinds: true)
        let tree = report.tree

        let macOS = try #require(tree.children(of: tree.root).first { tree.name(of: $0) == "macOS" })
        #expect(tree.kind(of: macOS) == .other)
        #expect(tree.flags(of: macOS).contains(.wholeVolume))
        #expect(tree.allocatedSize(of: macOS) == 5_000_000)
        #expect(tree.size(of: macOS).reclaimable == 0)
        #expect(tree.path(of: macOS) == fixture.root + "/System")
        #expect(tree.index(ofPath: fixture.root + "/System") == macOS)
        // Nothing else is at macOS's path: the sealed volume's folders aren't in the scan.
        #expect(tree.index(ofPath: fixture.root + "/System/Library/CoreServices") == nil)

        let volumes = try #require(tree.index(ofPath: fixture.root + "/System/Volumes"))
        #expect(tree.name(of: volumes) == "System/Volumes")
        #expect(tree.path(of: volumes) == fixture.root + "/System/Volumes")
        let preboot = try #require(tree.index(ofPath: fixture.root + "/System/Volumes/Preboot"))
        #expect(tree.parent(of: preboot) == volumes)
        #expect(tree.kind(of: preboot) == .other && tree.flags(of: preboot).contains(.wholeVolume))
        #expect(tree.allocatedSize(of: preboot) == 2_000_000)
        #expect(tree.path(of: preboot) == fixture.root + "/System/Volumes/Preboot")
        #expect(tree.allocatedSize(of: try #require(tree.index(ofPath: fixture.root + "/System/Volumes/VM"))) == 1_000_000)

        // Not files: no list of files, duplicates or large files ever takes a volume.
        #expect(!tree.largestFiles(limit: 50).contains(macOS))
        #expect(!tree.largestFiles(limit: 50).contains(preboot))

        // The report keeps the volumes as measured, and the scan's progress counted them from the start.
        #expect(report.scope.startupDisk?.volumes?.system == 5_000_000)
        #expect(report.scope.startupDisk?.volumes?.bytes == 8_000_000)
    }

    @Test("Without a folder between the root and the Data volume, the Data volume and the other volumes are below the root")
    func dataVolumeBelowRoot() async throws {
        let fixture = try FirmlinkFixture()
        defer { fixture.remove() }
        let disk = StartupDisk(root: fixture.root + "/System/Volumes", dataVolume: fixture.data, volumes: .init(
            diskName: "Test HD", system: nil, others: [.init(mountPath: fixture.root + "/System/Volumes/VM", usedBytes: 1_000_000)]))

        let tree = try await ScanEngine(homeDirectory: "/nonexistent").scan(.wholeDisk(disk)).tree

        #expect(Set(tree.children(of: tree.root).map { tree.name(of: $0) }) == ["Data", "VM"])
        let vm = try #require(tree.index(ofPath: fixture.root + "/System/Volumes/VM"))
        #expect(tree.allocatedSize(of: vm) == 1_000_000)
        #expect(tree.index(ofPath: fixture.data + "/Users/alex/Documents/report.pdf") != nil)
    }

    @Test("A volume of the disk mounted in a folder the walk reads, such as Recovery in /Volumes, is that volume, as one item")
    func mountedVolume() throws {
        let fixture = try FirmlinkFixture()
        defer { fixture.remove() }
        let disk = fixture.disk(system: 1_000, others: [.init(mountPath: fixture.root + "/Volumes/Recovery", usedBytes: 700_000)])
        let builder = TreeBuilder(homeDirectory: "/nonexistent", startupDisk: disk)
        _ = builder.begin(rootPath: fixture.data)

        var top = EntryBatch()
        top.add("Volumes", kind: .directory)
        let tokens = builder.directoryRead(token: 0, path: fixture.data, batch: top, descend: [0])
        var mounted = EntryBatch()
        mounted.add("Recovery", kind: .directory, flags: .mountPoint)
        // Another disk's mount point: not this disk's space, so it stays an empty folder.
        mounted.add("Backup", kind: .directory, flags: .mountPoint)
        _ = builder.directoryRead(token: tokens[0], path: fixture.data + "/Volumes", batch: mounted, descend: [])
        let tree = builder.makeTree(rootPath: fixture.root)

        let recovery = try #require(tree.index(ofPath: fixture.root + "/Volumes/Recovery"))
        #expect(tree.kind(of: recovery) == .other)
        #expect(tree.flags(of: recovery).isSuperset(of: [.wholeVolume, .mountPoint]))
        #expect(tree.allocatedSize(of: recovery) == 700_000)
        let backup = try #require(tree.index(ofPath: fixture.root + "/Volumes/Backup"))
        #expect(tree.kind(of: backup) == .directory && tree.allocatedSize(of: backup) == 0)
        // Mounted where the walk meets it, it isn't beside the Data volume too.
        #expect(tree.index(ofPath: fixture.root + "/System/Volumes/Recovery") == nil)
        #expect(tree.allocatedSize(of: tree.root) == 700_000 + 1_000)
    }

    @Test("Names a gap where the scan shows it, by what keeps it closed")
    func gapsWhereShown() async throws {
        let fixture = try FirmlinkFixture()
        defer { fixture.remove() }
        try fixture.write("System/Volumes/Data/private/var/db/locked/secret", bytes: 1_000)
        try fixture.write("System/Volumes/Data/.Spotlight-V100/store", bytes: 1_000)
        chmod(fixture.data + "/private/var/db/locked", 0o000)
        chmod(fixture.data + "/.Spotlight-V100", 0o000)

        let report = try await ScanEngine(homeDirectory: "/nonexistent").scan(.wholeDisk(fixture.disk()))

        let skipped = Dictionary(uniqueKeysWithValues: report.skipped.map { ($0.path, $0) })
        // In a folder the root shows: at the root's path, as the tree shows it.
        let locked = try #require(skipped[fixture.root + "/private/var/db/locked"])
        #expect(locked.protection == .rootOnly)
        #expect(locked.reason == .permissionDenied(area: .rootOnly))
        // In the Data volume's own path: there.
        #expect(skipped[fixture.data + "/.Spotlight-V100"]?.protection == .rootOnly)
        #expect(report.tree.flags(of: try #require(report.tree.index(ofPath: fixture.root + "/private/var/db/locked"))).contains(.unreadable))
    }

    @Test("Names gaps: root-only by permissions, privacy-protected in the home folder and on other disks, SIP-protected elsewhere or when sealed")
    func gapNames() {
        let home = "/Users/alex"
        let open = UnreadableFolder.Details(flags: 0)

        let rootOnly = UnreadableFolder.location("/private/var/db/sudo", error: EACCES, details: open, homeDirectory: home)
        #expect(rootOnly.protection == .rootOnly && rootOnly.reason == .permissionDenied(area: .rootOnly))
        // Permissions say no in the home folder too: that's not a privacy area.
        #expect(UnreadableFolder.location(home + "/Library/Mail", error: EACCES, details: open, homeDirectory: home).protection == .rootOnly)

        let mail = UnreadableFolder.location(home + "/Library/Mail", error: EPERM, details: open, homeDirectory: home)
        #expect(mail.protection == .privacy && mail.reason == .permissionDenied(area: .mail))
        let desktop = UnreadableFolder.location(home + "/Desktop/Plans", error: EPERM, details: open, homeDirectory: home)
        #expect(desktop.protection == .privacy && desktop.reason == .permissionDenied(area: .desktop))
        let drive = UnreadableFolder.location("/Volumes/Backup/Photos", error: EPERM, details: open, homeDirectory: home)
        #expect(drive.protection == .privacy && drive.reason == .permissionDenied(area: .removableVolumes))

        // macOS refused outside the home folder and other disks: SIP, not an area to allow, so it
        // never counts against Full Disk Access.
        let spotlight = UnreadableFolder.location("/private/var/db/Spotlight", error: EPERM, details: open, homeDirectory: home)
        #expect(spotlight.protection == .systemIntegrity && spotlight.reason == .permissionDenied(area: .rootOnly))
        // Sealed even from looking at it, or flagged as needing an entitlement: SIP, in the home folder too.
        #expect(UnreadableFolder.location(home + "/Library/Biome/streams", error: EPERM, details: nil, homeDirectory: home)
            .protection == .systemIntegrity)
        #expect(UnreadableFolder.location(home + "/Library/Application Support/com.apple.TCC", error: EPERM,
                                          details: .init(flags: UInt32(UF_DATAVAULT)), homeDirectory: home).protection == .systemIntegrity)
        #expect(UnreadableFolder.location("/System/Volumes/Data/System/Library/AssetsV2/com_apple_MobileAsset_UAF_FM_GenerativeModels",
                                          error: EPERM, details: .init(flags: UInt32(SF_RESTRICTED)), homeDirectory: home)
            .protection == .systemIntegrity)

        let gone = UnreadableFolder.location(home + "/Downloads/old", error: ENOENT, details: nil, homeDirectory: home)
        #expect(gone.reason == .notFound && gone.protection == nil)
        let failing = UnreadableFolder.location(home + "/Downloads/disk", error: EIO, details: open, homeDirectory: home)
        #expect(failing.reason == .ioError(code: EIO) && failing.protection == nil)

        // Locations recorded with a reason only get the protection it implies.
        #expect(SkippedLocation(path: home + "/Library/Mail", reason: .permissionDenied(area: .mail)).protection == .privacy)
        #expect(SkippedLocation(path: "/private/var/root", reason: .permissionDenied(area: .rootOnly)).protection == .rootOnly)
    }

    @Test("What stands for macOS and the disk's volumes can never be staged: the policy refuses each path")
    func policyRefusesVolumes() {
        let policy = SafetyPolicy(homeDirectory: "/Users/alex")
        for path in ["/System", "/System/Volumes", "/System/Volumes/Data", "/System/Volumes/Preboot", "/System/Volumes/VM",
                     "/System/Volumes/Data/System/Library/Caches/com.apple.cache", "/System/Volumes/Data/.Spotlight-V100",
                     "/Volumes/Recovery"] {
            #expect(!policy.evaluate(path).permitsUserSelection, "\(path)")
        }
    }
}
