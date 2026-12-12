import Darwin
import FileSystemKit
import Foundation
import RakerModel
import SafetyPolicy
import Testing
@testable import ScanEngine

private struct LocalFiles: CloudFileChecking {
    var synced: Set<String> = []
    func status(of path: String) -> CloudStatus { synced.contains(path) ? .synced : .local }
}

private extension Finding {
    var path: String {
        if case .file(let ref) = subject { return ref.path }
        return ""
    }
}

/// A throwaway home folder with Finder's backup and firmware folders, laid out as Finder lays
/// them out. Nothing here reads or changes the real ones.
private struct BackupHome {
    let fixture: Fixture
    var home: String { fixture.path }
    var backups: String { home + "/" + DeviceBackups.backupFolder }

    init() throws {
        fixture = try Fixture()
    }

    /// A backup folder with an Info.plist, a Manifest.plist and some backed-up files in the
    /// hashed folders Finder makes.
    @discardableResult
    func backup(_ name: String, info: [String: Any]?, manifest: [String: Any]? = ["IsEncrypted": false],
                files: Int = 3, bytes: Int = 40_000) throws -> String {
        let folder = backups + "/" + name
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        if let info {
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: URL(fileURLWithPath: folder + "/Info.plist"))
        }
        if let manifest {
            try PropertyListSerialization.data(fromPropertyList: manifest, format: .binary, options: 0)
                .write(to: URL(fileURLWithPath: folder + "/Manifest.plist"))
        }
        for index in 0 ..< files {
            try fixture.file("\(DeviceBackups.backupFolder)/\(name)/a\(index)/a\(index)f00d\(index)", bytes: bytes)
        }
        return folder
    }

    func remove() {
        fixture.remove()
    }
}

/// An iPhone backup's Info.plist, with keys Raker must never keep, such as the serial number.
private var iPhoneInfo: [String: Any] {
    [
        "Device Name": "Alex’s iPhone", "Display Name": "Alex’s iPhone", "Product Name": "iPhone 14 Pro",
        "Product Type": "iPhone15,2", "Product Version": "17.1", "Build Version": "21B74",
        "Last Backup Date": Date(timeIntervalSince1970: 1_764_000_000), "Target Identifier": "00008120-000A1B2C3D4E5F60",
        "Unique Identifier": "00008120-000A1B2C3D4E5F60", "Serial Number": "FAKESERIAL01", "Phone Number": "+1 555 0100",
    ]
}

private var iPadInfo: [String: Any] {
    [
        "Device Name": "Studio iPad", "Product Type": "iPad13,4", "Product Version": "18.2",
        "Last Backup Date": Date(timeIntervalSince1970: 1_760_000_000), "Target Identifier": "00008103-001122334455667A",
    ]
}

@Suite("Device backups")
struct DeviceBackupsTests {
    @Test("A backup is listed with its device's name, model and system version and its date, from its Info.plist")
    func readsInfo() throws {
        let home = try BackupHome()
        defer { home.remove() }
        let path = try home.backup("00008120-000A1B2C3D4E5F60", info: iPhoneInfo, manifest: ["IsEncrypted": true])

        let listing = try #require(DeviceBackups.list(home: home.home))
        #expect(listing.backupFolder == .readable)
        let backup = try #require(listing.backups.first)
        #expect(listing.backups.count == 1)
        #expect(backup.path == path)
        #expect(backup.title == "Alex’s iPhone")
        #expect(backup.model == "iPhone 14 Pro")
        #expect(backup.details.productType == "iPhone15,2")
        #expect(backup.system == "iOS 17.1")
        #expect(backup.details.lastBackupDate == Date(timeIntervalSince1970: 1_764_000_000))
        #expect(backup.kind == .iPhone)
        #expect(backup.isEncrypted == true)
        #expect(!backup.isArchived && backup.detailsProblem == nil)
        #expect(backup.size.allocated >= 3 * 40_000)
        #expect(listing.isOnlyBackup(backup) && listing.isNewest(backup))
        // Only what recognizing the backup needs is kept: never the serial number or phone number.
        let kept = "\(backup.details)"
        #expect(!kept.contains("FAKESERIAL01") && !kept.contains("555"))
    }

    @Test("One device's backups go together, the newest first, and an archived copy is told apart")
    func groupsByDevice() throws {
        let home = try BackupHome()
        defer { home.remove() }
        var older = iPhoneInfo
        older["Last Backup Date"] = Date(timeIntervalSince1970: 1_750_000_000)
        older["Product Version"] = "16.6"
        try home.backup("00008120-000A1B2C3D4E5F60", info: iPhoneInfo)
        try home.backup("00008120-000A1B2C3D4E5F60-20250615-101500", info: older)
        try home.backup("00008103-001122334455667A", info: iPadInfo)
        // Finder's own files beside the backups aren't backups.
        try home.fixture.file(DeviceBackups.backupFolder + "/.DS_Store", bytes: 6_000)

        let listing = try #require(DeviceBackups.list(home: home.home))
        #expect(listing.backups.map(\.title) == ["Alex’s iPhone", "Studio iPad", "Alex’s iPhone"])
        let devices = listing.devices
        #expect(devices.map(\.title) == ["Alex’s iPhone", "Studio iPad"])
        #expect(devices.map { $0.backups.count } == [2, 1])
        let archived = try #require(listing.backups.first { $0.isArchived })
        #expect(archived.system == "iOS 16.6")
        #expect(!listing.isOnlyBackup(archived) && !listing.isNewest(archived))
        let iPad = try #require(listing.backups.first { $0.kind == .iPad })
        #expect(iPad.system == "iPadOS 18.2")
        #expect(listing.isOnlyBackup(iPad) && listing.isNewest(iPad))
        // The archived copy is its device's even without the device's identifier.
        let unnamed = DeviceBackup(path: "/x/00008120-000A1B2C3D4E5F60-20250615-101500",
                                   identity: archived.identity, details: .init(), detailsProblem: .missing,
                                   isEncrypted: nil, isArchived: true, size: archived.size, isPartial: false)
        #expect(unnamed.deviceKey == listing.backups[0].deviceKey)
    }

    @Test("A backup without its details is still listed, and says why; Manifest.plist fills in what it can")
    func missingDetails() throws {
        let home = try BackupHome()
        defer { home.remove() }
        try home.backup("unfinished", info: nil, manifest: nil)
        try home.backup("garbled", info: nil, manifest: nil)
        try Data("not a property list".utf8).write(to: URL(fileURLWithPath: home.backups + "/garbled/Info.plist"))
        try home.backup("manifest-only", info: nil, manifest: [
            "IsEncrypted": false, "Date": Date(timeIntervalSince1970: 1_740_000_000),
            "Lockdown": ["DeviceName": "Old iPod", "ProductType": "iPod9,1", "ProductVersion": "15.8", "UniqueDeviceID": "abc"],
        ])
        // A link in the backup folder is never followed.
        try FileManager.default.createSymbolicLink(atPath: home.backups + "/link", withDestinationPath: home.backups + "/garbled")

        let listing = try #require(DeviceBackups.list(home: home.home))
        #expect(Set(listing.backups.map(\.folderName)) == ["unfinished", "garbled", "manifest-only"])
        let unfinished = try #require(listing.backups.first { $0.folderName == "unfinished" })
        #expect(unfinished.detailsProblem == .missing && unfinished.title == "Unnamed device")
        #expect(DeviceBackups.explanation(of: unfinished, isOnlyBackupOfDevice: true).contains("didn't finish"))
        #expect(listing.backups.first { $0.folderName == "garbled" }?.detailsProblem == .unreadable)
        let iPod = try #require(listing.backups.first { $0.folderName == "manifest-only" })
        #expect(iPod.title == "Old iPod" && iPod.kind == .iPod && iPod.system == "iOS 15.8")
        #expect(iPod.details.lastBackupDate == Date(timeIntervalSince1970: 1_740_000_000))
    }

    @Test(".ipsw files are listed with their models, version and build, from their names")
    func firmware() throws {
        let home = try BackupHome()
        defer { home.remove() }
        try home.fixture.file("Library/iTunes/iPhone Software Updates/iPhone15,2_17.1_21B74_Restore.ipsw", bytes: 90_000)
        try home.fixture.file("Library/iTunes/iPad Software Updates/iPad13,4,iPad13,5_18.2_22C152_Restore.ipsw", bytes: 70_000)
        // Not firmware, but in the folders, so part of the total.
        try home.fixture.file("Library/iTunes/iPhone Software Updates/Download.partial", bytes: 10_000)

        let listing = try #require(DeviceBackups.list(home: home.home))
        #expect(listing.backupFolder == .absent && listing.backups.isEmpty)
        #expect(listing.firmware.map(\.name) == ["iPhone15,2_17.1_21B74_Restore.ipsw", "iPad13,4,iPad13,5_18.2_22C152_Restore.ipsw"])
        #expect(listing.firmware[0].models == ["iPhone15,2"] && listing.firmware[0].version == "17.1" && listing.firmware[0].build == "21B74")
        #expect(listing.firmware[1].models == ["iPad13,4", "iPad13,5"])
        #expect(listing.otherBytes > 0 && listing.otherBytes < 20_000)

        #expect(DeviceBackups.firmwareParts(ofFileNamed: "iPhone_4.7_P3_15.0_19A346_Restore.ipsw").models == ["iPhone 4.7 P3"])
        #expect(DeviceBackups.firmwareParts(ofFileNamed: "iPad_Pro_HFR_17.2_21C62_Restore.ipsw").version == "17.2")
        #expect(DeviceBackups.firmwareParts(ofFileNamed: "iPhone15,2_18.0_22A5282m_Restore.ipsw").build == "22A5282m")
        #expect(DeviceBackups.firmwareParts(ofFileNamed: "my firmware.ipsw").version == nil)
        #expect(DeviceBackups.firmwareParts(ofFileNamed: "a_b_c.ipsw").models.isEmpty)
    }

    @Test("Device Backups counts the folders System Data counts as iOS Files, with the same total")
    func sameAsSystemData() throws {
        let home = try BackupHome()
        defer { home.remove() }
        try home.backup("00008120-000A1B2C3D4E5F60", info: iPhoneInfo, files: 4, bytes: 50_000)
        try home.backup("00008103-001122334455667A", info: iPadInfo, files: 2, bytes: 30_000)
        try home.fixture.file("Library/iTunes/iPhone Software Updates/iPhone15,2_17.1_21B74_Restore.ipsw", bytes: 90_000)
        try home.fixture.file("Library/iTunes/iPod Software Updates/stray.tmp", bytes: 5_000)
        // Not iOS Files: beside the folders, never counted.
        try home.fixture.file("Library/Application Support/MobileSync/other.plist", bytes: 7_000)
        try home.fixture.file("Library/iTunes/iTunes Library.itl", bytes: 7_000)

        let environment = SystemDataEnvironment(home: home.home, volumes: nil)
        let iOSFiles = SystemDataExplainer.locations(in: environment, listing: { _ in [] })
            .filter { $0.owner == .category(.iOSFiles) }
        #expect(iOSFiles.map(\.place.path) == DeviceBackups.folders(home: home.home))
        let sizes = try #require(SystemDataExplainer.measure(iOSFiles, in: environment))
        let report = SystemDataMeasurement(
            environment: environment, locations: iOSFiles, sizes: sizes,
            space: VolumeSpace(total: 1_000_000_000, free: 500_000_000, availableIncludingPurgeable: 500_000_000), snapshots: nil
        ).report
        let listing = try #require(DeviceBackups.list(home: home.home))
        let systemData = try #require(report.category(.iOSFiles))
        #expect(systemData.bytes == listing.total)
        #expect(listing.total == listing.backups.reduce(0) { $0 + $1.size.allocated } + listing.firmware[0].size.allocated + listing.otherBytes)
        #expect(listing.total >= 4 * 50_000 + 2 * 30_000 + 90_000 + 5_000)
    }

    @Test("A backup folder that's a link elsewhere isn't followed, by Device Backups or System Data")
    func linkedBackupFolder() throws {
        let home = try BackupHome()
        defer { home.remove() }
        try home.fixture.file("Elsewhere/Backup/00008120-000A1B2C3D4E5F60/a0/file", bytes: 60_000)
        try FileManager.default.createDirectory(atPath: (home.backups as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: home.backups, withDestinationPath: home.home + "/Elsewhere/Backup")

        let listing = try #require(DeviceBackups.list(home: home.home))
        #expect(listing.backupFolder == .link)
        #expect(listing.backups.isEmpty && listing.total == 0)
        let environment = SystemDataEnvironment(home: home.home, volumes: nil)
        let iOSFiles = SystemDataExplainer.locations(in: environment, listing: { _ in [] }).filter { $0.owner == .category(.iOSFiles) }
        let sizes = try #require(SystemDataExplainer.measure(iOSFiles, in: environment))
        #expect(sizes.values.reduce(0) { $0 + $1.allocated } == 0)
    }

    @Test("A backup macOS keeps Raker out of is named as such")
    func refusedBackupFolder() throws {
        let home = try BackupHome()
        defer {
            chmod(home.backups, 0o755)
            home.remove()
        }
        try home.backup("00008120-000A1B2C3D4E5F60", info: iPhoneInfo)
        chmod(home.backups, 0)
        let listing = try #require(DeviceBackups.list(home: home.home))
        #expect(listing.backupFolder == .refused)
        #expect(listing.backups.isEmpty && listing.isPartial)
    }

    @Test("A backup is for review: never chosen for anyone, and it goes to the Trash, never deleted permanently")
    func findings() throws {
        let home = try BackupHome()
        defer { home.remove() }
        try home.backup("00008120-000A1B2C3D4E5F60", info: iPhoneInfo, manifest: ["IsEncrypted": true])
        try home.fixture.file("Library/iTunes/iPhone Software Updates/iPhone15,2_17.1_21B74_Restore.ipsw", bytes: 90_000)
        let listing = try #require(DeviceBackups.list(home: home.home))
        let backup = try #require(listing.backups.first)
        let policy = SafetyPolicy(homeDirectory: home.home)

        let finding = DeviceBackups.finding(for: backup, isOnlyBackupOfDevice: true, policy: policy, cloudFiles: LocalFiles())
        #expect(finding.id == "deviceBackups:" + backup.path)
        #expect(finding.path == backup.path)
        #expect(finding.safety == .review && !finding.preselected && !finding.isRuleMarkedRebuildable)
        #expect(finding.category == DeviceBackups.backupCategory)
        #expect(finding.size == backup.size)
        #expect(finding.evidence.contains(.owner(name: DeviceBackups.trayName(of: backup), bundleID: nil)))
        #expect(DeviceBackups.trayName(of: backup).hasPrefix("Backup of Alex’s iPhone, "))
        #expect(finding.explanation.contains("“Alex’s iPhone” (iPhone 14 Pro, iOS 17.1)"))
        #expect(finding.explanation.contains("It's the only backup of this device on this Mac."))
        #expect(finding.explanation.contains("encrypted"))
        #expect(finding.constraints.isEmpty)
        // The policy lets a person choose it, so the Tray may take it once they confirm.
        #expect(policy.evaluate(backup.path).permitsUserSelection)

        let firmware = DeviceBackups.finding(for: listing.firmware[0], policy: policy, cloudFiles: LocalFiles())
        #expect(firmware.safety == .review && !firmware.preselected && !firmware.isRuleMarkedRebuildable)
        #expect(firmware.category == DeviceBackups.firmwareCategory)
        #expect(firmware.explanation == "Software Finder downloaded to update or restore iPhone15,2 to version 17.1 (21B74). "
            + "Finder downloads it again when it needs it.")

        // Synced, it's marked so, and never removed here.
        let synced = DeviceBackups.finding(for: backup, isOnlyBackupOfDevice: false, policy: policy,
                                           cloudFiles: LocalFiles(synced: [backup.path]))
        #expect(synced.constraints == [.synced(provider: "cloud")])
        #expect(!synced.explanation.contains("only backup"))
    }

    @Test("A backup's witness tells, by lstat alone, when Finder backed up into it or it went away")
    func witness() throws {
        let home = try BackupHome()
        defer { home.remove() }
        let path = try home.backup("00008120-000A1B2C3D4E5F60", info: iPhoneInfo)
        try PropertyListSerialization.data(fromPropertyList: ["SnapshotState": "finished"], format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: path + "/Status.plist"))
        let backup = try #require(DeviceBackups.list(home: home.home)?.backups.first)
        #expect(backup.isFinished == true)
        #expect(backup.witness.status != nil && backup.witness.info != nil)
        #expect(DeviceBackups.isUnchanged(backup))
        let finding = DeviceBackups.finding(for: backup, isOnlyBackupOfDevice: true, policy: SafetyPolicy(homeDirectory: home.home),
                                            cloudFiles: LocalFiles())
        #expect(DeviceBackups.change(of: finding) == .unchanged)
        // Reading it changes nothing.
        _ = DeviceBackups.list(home: home.home)
        #expect(DeviceBackups.change(of: finding) == .unchanged)

        // Finder backs up into it: Status.plist is written anew.
        try PropertyListSerialization.data(fromPropertyList: ["SnapshotState": "uploading"], format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: path + "/Status.plist"), options: .atomic)
        #expect(!DeviceBackups.isUnchanged(backup))
        #expect(DeviceBackups.change(of: finding) == .changed)
        let writing = try #require(DeviceBackups.list(home: home.home)?.backups.first)
        #expect(writing.isFinished == false)

        // Gone, or something else in its place.
        try FileManager.default.moveItem(atPath: path, toPath: home.home + "/aside")
        #expect(DeviceBackups.change(of: finding) == .gone)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        #expect(DeviceBackups.change(of: finding) == .changed)
        // A finding that isn't a backup's has nothing to tell.
        #expect(DeviceBackups.change(of: Finding(id: "x", subject: finding.subject, category: "explore", safety: .review,
                                                 size: finding.size, explanation: "")) == nil)
    }

    @Test("A backup kept outside Finder's folder, as behind a link to another disk, is told by what's in it")
    func backupsByContents() throws {
        let home = try BackupHome()
        defer { home.remove() }
        let elsewhere = home.home + "/Elsewhere/Backup"
        let backup = elsewhere + "/00008120-000A1B2C3D4E5F60"
        try home.fixture.file("Elsewhere/Backup/00008120-000A1B2C3D4E5F60/ab/abcdef0123", bytes: 1_000)
        try home.fixture.file("Elsewhere/Backup/00008120-000A1B2C3D4E5F60/Manifest.plist", bytes: 100)
        try home.fixture.file("Elsewhere/Backup/00008120-000A1B2C3D4E5F60/Status.plist", bytes: 100)
        try home.fixture.file("Elsewhere/Notes/plan.txt", bytes: 100)
        #expect(DeviceBackups.location(of: backup) == nil)
        #expect(DeviceBackups.locationOnDisk(of: backup) == .backup(path: backup))
        #expect(DeviceBackups.locationOnDisk(of: backup + "/ab/abcdef0123") == .insideBackup(backup: backup))
        #expect(DeviceBackups.locationOnDisk(of: backup + "/ab") == .insideBackup(backup: backup))
        #expect(DeviceBackups.locationOnDisk(of: elsewhere) == .backupFolders)
        #expect(DeviceBackups.locationOnDisk(of: home.home + "/Elsewhere/Notes") == nil)
        #expect(DeviceBackups.locationOnDisk(of: home.home + "/Elsewhere/Notes/plan.txt") == nil)
        // Finder's own folder is told by its path, without reading anything.
        #expect(DeviceBackups.locationOnDisk(of: home.backups + "/0000") == .backup(path: home.backups + "/0000"))
    }

    @Test("Paths in and around backups are told apart wherever the home folder is, however they're spelled")
    func locations() {
        let backups = "/Users/alex/Library/Application Support/MobileSync/Backup"
        #expect(DeviceBackups.location(of: "/Users/alex/Library/Application Support/MobileSync") == .backupFolders)
        #expect(DeviceBackups.location(of: backups) == .backupFolders)
        #expect(DeviceBackups.location(of: backups + "/0000") == .backup(path: backups + "/0000"))
        #expect(DeviceBackups.location(of: backups + "/0000/ab/abcdef") == .insideBackup(backup: backups + "/0000"))
        #expect(DeviceBackups.location(of: "/Users/alex/library/APPLICATION SUPPORT/mobilesync/backup/0000/Info.plist")
            == .insideBackup(backup: "/Users/alex/library/APPLICATION SUPPORT/mobilesync/backup/0000"))
        #expect(DeviceBackups.location(of: "/Volumes/Old Mac/Users/sam/Library/Application Support/MobileSync/Backup/1111")
            == .backup(path: "/Volumes/Old Mac/Users/sam/Library/Application Support/MobileSync/Backup/1111"))
        #expect(DeviceBackups.location(of: backups + "/../Backup/0000") == .backup(path: backups + "/0000"))
        #expect(DeviceBackups.location(of: "/Users/alex/Library/Application Support/MobileSync/Other") == nil)
        #expect(DeviceBackups.location(of: "/Users/alex/Library/Application Support") == nil)
        #expect(DeviceBackups.location(of: "/Users/alex/Library/iTunes/iPhone Software Updates/x.ipsw") == nil)
        #expect(DeviceBackups.location(of: "relative/Library/Application Support/MobileSync") == nil)
    }

    @Test("Archived backups are told by the date after the device's identifier")
    func archivedNames() {
        #expect(DeviceBackups.isArchivedName("00008120-000A1B2C3D4E5F60-20250615-101500"))
        #expect(DeviceBackups.isArchivedName("a1b2c3d4e5f60718293a4b5c6d7e8f9012345678-20231001-123456"))
        #expect(!DeviceBackups.isArchivedName("00008120-000A1B2C3D4E5F60"))
        #expect(!DeviceBackups.isArchivedName("a1b2c3d4e5f60718293a4b5c6d7e8f9012345678"))
        #expect(!DeviceBackups.isArchivedName("-20250615-101500"))
        #expect(!DeviceBackups.isArchivedName("x-2025061a-101500"))
    }
}
