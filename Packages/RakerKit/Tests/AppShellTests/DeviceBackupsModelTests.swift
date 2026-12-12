import CleanEngine
import Darwin
import FileSystemKit
import Foundation
import Persistence
import RakerModel
import ScanEngine
import Testing

@testable import AppShell

private struct TimedOut: Error {}

/// Settings kept in memory, never in the Mac's preferences.
private final class MemoryPreferences: PreferenceStore {
    private var values: [String: Any] = [:]
    func object(forKey defaultName: String) -> Any? { values[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
}

/// Moves items into a folder that stands in for the Trash: nothing here reaches the real one.
private struct FolderTrash: TrashService {
    let folder: String

    func moveToTrash(_ path: String) throws -> String {
        let destination = folder + "/" + UUID().uuidString + "-" + (path as NSString).lastPathComponent
        try FileManager.default.moveItem(atPath: path, toPath: destination)
        return destination
    }
}

private struct NoApps: AppDirectory {
    func installedApp(bundleID: String) -> InstalledApp? { nil }
    func isRunning(bundleID: String) -> Bool { false }
}

private struct LocalFiles: CloudFileChecking {
    func status(of path: String) -> CloudStatus { .local }
}

/// A throwaway home folder with a fixture iPhone backup in Finder's backup folder and an .ipsw
/// file in its firmware folder, and a folder standing in for the Trash. The app model's Device
/// Backups is pointed at it, so nothing here reads or changes a real backup or the real Trash.
@MainActor
private struct BackupWorkspace {
    let root: String
    let app: AppModel
    let database: AppDatabase
    let model: DeviceBackupsModel

    var home: String { root + "/home" }
    var trash: String { root + "/Trash" }
    var backups: String { home + "/" + DeviceBackups.backupFolder }
    var backup: String { backups + "/00008120-000A1B2C3D4E5F60" }
    var firmware: String { home + "/Library/iTunes/iPhone Software Updates/iPhone15,2_17.1_21B74_Restore.ipsw" }

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-backups-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try FileStatus.resolvedPath(base.path)
        try FileManager.default.createDirectory(atPath: root + "/Trash", withIntermediateDirectories: true)
        database = try AppDatabase.inMemory()
        app = AppModel(database: database, cloudFiles: LocalFiles(), preferences: MemoryPreferences())
        let home = root + "/home"
        // Made before anything asks for the app's Device Backups, so the app uses this one.
        model = app.featureModel { DeviceBackupsModel(home: home) }
        #expect(app.deviceBackups === model)
        try writeInfo(date: Date(timeIntervalSince1970: 1_764_000_000))
        try file(backup + "/Manifest.plist", bytes: 2_000)
        for index in 0 ..< 3 {
            try file(backup + "/a\(index)/a\(index)cafe", bytes: 30_000)
        }
        try file(firmware, bytes: 80_000)
    }

    func writeInfo(date: Date) throws {
        let info: [String: Any] = [
            "Device Name": "Alex’s iPhone", "Product Name": "iPhone 14 Pro", "Product Type": "iPhone15,2",
            "Product Version": "17.1", "Last Backup Date": date, "Target Identifier": "00008120-000A1B2C3D4E5F60",
        ]
        try FileManager.default.createDirectory(atPath: backup, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: backup + "/Info.plist"))
    }

    /// Writes Status.plist as Finder does at a backup, all at once.
    func writeStatus(_ state: String) throws {
        try PropertyListSerialization.data(fromPropertyList: ["SnapshotState": state, "Date": Date()], format: .binary, options: 0)
            .write(to: URL(fileURLWithPath: backup + "/Status.plist"), options: .atomic)
    }

    func file(_ path: String, bytes: Int) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: bytes).write(to: URL(fileURLWithPath: path))
    }

    func listedBackup() throws -> DeviceBackup {
        try #require(model.listing?.backups.first)
    }

    func listedFirmware() throws -> DeviceFirmware {
        try #require(model.listing?.firmware.first)
    }

    /// The executor the app would use for the Tray, with the stand-in Trash and the witness checks
    /// the areas declare, as cleaning the Tray has them.
    func executor(witnesses: [ItemWitness] = Sidebar.witnesses) -> CleanupExecutor {
        CleanupExecutor(homeDirectory: home, trash: FolderTrash(folder: trash), apps: NoApps(), journal: database.journal,
                        volumePath: root, cloudFiles: LocalFiles(), witnesses: witnesses)
    }

    func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: root)
    }
}

@Suite("Device Backups in the app", .serialized)
@MainActor
struct DeviceBackupsModelTests {
    @Test("A backup goes in the Tray only after the person answers a question that names the device and the date")
    func asksFirst() async throws {
        let workspace = try BackupWorkspace()
        defer { workspace.remove() }
        let app = workspace.app
        await app.refreshDeviceBackups()
        let backup = try workspace.listedBackup()
        #expect(backup.title == "Alex’s iPhone")
        #expect(workspace.model.listing?.total ?? 0 >= 3 * 30_000 + 80_000)
        // Listing chooses nothing.
        #expect(app.tray.isEmpty)
        #expect(app.stagingRefusal(for: backup) == nil)

        app.askToStage(backup)
        let question = try #require(workspace.model.question)
        #expect(question.title == "Add the backup of “Alex’s iPhone” to the Tray?")
        #expect(question.message.contains("from an iPhone 14 Pro on iOS 17.1"))
        #expect(question.message.contains("It may be the only copy of what was on the device"))
        #expect(question.message.contains("It's the only backup of this device on this Mac."))
        #expect(question.message.contains("moves it to the Trash, where you can put it back"))
        // Asking stages nothing.
        #expect(app.tray.isEmpty)

        app.stageAskedBackup(question)
        #expect(workspace.model.question == nil)
        let item = try #require(app.tray.items.first)
        #expect(app.tray.count == 1 && item.source == .deviceBackups)
        #expect(item.finding.path == workspace.backup)
        #expect(item.finding.safety == .review && !item.finding.preselected)
        #expect(item.finding.displayName.hasPrefix("Backup of Alex’s iPhone, "))
        // Trash only, even with permanent deletion of rebuildable items turned on.
        app.permanentlyDeleteRebuildable = true
        #expect(app.destination(of: item.finding) == .trash)
        #expect(app.permanentDeletionNotice == nil)
        #expect(app.trayPlan(permanentDeletionConfirmed: true).items.map(\.destination) == [.trash])
        // Asking again about a backup already in the Tray asks nothing.
        app.askToStage(backup)
        #expect(workspace.model.question == nil)
        app.unstageItems(at: backup.path)
        #expect(app.tray.isEmpty)
    }

    @Test("Cancel stages nothing, closing only hides the question, and each question is answered once")
    func answeredOnce() async throws {
        let workspace = try BackupWorkspace()
        defer { workspace.remove() }
        let app = workspace.app
        await app.refreshDeviceBackups()
        let backup = try workspace.listedBackup()
        app.askToStage(backup)
        let refused = try #require(workspace.model.question)
        workspace.model.cancelQuestion()
        #expect(workspace.model.question == nil)
        // A yes after the no counts for nothing.
        app.stageAskedBackup(refused)
        #expect(app.tray.isEmpty)

        // Closing the dialog stages nothing, and its own yes, still on its way, still counts.
        app.askToStage(backup)
        let asked = try #require(workspace.model.question)
        #expect(asked.id != refused.id)
        workspace.model.isAsking = false
        #expect(workspace.model.question == nil && app.tray.isEmpty)
        app.stageAskedBackup(asked)
        #expect(app.tray.count == 1)
        // Answered once: taken out again, the same yes doesn't put it back.
        app.unstageItems(at: backup.path)
        app.stageAskedBackup(asked)
        #expect(app.tray.isEmpty)
    }

    @Test("A backup Finder backed up into since it was listed isn't staged, and is listed again")
    func changedSinceListed() async throws {
        let workspace = try BackupWorkspace()
        defer { workspace.remove() }
        let app = workspace.app
        await app.refreshDeviceBackups()
        let backup = try workspace.listedBackup()
        app.askToStage(backup)
        try workspace.writeInfo(date: Date(timeIntervalSince1970: 1_765_000_000))
        app.stageAskedBackup(try #require(workspace.model.question))
        #expect(app.tray.isEmpty)
        #expect(workspace.model.notice?.contains("changed since Raker listed it") == true)
        let deadline = ContinuousClock.now + .seconds(30)
        while try workspace.listedBackup().details.lastBackupDate != Date(timeIntervalSince1970: 1_765_000_000) {
            guard ContinuousClock.now < deadline else { throw TimedOut() }
            try await Task.sleep(for: .milliseconds(20))
        }
        // As it is now, it can be asked about and staged.
        app.askToStage(try workspace.listedBackup())
        app.stageAskedBackup(try #require(workspace.model.question))
        #expect(app.tray.count == 1)
    }

    @Test("A staged backup Finder backs up into, or that goes away, leaves the Tray, and the screen says so")
    func reconciled() async throws {
        let workspace = try BackupWorkspace()
        defer {
            workspace.model.watch?.cancel()
            workspace.remove()
        }
        let app = workspace.app
        try workspace.writeStatus("finished")
        await app.refreshDeviceBackups()
        app.askToStage(try workspace.listedBackup())
        app.stageAskedBackup(try #require(workspace.model.question))
        #expect(app.tray.count == 1)
        // While it's in the Tray, it's watched.
        #expect(workspace.model.watch != nil)
        #expect(app.reconcileStagedBackups().isEmpty && app.tray.count == 1)

        try workspace.writeStatus("uploading")
        let left = app.reconcileStagedBackups()
        #expect(left.count == 1 && left[0].hasPrefix("Backup of Alex’s iPhone"))
        #expect(app.tray.isEmpty)
        #expect(workspace.model.notice?.contains("changed since you added it to the Tray") == true)

        // Listing again takes out what went away too.
        try workspace.writeStatus("finished")
        await app.refreshDeviceBackups()
        app.askToStage(try workspace.listedBackup())
        app.stageAskedBackup(try #require(workspace.model.question))
        #expect(app.tray.count == 1)
        try FileManager.default.moveItem(atPath: workspace.backup, toPath: workspace.root + "/aside")
        await app.refreshDeviceBackups()
        #expect(app.tray.isEmpty)
    }

    @Test("A backup Finder is still writing can't go in the Tray")
    func stillBeingWritten() async throws {
        let workspace = try BackupWorkspace()
        defer { workspace.remove() }
        let app = workspace.app
        try workspace.writeStatus("uploading")
        await app.refreshDeviceBackups()
        let backup = try workspace.listedBackup()
        #expect(backup.isFinished == false)
        app.askToStage(backup)
        #expect(workspace.model.question == nil && app.tray.isEmpty)
        #expect(workspace.model.notice?.contains("still backing up") == true)
    }

    @Test("A backup the person locked or excluded stays, and leaves the Tray if it was there")
    func keptByTheirRules() async throws {
        let workspace = try BackupWorkspace()
        defer { workspace.remove() }
        let app = workspace.app
        await app.refreshDeviceBackups()
        let backup = try workspace.listedBackup()
        app.askToStage(backup)
        app.stageAskedBackup(try #require(workspace.model.question))
        #expect(app.tray.count == 1)
        app.addUserRule(.lockOriginal, for: backup.path)
        #expect(app.tray.isEmpty)
        #expect(app.stagingRefusal(for: backup) != nil)
        app.askToStage(backup)
        #expect(workspace.model.question == nil)
    }

    @Test("An .ipsw file stages without a question, never twice, and comes out whichever list staged it")
    func firmware() async throws {
        let workspace = try BackupWorkspace()
        defer { workspace.remove() }
        let app = workspace.app
        await app.refreshDeviceBackups()
        let firmware = try workspace.listedFirmware()
        #expect(firmware.models == ["iPhone15,2"])
        app.toggleFirmware(firmware)
        let item = try #require(app.tray.items.first)
        #expect(item.source == .deviceBackups && item.finding.path == firmware.path)
        #expect(item.finding.safety == .review && !item.finding.preselected)
        #expect(app.isInTray(path: firmware.path))
        app.toggleFirmware(firmware)
        #expect(app.tray.isEmpty)

        // As Caches & Temporary Files would stage it, under its rule's ID.
        let status = try FileStatus.of(firmware.path)
        let ruleFinding = Finding(
            id: "rule:apple.deviceUpdates:" + firmware.path, subject: .file(FileRef(path: firmware.path, identity: status.identity)),
            category: "downloads.updates", safety: .regenerable, size: firmware.size, evidence: [.rule(id: "apple.deviceUpdates")],
            explanation: "Software the Finder downloaded.", preselected: true)
        app.updateTray { $0.stage(TrayItem(finding: ruleFinding, source: .cleanup)) }
        #expect(app.isInTray(path: firmware.path))
        app.toggleFirmware(firmware)
        #expect(app.tray.isEmpty)
    }

    @Test("Largest Items never stages a backup, the folders holding backups, or anything in a backup")
    func notFromLargestItems() async throws {
        let workspace = try BackupWorkspace()
        defer { workspace.remove() }
        let app = workspace.app
        func finding(_ path: String) throws -> Finding {
            Finding(id: "largest:" + path, subject: .file(FileRef(path: path, identity: try FileStatus.of(path).identity)),
                    category: "explore", safety: .review, size: SizeEstimate(logical: 1, allocated: 1, reclaimable: 1),
                    explanation: "You chose it in Largest Items.")
        }
        let mobileSync = (workspace.backups as NSString).deletingLastPathComponent
        for path in [mobileSync, workspace.backups, workspace.backup, workspace.backup + "/a0/a0cafe", workspace.backup + "/Info.plist"] {
            let candidate = try finding(path)
            #expect(app.mayStage(candidate), "the safety policy alone would let it go")
            #expect(!app.canStageFromExplorer(candidate), "\(path)")
        }
        #expect(app.canStageFromExplorer(try finding(workspace.firmware)))

        // A backup kept elsewhere, as behind a link to another disk, is told by what's in it.
        let elsewhere = workspace.root + "/Volumes/Old Drive/Backup/00008120-000A1B2C3D4E5F60"
        for name in ["Manifest.plist", "Status.plist", "ab/abcdef0123"] {
            try workspace.file(elsewhere + "/" + name, bytes: 1_000)
        }
        for path in [elsewhere, elsewhere + "/ab/abcdef0123", (elsewhere as NSString).deletingLastPathComponent] {
            #expect(!app.canStageFromExplorer(try finding(path)), "\(path)")
        }
    }

    @Test("Cleaning a staged backup moves it whole to the Trash, journaled, and Put Back restores it")
    func cleanAndPutBack() async throws {
        let workspace = try BackupWorkspace()
        defer { workspace.remove() }
        let app = workspace.app
        await app.refreshDeviceBackups()
        let backup = try workspace.listedBackup()
        app.askToStage(backup)
        app.stageAskedBackup(try #require(workspace.model.question))
        app.toggleFirmware(try workspace.listedFirmware())
        #expect(app.tray.count == 2)

        // The plan the Tray makes, with permanent deletion confirmed: still nothing but the Trash.
        app.permanentlyDeleteRebuildable = true
        let plan = app.trayPlan(permanentDeletionConfirmed: true)
        #expect(plan.items.map(\.destination) == [.trash, .trash])
        let receipt = await workspace.executor().execute(plan)
        #expect(receipt.items.count == 2)
        for item in receipt.items {
            guard case .movedToTrash(let trashPath) = item.outcome else {
                Issue.record("\(item.path) wasn't moved to the Trash: \(item.outcome)")
                continue
            }
            #expect(trashPath.hasPrefix(workspace.trash + "/"))
            #expect(item.isRestorable)
        }
        #expect(!workspace.exists(workspace.backup) && !workspace.exists(workspace.firmware))
        let trashed = try FileManager.default.contentsOfDirectory(atPath: workspace.trash)
        #expect(trashed.count == 2)
        // The whole backup went, as one item, with what's inside it.
        let movedBackup = try #require(trashed.first { $0.hasSuffix("00008120-000A1B2C3D4E5F60") })
        #expect(workspace.exists(workspace.trash + "/" + movedBackup + "/a2/a2cafe"))
        let saved = try #require(try workspace.database.journal.receipt(id: receipt.id))
        #expect(saved.items.map(\.path) == [workspace.backup, workspace.firmware])

        // The areas are told, as `cleanTray` tells them: Device Backups lists again.
        let cleaned = CleanedItems(receipt, stagedFrom: [.deviceBackups])
        for area in Sidebar.areas { area.cleaned(app, cleaned) }
        let deadline = ContinuousClock.now + .seconds(30)
        while workspace.model.listing?.backups.isEmpty == false {
            guard ContinuousClock.now < deadline else { throw TimedOut() }
            try await Task.sleep(for: .milliseconds(20))
        }

        let outcomes = Restorer(journal: workspace.database.journal).restoreAll(in: saved)
        #expect(outcomes.values.allSatisfy { $0 == .restored })
        #expect(workspace.exists(workspace.backup + "/Info.plist") && workspace.exists(workspace.backup + "/a1/a1cafe"))
        #expect(workspace.exists(workspace.firmware))
    }

    @Test("A backup replaced after it was staged is skipped as changed, never removed")
    func replacedAfterStaging() async throws {
        let workspace = try BackupWorkspace()
        defer { workspace.remove() }
        let app = workspace.app
        await app.refreshDeviceBackups()
        app.askToStage(try workspace.listedBackup())
        app.stageAskedBackup(try #require(workspace.model.question))
        // Another folder takes the backup's place, as when it's restored from elsewhere.
        try FileManager.default.moveItem(atPath: workspace.backup, toPath: workspace.root + "/kept-aside")
        try workspace.writeInfo(date: Date(timeIntervalSince1970: 1_764_000_000))
        let receipt = await workspace.executor().execute(app.trayPlan(permanentDeletionConfirmed: false))
        #expect(receipt.items.first?.outcome == .skipped(.changedSinceScan))
        #expect(workspace.exists(workspace.backup + "/Info.plist"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: workspace.trash).isEmpty)
    }

    @Test("A staged backup Finder backed up into, even keeping the folder's date, stays where it is when the Tray is cleaned")
    func backedUpIntoBeforeCleaning() async throws {
        let workspace = try BackupWorkspace()
        defer { workspace.remove() }
        let app = workspace.app
        try workspace.writeStatus("finished")
        await app.refreshDeviceBackups()
        app.askToStage(try workspace.listedBackup())
        app.stageAskedBackup(try #require(workspace.model.question))
        #expect(app.tray.count == 1)
        let staged = try #require(app.tray.items.first?.finding)
        #expect(staged.witnessKinds == [DeviceBackups.witnessEvidence])

        // Finder backs up into the same folder: a new Status.plist, and here the folder's own date
        // is put back as it was, so only the witness tells.
        var folder = stat()
        #expect(lstat(workspace.backup, &folder) == 0)
        try await Task.sleep(for: .milliseconds(20))
        try workspace.writeStatus("finished")
        var times = [folder.st_atimespec, folder.st_mtimespec]
        #expect(utimensat(AT_FDCWD, workspace.backup, &times, AT_SYMLINK_NOFOLLOW) == 0)
        guard case .file(let ref) = staged.subject else { Issue.record("not a file"); return }
        let now = try FileStatus.of(workspace.backup)
        #expect(now.device == ref.identity.device && now.inode == ref.identity.inode
            && now.modificationTime == ref.identity.modificationTime)

        let plan = app.trayPlan(permanentDeletionConfirmed: false)
        let receipt = await workspace.executor().execute(plan)
        #expect(receipt.items.map(\.outcome) == [.skipped(.changedSinceScan)])
        #expect(workspace.exists(workspace.backup + "/Info.plist"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: workspace.trash).isEmpty)
    }

    @Test("A backup's witness no cleanup knows how to check keeps it where it is")
    func witnessWithoutCheck() async throws {
        let workspace = try BackupWorkspace()
        defer { workspace.remove() }
        let app = workspace.app
        await app.refreshDeviceBackups()
        app.askToStage(try workspace.listedBackup())
        app.stageAskedBackup(try #require(workspace.model.question))
        let receipt = await workspace.executor(witnesses: []).execute(app.trayPlan(permanentDeletionConfirmed: false))
        #expect(receipt.items.map(\.outcome) == [.skipped(.changedSinceScan)])
        #expect(workspace.exists(workspace.backup + "/Info.plist"))
        #expect(Sidebar.witnesses.contains { $0.kind == DeviceBackups.witnessEvidence })
    }

    @Test("Without access to the backups, Device Backups says so")
    func refused() async throws {
        let workspace = try BackupWorkspace()
        defer {
            chmod(workspace.backups, 0o755)
            workspace.remove()
        }
        chmod(workspace.backups, 0)
        let app = workspace.app
        await app.refreshDeviceBackups()
        #expect(workspace.model.listing?.backupFolder == .refused)
        #expect(workspace.model.listing?.backups.isEmpty == true)
    }
}
