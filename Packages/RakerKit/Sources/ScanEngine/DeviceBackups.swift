import Darwin
import FileSystemKit
import Foundation
import RakerFoundation
import RakerModel
import SafetyPolicy

// Finder backs up an iPhone, iPad or iPod into a folder of its own in
// ~/Library/Application Support/MobileSync/Backup, named after the device's identifier, and keeps
// the software it downloads to update or restore a device in ~/Library/iTunes. System Settings ›
// General › Storage counts both as iOS Files, and so do System Data (`SystemDataExplainer`) and
// Clean › Device Backups, folder for folder, so the two always show the same total.

/// A backup of an iPhone, iPad or iPod that Finder made on this Mac.
public struct DeviceBackup: Sendable, Hashable, Identifiable {
    /// What the backup says about the device and when it was made: its Info.plist, with its
    /// Manifest.plist for what Info.plist leaves out.
    public struct Details: Sendable, Hashable, Codable {
        public var deviceName: String?
        /// The model as people know it, such as iPhone 14 Pro.
        public var productName: String?
        /// The model's identifier, such as iPhone15,2.
        public var productType: String?
        /// The device's system version when it was backed up, such as 17.1.
        public var osVersion: String?
        public var lastBackupDate: Date?
        /// The device's identifier, which every backup of the device shares: it tells one
        /// device's backups from another's. It's never shown.
        public var deviceID: String?

        public init(deviceName: String? = nil, productName: String? = nil, productType: String? = nil,
                    osVersion: String? = nil, lastBackupDate: Date? = nil, deviceID: String? = nil) {
            self.deviceName = deviceName
            self.productName = productName
            self.productType = productType
            self.osVersion = osVersion
            self.lastBackupDate = lastBackupDate
            self.deviceID = deviceID
        }
    }

    /// Why a backup's Info.plist couldn't be read.
    public enum DetailsProblem: String, Sendable, Hashable, Codable {
        /// It has none, as a backup Finder never finished.
        case missing
        /// It's there, but it isn't a property list Raker can read.
        case unreadable
        /// macOS kept Raker out of it: Full Disk Access opens it.
        case refused
    }

    /// What kind of device it is, from its model's identifier.
    public enum DeviceKind: String, Sendable, Hashable, Codable {
        case iPhone
        case iPad
        case iPod
        case unknown
    }

    /// What changes on disk whenever Finder backs a device up into its folder: the folder itself,
    /// whose own date changes as Finder adds and replaces files in it, and its Status.plist and
    /// Info.plist, which Finder writes at every backup. Each is read with `lstat` alone, so
    /// checking it again costs next to nothing.
    public struct Witness: Sendable, Hashable, Codable {
        /// A file's size and modification time, in nanoseconds since 1970.
        public struct Stamp: Sendable, Hashable, Codable {
            public var size: UInt64
            public var modificationTime: Int64

            public init(size: UInt64, modificationTime: Int64) {
                self.size = size
                self.modificationTime = modificationTime
            }
        }

        /// Status.plist's and Info.plist's stamps; nil when there's none.
        public var status: Stamp?
        public var info: Stamp?

        public init(status: Stamp?, info: Stamp?) {
            self.status = status
            self.info = info
        }
    }

    /// The backup's folder.
    public let path: String
    /// The folder's device, inode and modification time, for the finding staging it makes.
    public let identity: FileIdentity
    public let details: Details
    /// Why `details` is empty; nil when Info.plist was read.
    public let detailsProblem: DetailsProblem?
    /// Whether the backup is encrypted, as its Manifest.plist says; nil when it doesn't say.
    public let isEncrypted: Bool?
    /// A copy Finder archived: it keeps the date it archived it after the device's identifier
    /// in its folder's name, and a newer backup never replaces it.
    public let isArchived: Bool
    /// Its size on disk; `reclaimable` is what only it uses.
    public let size: SizeEstimate
    /// Part of it couldn't be read, so it may be larger.
    public let isPartial: Bool
    /// Whether Finder finished it, as its Status.plist's SnapshotState says; nil when it doesn't
    /// say. A backup Finder is still writing is never staged.
    public let isFinished: Bool?
    public let witness: Witness

    public init(path: String, identity: FileIdentity, details: Details, detailsProblem: DetailsProblem?, isEncrypted: Bool?,
                isArchived: Bool, size: SizeEstimate, isPartial: Bool, isFinished: Bool? = nil,
                witness: Witness = Witness(status: nil, info: nil)) {
        self.path = path
        self.identity = identity
        self.details = details
        self.detailsProblem = detailsProblem
        self.isEncrypted = isEncrypted
        self.isArchived = isArchived
        self.size = size
        self.isPartial = isPartial
        self.isFinished = isFinished
        self.witness = witness
    }

    public var id: String { path }

    /// The folder's name: the device's identifier, and for an archived copy the date after it.
    public var folderName: String { Paths.lastComponent(path) }

    /// The name people know the device by: its name, else its model.
    public var title: String {
        details.deviceName ?? details.productName ?? details.productType ?? "Unnamed device"
    }

    /// The model as people know it, else its identifier; nil when the backup doesn't say.
    public var model: String? { details.productName ?? details.productType }

    public var kind: DeviceKind {
        let type = details.productType ?? details.productName ?? ""
        if type.hasPrefix("iPhone") { return .iPhone }
        if type.hasPrefix("iPad") { return .iPad }
        if type.hasPrefix("iPod") { return .iPod }
        return .unknown
    }

    /// The device's system, with its version: iOS 17.1 or iPadOS 17.1; nil when the backup
    /// doesn't say.
    public var system: String? {
        guard let version = details.osVersion else { return nil }
        let major = Int(version.prefix { $0.isNumber }) ?? 0
        return "\(kind == .iPad && major >= 13 ? "iPadOS" : "iOS") \(version)"
    }

    /// What every backup of the same device shares: the device's identifier, else the folder's
    /// name without an archive's date.
    public var deviceKey: String {
        if let id = details.deviceID { return id.lowercased() }
        let name = folderName
        return (DeviceBackups.isArchivedName(name) ? String(name.dropLast(DeviceBackups.archiveSuffixLength)) : name).lowercased()
    }
}

/// Software Finder downloaded to update or restore an iPhone, iPad or iPod: an .ipsw file.
public struct DeviceFirmware: Sendable, Hashable, Identifiable {
    public let path: String
    public let identity: FileIdentity
    public let size: SizeEstimate
    /// The models it's for, from its name, such as iPhone15,2.
    public let models: [String]
    /// The system version it installs, from its name, such as 17.1.
    public let version: String?
    public let build: String?
    public let modified: Date

    public init(path: String, identity: FileIdentity, size: SizeEstimate, models: [String], version: String?, build: String?,
                modified: Date) {
        self.path = path
        self.identity = identity
        self.size = size
        self.models = models
        self.version = version
        self.build = build
        self.modified = modified
    }

    public var id: String { path }
    public var name: String { Paths.lastComponent(path) }
}

/// One device's backups, the newest first.
public struct DeviceBackupGroup: Sendable, Hashable, Identifiable {
    public let id: String
    public let backups: [DeviceBackup]

    /// The device's name, from its newest backup.
    public var title: String { backups.first?.title ?? "Unnamed device" }
    public var kind: DeviceBackup.DeviceKind { backups.first?.kind ?? .unknown }
    public var bytes: UInt64 { backups.reduce(0) { $0 &+ $1.size.allocated } }
}

/// What Finder keeps for iPhones, iPads and iPods on this Mac, as Clean › Device Backups and
/// `raker device-backups` list it.
public struct DeviceBackupListing: Sendable {
    /// Whether the folder Finder keeps backups in could be looked in.
    public enum BackupFolderState: String, Sendable, Hashable, Codable {
        /// It isn't there: Finder never backed up a device on this Mac.
        case absent
        case readable
        /// macOS kept Raker out of it: Full Disk Access opens it.
        case refused
        /// It's a link to a folder somewhere else, as when backups were moved to another disk.
        /// Raker doesn't follow it, as System Data doesn't.
        case link
    }

    /// One of the folders System Settings counts as iOS Files, measured whole.
    public struct Folder: Sendable, Hashable, Codable {
        public let path: String
        /// Every block in it, as System Data counts it.
        public let allocated: UInt64
        public let exists: Bool
        public let isPartial: Bool
        public let isRefused: Bool
    }

    /// The backups, the newest first.
    public let backups: [DeviceBackup]
    /// The .ipsw files, the largest first.
    public let firmware: [DeviceFirmware]
    /// The folders System Settings counts as iOS Files, in System Data's order.
    public let folders: [Folder]
    public let backupFolder: BackupFolderState
    public let listedAt: Date

    public init(backups: [DeviceBackup], firmware: [DeviceFirmware], folders: [Folder], backupFolder: BackupFolderState,
                listedAt: Date) {
        self.backups = backups.sorted { first, second in
            switch (first.details.lastBackupDate, second.details.lastBackupDate) {
            case let (a?, b?) where a != b: a > b
            case (_?, nil): true
            case (nil, _?): false
            default: first.path < second.path
            }
        }
        self.firmware = firmware.sorted { $0.size.allocated != $1.size.allocated ? $0.size.allocated > $1.size.allocated : $0.path < $1.path }
        self.folders = folders
        self.backupFolder = backupFolder
        self.listedAt = listedAt
    }

    /// What System Settings counts as iOS Files: every block in the folders, as System Data
    /// counts its iOS Files category.
    public var total: UInt64 { folders.reduce(0) { $0 &+ $1.allocated } }

    /// What the folders hold besides the backups and firmware listed, such as a download Finder
    /// didn't finish.
    public var otherBytes: UInt64 {
        let listed = backups.reduce(UInt64(0)) { $0 &+ $1.size.allocated } &+ firmware.reduce(UInt64(0)) { $0 &+ $1.size.allocated }
        return total > listed ? total - listed : 0
    }

    /// Part of a folder couldn't be read, so the total may be larger.
    public var isPartial: Bool { folders.contains { $0.isPartial || $0.isRefused } || backupFolder == .refused }

    /// The backups by device, the device with the newest backup first.
    public var devices: [DeviceBackupGroup] {
        var order: [String] = []
        var members: [String: [DeviceBackup]] = [:]
        for backup in backups {
            let key = backup.deviceKey
            if members[key] == nil { order.append(key) }
            members[key, default: []].append(backup)
        }
        return order.map { DeviceBackupGroup(id: $0, backups: members[$0] ?? []) }
    }

    /// Whether it's the only backup of its device on this Mac.
    public func isOnlyBackup(_ backup: DeviceBackup) -> Bool {
        backups.filter { $0.deviceKey == backup.deviceKey }.count == 1
    }

    /// Whether it's its device's newest backup on this Mac.
    public func isNewest(_ backup: DeviceBackup) -> Bool {
        backups.first { $0.deviceKey == backup.deviceKey }?.path == backup.path
    }
}

/// Lists the device backups and firmware Finder keeps (architecture §10.2), reading only, and
/// makes the findings that stage them: never chosen for anyone, always to the Trash.
public enum DeviceBackups {
    /// Where Finder keeps backups, in the home folder.
    public static let backupFolder = "Library/Application Support/MobileSync/Backup"
    /// Where Finder keeps the software it downloaded to update or restore a device, in the home
    /// folder.
    public static let firmwareFolders = [
        "Library/iTunes/iPhone Software Updates", "Library/iTunes/iPad Software Updates", "Library/iTunes/iPod Software Updates",
    ]

    /// The category's name for a backup and for an .ipsw file.
    public static let backupCategory: CategoryID = "deviceBackups.backup"
    public static let firmwareCategory: CategoryID = "deviceBackups.firmware"

    /// The folders, in the home folder: the ones System Data counts as iOS Files, in its order.
    public static func folders(home: String) -> [String] {
        ([backupFolder] + firmwareFolders).map { Paths.join(home, $0) }
    }

    /// The largest Info.plist or Manifest.plist read. An Info.plist can carry the device's apps
    /// and some of their files, so it's allowed to be large, but not without limit.
    static let propertyListLimit = 64 << 20

    // MARK: Listing

    /// Lists the backups and firmware in the home folder and measures them, and each folder
    /// System Settings counts as iOS Files, whole. Reads metadata, each backup's Info.plist and
    /// Manifest.plist, and nothing else; changes nothing. Blocks; call it off the main thread.
    /// - Returns: Nil when cancelled.
    public static func list(home: String = NSHomeDirectory(), cancellation: CancellationFlag = CancellationFlag(),
                            now: Date = Date()) -> DeviceBackupListing? {
        let folders = folders(home: home)
        var measured: [DeviceBackupListing.Folder] = []
        for folder in folders {
            guard !cancellation.isCancelled else { return nil }
            if let measurement = PathMeasurer.measure(folder, cancellation: cancellation) {
                measured.append(.init(path: folder, allocated: measurement.size.allocated, exists: true,
                                      isPartial: measurement.isPartial, isRefused: measurement.isRefused))
            } else if cancellation.isCancelled {
                return nil
            } else {
                measured.append(.init(path: folder, allocated: 0, exists: false, isPartial: false,
                                      isRefused: SystemDataExplainer.isRefused(folder)))
            }
        }
        guard let (state, backups) = listBackups(in: folders[0], cancellation: cancellation) else { return nil }
        var firmware: [DeviceFirmware] = []
        for folder in folders.dropFirst() {
            guard !cancellation.isCancelled else { return nil }
            firmware += listFirmware(in: folder)
        }
        return DeviceBackupListing(backups: backups, firmware: firmware, folders: measured, backupFolder: state, listedAt: now)
    }

    /// The backups in Finder's backup folder: each folder in it, never a link.
    static func listBackups(in folder: String, cancellation: CancellationFlag)
        -> (DeviceBackupListing.BackupFolderState, [DeviceBackup])? {
        var info = stat()
        guard lstat(folder, &info) == 0 else {
            return (errno == EPERM || errno == EACCES ? .refused : .absent, [])
        }
        switch info.st_mode & S_IFMT {
        case S_IFLNK: return (.link, [])
        case S_IFDIR: break
        default: return (.absent, [])
        }
        let names: [String]
        switch entries(of: folder) {
        case .success(let found): names = found
        case .failure(.refused): return (.refused, [])
        case .failure: return (.absent, [])
        }
        var backups: [DeviceBackup] = []
        for name in names.sorted() where !name.hasPrefix(".") {
            guard !cancellation.isCancelled else { return nil }
            let path = Paths.join(folder, name)
            guard let backup = readBackup(at: path, cancellation: cancellation) else {
                if cancellation.isCancelled { return nil }
                continue
            }
            backups.append(backup)
        }
        return (.readable, backups)
    }

    /// One backup: its details and its size. Nil for anything that isn't a folder of its own,
    /// such as a link, and when cancelled.
    static func readBackup(at path: String, cancellation: CancellationFlag = CancellationFlag()) -> DeviceBackup? {
        // What it looks like now comes first: a backup Finder writes while it's read then reads
        // as changed when it's checked again, never the other way round.
        guard let status = try? FileStatus.of(path), status.isDirectory, !status.isSymlink else { return nil }
        let witness = witness(of: path)
        guard let measurement = PathMeasurer.measure(path, cancellation: cancellation) else { return nil }
        let info = propertyList(at: Paths.join(path, "Info.plist"))
        let manifest = try? propertyList(at: Paths.join(path, "Manifest.plist")).get()
        let state = (try? propertyList(at: Paths.join(path, "Status.plist")).get())?["SnapshotState"] as? String
        let problem: DeviceBackup.DetailsProblem? = switch info {
        case .success: nil
        case .failure(.missing): .missing
        case .failure(.refused): .refused
        case .failure: .unreadable
        }
        return DeviceBackup(
            path: path, identity: status.identity, details: details(info: try? info.get(), manifest: manifest),
            detailsProblem: problem, isEncrypted: manifest?["IsEncrypted"] as? Bool,
            isArchived: isArchivedName(Paths.lastComponent(path)), size: measurement.size,
            isPartial: measurement.isPartial || measurement.isRefused,
            isFinished: state.map { $0.lowercased() == "finished" }, witness: witness)
    }

    /// The backup's witness as it is on disk now.
    static func witness(of path: String) -> DeviceBackup.Witness {
        func stamp(_ name: String) -> DeviceBackup.Witness.Stamp? {
            guard let status = try? FileStatus.of(Paths.join(path, name)), !status.isDirectory, !status.isSymlink else { return nil }
            return .init(size: status.size, modificationTime: status.modificationTime)
        }
        return DeviceBackup.Witness(status: stamp("Status.plist"), info: stamp("Info.plist"))
    }

    /// What became of a backup since it was listed.
    public enum Change: Sendable, Hashable {
        case unchanged
        /// Finder backed up into it, or something else took its place: what the person saw isn't
        /// what's there now.
        case changed
        /// It isn't there any more.
        case gone
    }

    /// Whether the backup on disk is still the one listed: the same folder, by device and inode,
    /// with the same modification time, and the same Status.plist and Info.plist, so Finder
    /// hasn't backed the device up into it since. Uses `lstat` alone: nothing is opened or parsed.
    public static func change(since folder: FileIdentity, witness listed: DeviceBackup.Witness, at path: String) -> Change {
        let status: FileStatus
        do {
            status = try FileStatus.of(path)
        } catch {
            return error.code == .ENOENT ? .gone : .changed
        }
        guard status.isDirectory, !status.isSymlink, status.device == folder.device, status.inode == folder.inode,
              status.modificationTime == folder.modificationTime
        else { return .changed }
        return witness(of: path) == listed ? .unchanged : .changed
    }

    /// Whether the backup is still the one listed (`change(since:witness:at:)`).
    public static func isUnchanged(_ backup: DeviceBackup) -> Bool {
        change(since: backup.identity, witness: backup.witness, at: backup.path) == .unchanged
    }

    /// What became of the backup a finding staged, from what the finding recorded when it was
    /// made; nil for a finding that isn't a backup's.
    public static func change(of finding: Finding) -> Change? {
        guard finding.category == backupCategory, case .file(let ref) = finding.subject,
              let witness = recordedWitness(in: finding)
        else { return nil }
        return change(since: ref.identity, witness: witness, at: ref.path)
    }

    /// The kind of evidence a backup's finding records its witness in.
    public static let witnessEvidence = "deviceBackup.witness"

    /// The cleanup's check of a staged backup right before it goes (L5): the same folder, by device
    /// and inode, with its own date and its Status.plist and Info.plist as they were when it was
    /// listed, so Finder hasn't backed the device up into it since. A finding that carries the
    /// witness but can't be read as a backup's counts as changed.
    public static let witness = ItemWitness(kind: witnessEvidence) { finding in
        switch change(of: finding) {
        case .unchanged: .holds
        case .gone: .gone
        case .changed, nil: .changed
        }
    }

    /// The witness as a finding's evidence: Status.plist's size and date, then Info.plist's, each
    /// empty when there's none.
    static func evidence(of witness: DeviceBackup.Witness) -> Evidence {
        func values(_ stamp: DeviceBackup.Witness.Stamp?) -> [String] {
            stamp.map { [String($0.size), String($0.modificationTime)] } ?? ["", ""]
        }
        return .custom(kind: witnessEvidence, values: values(witness.status) + values(witness.info))
    }

    static func recordedWitness(in finding: Finding) -> DeviceBackup.Witness? {
        for evidence in finding.evidence {
            guard case .custom(let kind, let values) = evidence, kind == witnessEvidence, values.count == 4 else { continue }
            func stamp(_ size: String, _ time: String) -> DeviceBackup.Witness.Stamp? {
                guard let size = UInt64(size), let time = Int64(time) else { return nil }
                return .init(size: size, modificationTime: time)
            }
            return DeviceBackup.Witness(status: stamp(values[0], values[1]), info: stamp(values[2], values[3]))
        }
        return nil
    }

    /// What a backup's property lists say about its device. Info.plist comes first; Manifest.plist
    /// fills in what it leaves out. Pure: reads nothing.
    public static func details(info: [String: Any]?, manifest: [String: Any]?) -> DeviceBackup.Details {
        let lockdown = manifest?["Lockdown"] as? [String: Any]
        func text(_ value: Any?) -> String? {
            guard let string = value as? String else { return nil }
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return DeviceBackup.Details(
            deviceName: text(info?["Device Name"]) ?? text(info?["Display Name"]) ?? text(lockdown?["DeviceName"]),
            productName: text(info?["Product Name"]),
            productType: text(info?["Product Type"]) ?? text(lockdown?["ProductType"]),
            osVersion: text(info?["Product Version"]) ?? text(lockdown?["ProductVersion"]),
            lastBackupDate: info?["Last Backup Date"] as? Date ?? manifest?["Date"] as? Date,
            deviceID: text(info?["Target Identifier"]) ?? text(info?["Unique Identifier"]) ?? text(lockdown?["UniqueDeviceID"]))
    }

    /// "-20231001-123456": the date Finder adds after the device's identifier when it archives a
    /// backup.
    static let archiveSuffixLength = 16

    /// Whether a backup folder's name ends with an archive's date and time, as
    /// 00008110-001A2B3C4D5E801E-20231001-123456 does.
    public static func isArchivedName(_ name: String) -> Bool {
        let characters = Array(name.utf8)
        guard characters.count > archiveSuffixLength else { return false }
        let suffix = characters.suffix(archiveSuffixLength)
        // -yyyyMMdd-HHmmss
        for (offset, byte) in suffix.enumerated() {
            let isDash = offset == 0 || offset == 9
            if isDash ? byte != 0x2D : !(byte >= 0x30 && byte <= 0x39) { return false }
        }
        return true
    }

    /// The .ipsw files directly in one of Finder's firmware folders, never through a link.
    static func listFirmware(in folder: String) -> [DeviceFirmware] {
        guard let status = try? FileStatus.of(folder), status.isDirectory, !status.isSymlink,
              case .success(let names) = entries(of: folder)
        else { return [] }
        return names.sorted().compactMap { name -> DeviceFirmware? in
            guard !name.hasPrefix("."), Paths.pathExtension(name).lowercased() == "ipsw" else { return nil }
            let path = Paths.join(folder, name)
            guard let file = try? FileStatus.of(path), !file.isDirectory, !file.isSymlink else { return nil }
            let parts = firmwareParts(ofFileNamed: name)
            return DeviceFirmware(
                path: path, identity: file.identity,
                size: SizeEstimate(logical: file.size, allocated: file.allocatedSize, reclaimable: file.allocatedSize),
                models: parts.models, version: parts.version, build: parts.build,
                modified: Date(timeIntervalSince1970: TimeInterval(file.modificationTime) / 1_000_000_000))
        }
    }

    /// The models, system version and build an .ipsw file's name gives, as in
    /// iPhone15,2_17.1_21B74_Restore.ipsw. A name that isn't laid out that way gives none.
    public static func firmwareParts(ofFileNamed name: String) -> (models: [String], version: String?, build: String?) {
        var base = name
        if Paths.pathExtension(base).lowercased() == "ipsw" { base = String(base.dropLast(5)) }
        var parts = base.split(separator: "_").map(String.init)
        if let last = parts.last, ["restore", "update", "customer"].contains(last.lowercased()) { parts.removeLast() }
        guard parts.count >= 3, let build = parts.last, isBuild(build), isVersion(parts[parts.count - 2]) else {
            return ([], nil, nil)
        }
        let prefix = parts.dropLast(2).joined(separator: "_")
        let identifiers = modelIdentifiers(in: prefix)
        let models = identifiers.isEmpty ? [prefix.replacingOccurrences(of: "_", with: " ")] : identifiers
        return (models, parts[parts.count - 2], build)
    }

    /// A build such as 21B74 or 21A5248v.
    static func isBuild(_ text: String) -> Bool {
        let characters = Array(text)
        guard let letter = characters.firstIndex(where: \.isLetter), letter > 0, letter <= 2,
              characters[letter].isUppercase, characters[..<letter].allSatisfy(\.isNumber)
        else { return false }
        let rest = characters[(letter + 1)...]
        guard let firstDigit = rest.first, firstDigit.isNumber else { return false }
        let digits = rest.prefix { $0.isNumber }
        let tail = rest.dropFirst(digits.count)
        return digits.count <= 5 && (tail.isEmpty || (tail.count == 1 && tail.first?.isLowercase == true))
    }

    /// A version such as 17.1 or 16.7.2.
    static func isVersion(_ text: String) -> Bool {
        let pieces = text.split(separator: ".", omittingEmptySubsequences: false)
        return (2 ... 3).contains(pieces.count) && pieces.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    /// The model identifiers in a name, such as iPhone15,2 and iPad13,4.
    static func modelIdentifiers(in text: String) -> [String] {
        let characters = Array(text)
        var found: [String] = []
        var index = 0
        while index < characters.count {
            var matched = false
            for family in ["iPhone", "iPad", "iPod"] {
                let letters = Array(family)
                guard index + letters.count <= characters.count, Array(characters[index ..< index + letters.count]) == letters
                else { continue }
                var end = index + letters.count
                let major = characters[end...].prefix { $0.isNumber }
                guard !major.isEmpty else { continue }
                end += major.count
                guard end < characters.count, characters[end] == "," else { continue }
                let minor = characters[(end + 1)...].prefix { $0.isNumber }
                guard !minor.isEmpty else { continue }
                end += 1 + minor.count
                found.append(String(characters[index ..< end]))
                index = end
                matched = true
                break
            }
            if !matched { index += 1 }
        }
        return found
    }

    // MARK: Findings

    /// The finding staging a backup makes. A backup may be the only copy of what was on the
    /// device, so it's for the person to review: never chosen for them, and it always goes to
    /// the Trash, where it can be put back.
    public static func finding(for backup: DeviceBackup, isOnlyBackupOfDevice: Bool, policy: SafetyPolicy,
                               cloudFiles: any CloudFileChecking) -> Finding {
        Finding(
            id: findingID(backup.path),
            subject: .file(FileRef(path: backup.path, identity: backup.identity)),
            category: backupCategory,
            safety: .review,
            size: backup.size,
            // The Tray names an item by its owner: here the device, since the folder's name is
            // only the device's identifier. The witness lets Raker tell later whether Finder
            // backed up into it since.
            evidence: [.owner(name: trayName(of: backup), bundleID: nil), evidence(of: backup.witness)],
            explanation: explanation(of: backup, isOnlyBackupOfDevice: isOnlyBackupOfDevice),
            constraints: constraints(at: backup.path, policy: policy, cloudFiles: cloudFiles),
            preselected: false)
    }

    /// The finding staging an .ipsw file makes: Finder downloads it again when it needs it, but
    /// it's still never chosen for anyone, and it goes to the Trash.
    public static func finding(for firmware: DeviceFirmware, policy: SafetyPolicy, cloudFiles: any CloudFileChecking) -> Finding {
        Finding(
            id: findingID(firmware.path),
            subject: .file(FileRef(path: firmware.path, identity: firmware.identity)),
            category: firmwareCategory,
            safety: .review,
            size: firmware.size,
            explanation: explanation(of: firmware),
            constraints: constraints(at: firmware.path, policy: policy, cloudFiles: cloudFiles),
            preselected: false)
    }

    /// The ID of the finding staging the backup or .ipsw file at `path`.
    public static func findingID(_ path: String) -> String { "deviceBackups:" + path }

    /// How the Tray names a backup: the device and the backup's date.
    public static func trayName(of backup: DeviceBackup) -> String {
        "Backup of \(backup.title)" + (backup.details.lastBackupDate.map { ", \($0.formatted(date: .abbreviated, time: .omitted))" } ?? "")
    }

    /// What the backup is and why it's worth a second look before it goes.
    public static func explanation(of backup: DeviceBackup, isOnlyBackupOfDevice: Bool) -> String {
        let about = [backup.model, backup.system].compactMap { $0 }.joined(separator: ", ")
        var sentences = ["A backup of “\(backup.title)”" + (about.isEmpty ? "" : " (\(about))") + " that Finder made"
            + (backup.details.lastBackupDate.map { " on \($0.formatted(date: .abbreviated, time: .omitted))" } ?? "") + "."]
        sentences.append("It may be the only copy of what was on the device, such as photos, messages and app data that aren't in iCloud.")
        if isOnlyBackupOfDevice { sentences.append("It's the only backup of this device on this Mac.") }
        if backup.isEncrypted == true {
            sentences.append("It's encrypted, so it also holds the device's saved passwords, Wi-Fi settings and Health data.")
        }
        if backup.isArchived { sentences.append("Finder archived it, so a newer backup never replaces it.") }
        if let problem = backup.detailsProblem {
            sentences.append(problem == .missing
                ? "It has no Info.plist, as a backup Finder didn't finish."
                : "Its Info.plist couldn't be read, so Raker can't tell more about it.")
        }
        return sentences.joined(separator: " ")
    }

    /// What the .ipsw file is.
    public static func explanation(of firmware: DeviceFirmware) -> String {
        let models = firmware.models.isEmpty ? "an iPhone, iPad or iPod" : firmware.models.formatted(.list(type: .or))
        let version = firmware.version.map { " to version \($0)" + (firmware.build.map { " (\($0))" } ?? "") } ?? ""
        return "Software Finder downloaded to update or restore \(models)\(version). Finder downloads it again when it needs it."
    }

    private static func constraints(at path: String, policy: SafetyPolicy, cloudFiles: any CloudFileChecking) -> [Constraint] {
        var constraints: [Constraint] = policy.managedLocation(of: path).map { [$0.constraint] } ?? []
        if policy.evaluate(path) == .selectionOnly(.syncedFolder) || cloudFiles.mayBeSynced(path) {
            constraints.append(.synced(provider: "cloud"))
        }
        return constraints
    }

    // MARK: Backups elsewhere in Raker

    /// Where a path is among Finder's device backups, wherever the home folder holding them is.
    public enum Location: Sendable, Hashable {
        /// Finder's MobileSync folder, or the Backup folder in it: they hold every backup.
        case backupFolders
        /// A backup: the folder Finder made for it.
        case backup(path: String)
        /// Something inside a backup. Removing it alone would break the backup.
        case insideBackup(backup: String)
    }

    /// Where `path` is among Finder's device backups; nil when it isn't one of them, in one or
    /// holding them. Compares canonical, case-folded paths, as the safety policy does.
    public static func location(of path: String) -> Location? {
        guard let key = PathCanonicalizer.comparisonKey(for: path), let canonical = PathCanonicalizer.canonicalize(path)
        else { return nil }
        let components = key.split(separator: "/")
        let original = canonical.split(separator: "/")
        guard components.count == original.count else { return nil }
        let marker: [Substring] = ["library", "application support", "mobilesync"]
        guard components.count >= marker.count,
              let start = (0 ... components.count - marker.count).first(where: { Array(components[$0 ..< $0 + marker.count]) == marker })
        else { return nil }
        let backups = start + marker.count
        if components.count == backups { return .backupFolders }
        guard components[backups] == "backup" else { return nil }
        if components.count == backups + 1 { return .backupFolders }
        let backup = "/" + original.prefix(backups + 2).joined(separator: "/")
        return components.count == backups + 2 ? .backup(path: backup) : .insideBackup(backup: backup)
    }

    /// Where `path` is among device backups: by its path (`location(of:)`), or, for backups kept
    /// elsewhere, as when Finder's backup folder links to another disk, by what's on disk. A
    /// backup's folder holds Manifest.plist and Status.plist; Raker looks at the item, the three
    /// folders above it, which reach a backed-up file's own folder, and the folders directly in
    /// it. Uses `lstat` and one folder listing; nil when none of them is a backup.
    public static func locationOnDisk(of path: String) -> Location? {
        if let found = location(of: path) { return found }
        guard let canonical = PathCanonicalizer.canonicalize(path), canonical != "/" else { return nil }
        var current = canonical
        for level in 0 ... 3 {
            if isBackupFolder(current) { return level == 0 ? .backup(path: current) : .insideBackup(backup: current) }
            let parent = (current as NSString).deletingLastPathComponent
            guard parent != current, parent != "/" else { break }
            current = parent
        }
        guard (try? FileStatus.of(canonical))?.isDirectory == true, case .success(let names) = entries(of: canonical) else {
            return nil
        }
        // A folder holding backups, such as a Backup folder moved to another disk.
        let holdsBackups = names.prefix(heldFolderLimit).contains { !$0.hasPrefix(".") && isBackupFolder(Paths.join(canonical, $0)) }
        return holdsBackups ? .backupFolders : nil
    }

    /// The most items in a folder looked at for a backup inside it.
    static let heldFolderLimit = 500

    /// Whether a folder, not a link to one, holds a backup's Manifest.plist and Status.plist.
    static func isBackupFolder(_ path: String) -> Bool {
        guard let status = try? FileStatus.of(path), status.isDirectory, !status.isSymlink else { return false }
        func isFile(_ name: String) -> Bool {
            guard let file = try? FileStatus.of(Paths.join(path, name)) else { return false }
            return !file.isDirectory && !file.isSymlink
        }
        return isFile("Manifest.plist") && isFile("Status.plist")
    }

    // MARK: Reading

    /// Why a file or folder couldn't be read.
    enum ReadProblem: Error, Sendable, Hashable {
        case missing
        case refused
        /// Not a regular file, larger than the limit, or not what was expected in it.
        case unreadable
    }

    /// The names in a folder, without "." and "..".
    static func entries(of folder: String) -> Result<[String], ReadProblem> {
        guard let directory = opendir(folder) else {
            switch errno {
            case ENOENT, ENOTDIR: return .failure(.missing)
            case EPERM, EACCES: return .failure(.refused)
            default: return .failure(.unreadable)
            }
        }
        defer { closedir(directory) }
        var names: [String] = []
        while let entry = readdir(directory) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                String(decoding: bytes.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != ".", name != ".." { names.append(name) }
        }
        return .success(names)
    }

    /// A property list's top-level dictionary, read without following a symlink.
    static func propertyList(at path: String) -> Result<[String: Any], ReadProblem> {
        switch contents(of: path, limit: propertyListLimit) {
        case .success(let data):
            guard let dictionary = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                return .failure(.unreadable)
            }
            return .success(dictionary)
        case .failure(let problem):
            return .failure(problem)
        }
    }

    /// A regular file's contents, opened without following a symlink and without waiting on a
    /// pipe; a file larger than `limit` isn't read.
    static func contents(of path: String, limit: Int) -> Result<Data, ReadProblem> {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            switch errno {
            case ENOENT, ENOTDIR: return .failure(.missing)
            case EPERM, EACCES: return .failure(.refused)
            default: return .failure(.unreadable)
            }
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0, info.st_size <= limit else {
            return .failure(.unreadable)
        }
        var data = Data(count: Int(info.st_size))
        var offset = 0
        while offset < data.count {
            let count = data.withUnsafeMutableBytes { buffer in
                read(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
            }
            if count > 0 {
                offset += count
            } else if count == 0 {
                break
            } else if errno != EINTR {
                return .failure(.unreadable)
            }
        }
        return .success(data.prefix(offset))
    }
}
