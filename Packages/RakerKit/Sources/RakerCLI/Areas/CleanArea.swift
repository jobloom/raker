import ArgumentParser
import Foundation
import RakerFoundation
import SafetyPolicy
import ScanEngine

/// The commands behind the app's Clean area: caches, temporary files and logs, cleaning them,
/// every Trash and emptying one, device backups and firmware, and what's left alone: exclusions,
/// locked originals and what the safety policy allows.
enum CleanArea {
    static let commands = CommandGroup(name: "Clean", subcommands: [
        Junk.self, Clean.self, TrashCommand.self, DeviceBackupsCommand.self, Exclude.self, Exclusions.self, Check.self,
    ])
}

// MARK: - device-backups

struct DeviceBackupsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "device-backups",
        abstract: "List iPhone, iPad and iPod backups and the software Finder downloaded for them. Nothing is changed.",
        discussion: """
        Each backup with its device's name, model and system version and when it was made, from its \
        Info.plist, which needs Full Disk Access; and the .ipsw files Finder keeps to update or restore \
        a device. The total is what System Settings › General › Storage counts as iOS Files. A backup \
        may be the only copy of what was on a device: remove one in the app's Clean › Device Backups, \
        which asks first and moves it to the Trash.
        """
    )

    @Option(help: ArgumentHelp("Look in this home folder instead of yours.", valueName: "folder"))
    var home: String?

    @Flag(help: "Print JSON instead of text.")
    var json = false

    func run() throws {
        guard let listing = DeviceBackups.list(home: home.map(Text.absolute) ?? NSHomeDirectory()) else { throw ExitCode.failure }
        if json {
            try Output.printJSON(DeviceBackupsJSON(listing))
            return
        }
        print(Output.row("iOS Files, as System Settings › General › Storage counts them", size: listing.total,
                         detail: listing.isPartial ? "partly unreadable" : ""))
        switch listing.backupFolder {
        case .refused:
            print("\nmacOS kept Raker out of the backups: give the terminal Full Disk Access to list them.")
        case .link:
            print("\nFinder's backup folder is a link to another place; Raker doesn't follow it.")
        case .absent, .readable:
            if listing.backups.isEmpty { print("\nNo backups.") }
        }
        for device in listing.devices {
            let model = device.backups.first?.model.map { " (\($0))" } ?? ""
            print("\n" + Output.row(device.title + model, size: device.bytes,
                                    detail: "\(device.backups.count.formatted()) backup\(device.backups.count == 1 ? "" : "s")"))
            for backup in device.backups {
                var details = [backup.system ?? "", backup.isEncrypted == true ? "encrypted" : ""]
                if listing.isOnlyBackup(backup) {
                    details.append("only backup of this device")
                } else if listing.isNewest(backup) {
                    details.append("newest")
                }
                if backup.isArchived { details.append("archived") }
                if let problem = backup.detailsProblem { details.append(problem == .missing ? "unfinished" : "details unreadable") }
                let date = backup.details.lastBackupDate.map { "Backed up \($0.formatted(date: .abbreviated, time: .shortened))" }
                    ?? "Date unknown"
                print(Output.row("  " + date, size: backup.size.allocated, detail: details.filter { !$0.isEmpty }.joined(separator: ", ")))
                print("      " + Text.abbreviated(backup.path))
            }
        }
        if !listing.firmware.isEmpty {
            print("\nSoftware updates (Finder downloads them again when it needs them)")
            for file in listing.firmware {
                let about = [file.models.isEmpty ? nil : "for " + file.models.joined(separator: ", "),
                             file.version.map { "version \($0)" + (file.build.map { " (\($0))" } ?? "") }]
                print(Output.row("  " + file.name, size: file.size.allocated, detail: about.compactMap { $0 }.joined(separator: ", ")))
            }
        }
        if listing.otherBytes > 0 {
            print("\n" + Output.row("Other files beside them", size: listing.otherBytes, detail: ""))
        }
    }
}

/// `raker device-backups --json`. What recognizing a backup needs, never its device's serial
/// number or phone number, which Raker doesn't read.
struct DeviceBackupsJSON: Encodable {
    struct Backup: Encodable {
        let path: String
        let deviceName: String?
        let model: String?
        let productType: String?
        let systemVersion: String?
        let lastBackupDate: Date?
        let encrypted: Bool?
        let archived: Bool
        let onlyBackupOfDevice: Bool
        let newest: Bool
        let allocatedBytes: UInt64
        let partial: Bool
        /// Why its Info.plist couldn't be read: missing, unreadable or refused.
        let detailsProblem: String?
    }

    struct Firmware: Encodable {
        let path: String
        let models: [String]
        let version: String?
        let build: String?
        let allocatedBytes: UInt64
        let modified: Date
    }

    struct Folder: Encodable {
        let path: String
        let exists: Bool
        let allocatedBytes: UInt64
    }

    /// What System Settings counts as iOS Files: every block in `folders`.
    let iOSFilesBytes: UInt64
    /// Whether the backups could be read: absent, readable, refused or link.
    let backupFolder: String
    let backups: [Backup]
    let firmware: [Firmware]
    let otherBytes: UInt64
    let folders: [Folder]

    init(_ listing: DeviceBackupListing) {
        iOSFilesBytes = listing.total
        backupFolder = listing.backupFolder.rawValue
        backups = listing.backups.map { backup in
            Backup(path: backup.path, deviceName: backup.details.deviceName, model: backup.details.productName,
                   productType: backup.details.productType, systemVersion: backup.details.osVersion,
                   lastBackupDate: backup.details.lastBackupDate, encrypted: backup.isEncrypted, archived: backup.isArchived,
                   onlyBackupOfDevice: listing.isOnlyBackup(backup), newest: listing.isNewest(backup),
                   allocatedBytes: backup.size.allocated, partial: backup.isPartial, detailsProblem: backup.detailsProblem?.rawValue)
        }
        firmware = listing.firmware.map { file in
            Firmware(path: file.path, models: file.models, version: file.version, build: file.build,
                     allocatedBytes: file.size.allocated, modified: file.modified)
        }
        otherBytes = listing.otherBytes
        folders = listing.folders.map { Folder(path: $0.path, exists: $0.exists, allocatedBytes: $0.allocated) }
    }
}

// MARK: - check

struct Check: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show what the safety policy says about paths. Nothing is removed."
    )

    @Argument(help: "Paths to evaluate.")
    var paths: [String]

    func run() {
        let policy = SafetyPolicy(homeDirectory: NSHomeDirectory(), managedData: loadManagedData())
        for path in paths {
            let absolute = path.hasPrefix("/") ? path : Paths.join(FileManager.default.currentDirectoryPath, path)
            var verdict: String
            switch policy.evaluate(absolute) {
            case .allowed: verdict = "allowed (rules may target it)"
            case .selectionOnly(let reason): verdict = "only by explicit selection (\(reason.rawValue))"
            case .denied(let reason): verdict = "never removable (\(reason.rawValue))"
            }
            if let managed = policy.managedLocation(of: absolute) {
                verdict += "; app data: \(managed.title), managed by \(managed.app)"
            }
            print("\(absolute): \(verdict)")
        }
    }
}
