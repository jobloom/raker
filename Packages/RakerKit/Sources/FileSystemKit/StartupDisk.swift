import Darwin
import Foundation
import RakerFoundation

/// The startup disk as macOS lays it out: a sealed, read-only system volume mounted at "/", and a
/// Data volume at /System/Volumes/Data that holds everything else. Firmlinks join the two, so
/// /Users, /Applications, /Library, /private and the root's other folders are the Data volume's
/// own, reached from both places. The disk's APFS container also holds volumes macOS keeps for
/// itself, such as Preboot, Recovery, VM (swap) and Update.
///
/// A scan of the whole disk walks the Data volume once, from its mount point, and shows each of
/// its folders where the root shows it, so a firmlinked folder is counted once. The sealed system
/// volume and the other volumes aren't walked: each is one item, sized from what macOS reports.
public struct StartupDisk: Sendable, Hashable {
    /// Where the system volume is mounted: "/".
    public var root: String
    /// Where the Data volume is mounted: /System/Volumes/Data.
    public var dataVolume: String
    /// The disk's name and what its volumes use, as macOS reported them when the scan started; nil
    /// until then, so a scan reads them fresh. Tests give their own.
    public var volumes: Volumes?

    /// The disk's name, and what its volumes other than the Data volume use.
    public struct Volumes: Sendable, Hashable {
        /// The name Finder shows, such as "Macintosh HD".
        public var diskName: String
        /// Bytes the sealed system volume uses: macOS itself. Nil when macOS doesn't say.
        public var system: UInt64?
        /// The container's other volumes, apart from the system and Data volumes.
        public var others: [Volume]

        public init(diskName: String, system: UInt64?, others: [Volume] = []) {
            self.diskName = diskName
            self.system = system
            self.others = others
        }

        /// Every byte the volumes use that the walk doesn't read.
        public var bytes: UInt64 {
            others.reduce(system ?? 0) { $0 &+ $1.usedBytes }
        }
    }

    /// A volume of the disk's container, measured as one item at its mount point.
    public struct Volume: Sendable, Hashable {
        /// Where it's mounted, such as /System/Volumes/Preboot.
        public var mountPath: String
        public var usedBytes: UInt64

        public init(mountPath: String, usedBytes: UInt64) {
            self.mountPath = mountPath
            self.usedBytes = usedBytes
        }
    }

    public init(root: String, dataVolume: String, volumes: Volumes? = nil) {
        self.root = root
        self.dataVolume = dataVolume
        self.volumes = volumes
    }

    /// This Mac's startup disk; nil when no Data volume is mounted beside the system volume, as
    /// on a Mac that started up from an older macOS.
    public static func current() -> StartupDisk? {
        let disk = StartupDisk(root: "/", dataVolume: "/System/Volumes/Data")
        guard let data = Mount.of(disk.dataVolume), data.path == disk.dataVolume, data.isAPFS,
              let system = Mount.of(disk.root), system.path == disk.root, system.container == data.container
        else { return nil }
        return disk
    }

    /// The disk's name and what each of its volumes uses, read from macOS now. Nothing on the
    /// volumes is opened or listed: only the volumes themselves are asked.
    public func measuredVolumes() -> Volumes {
        let name = VolumeInfo.name(containing: root).flatMap { $0.isEmpty ? nil : $0 } ?? "Macintosh HD"
        guard let container = Mount.of(root)?.container else {
            return Volumes(diskName: name, system: Self.spaceUsed(onVolumeAt: root))
        }
        let others = Mount.all()
            .filter { $0.isAPFS && $0.container == container && $0.path != root && $0.path != dataVolume }
            .compactMap { mount in Self.spaceUsed(onVolumeAt: mount.path).map { Volume(mountPath: mount.path, usedBytes: $0) } }
            .sorted { $0.mountPath < $1.mountPath }
        return Volumes(diskName: name, system: Self.spaceUsed(onVolumeAt: root), others: others)
    }

    /// The same disk with its volumes measured, unless they already are.
    public func measured() -> StartupDisk {
        guard volumes == nil else { return self }
        var disk = self
        disk.volumes = measuredVolumes()
        return disk
    }

    /// Whether the Data volume's top-level item `name` is at the root too, as a firmlink makes the
    /// Data volume's Users folder /Users: the same item, by device and file ID, at both paths. A
    /// folder of the same name that isn't the same one, such as /usr, which only holds firmlinks
    /// further down, doesn't count.
    public func isShownAtRoot(_ name: String) -> Bool {
        guard !name.isEmpty, !name.contains("/") else { return false }
        var atRoot = stat()
        var inData = stat()
        guard stat(Paths.join(root, name), &atRoot) == 0, stat(Paths.join(dataVolume, name), &inData) == 0 else {
            return false
        }
        return atRoot.st_dev == inData.st_dev && atRoot.st_ino == inData.st_ino
    }

    /// The path a scan of the disk shows an item of the walk at: below the root when the root
    /// shows its top-level folder (`shownAtRoot`), otherwise its own path on the Data volume.
    /// - Parameter walkPath: The path the walk read it at, on the Data volume.
    public func pathShown(forWalkPath walkPath: String, shownAtRoot: Set<String>) -> String {
        let prefix = dataVolume.hasSuffix("/") ? dataVolume : dataVolume + "/"
        guard walkPath.hasPrefix(prefix) else { return walkPath }
        let rest = walkPath.dropFirst(prefix.count)
        let first = rest.prefix { $0 != "/" }
        return shownAtRoot.contains(String(first)) ? Paths.join(root, String(rest)) : walkPath
    }

    /// Bytes the volume mounted at `path` uses, from `getattrlist`'s `ATTR_VOL_SPACEUSED`: one
    /// APFS volume's share of its container, as `df` shows it. Nil when the volume doesn't say.
    public static func spaceUsed(onVolumeAt path: String) -> UInt64? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_SPACEUSED)
        var buffer = [UInt8](repeating: 0, count: 64)
        let result = buffer.withUnsafeMutableBytes { bytes in
            getattrlist(path, &request, bytes.baseAddress, bytes.count, 0)
        }
        guard result == 0 else { return nil }
        // A 32-bit length, then the attribute: an off_t.
        let used = buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: MemoryLayout<UInt32>.size, as: Int64.self) }
        return used >= 0 ? UInt64(used) : nil
    }
}

/// A mounted file system, as `statfs` describes it.
struct Mount: Sendable, Hashable {
    /// Where it's mounted.
    let path: String
    /// The device it's mounted from, such as /dev/disk3s5.
    let device: String
    let type: String

    var isAPFS: Bool { type == "apfs" }

    /// The APFS container the volume belongs to, as the start of its device's name: disk3 for
    /// /dev/disk3s5 and for the sealed system volume's snapshot, /dev/disk3s1s1. Nil for a device
    /// named otherwise.
    var container: String? {
        let name = device.hasPrefix("/dev/") ? device.dropFirst("/dev/".count) : Substring(device)
        guard name.hasPrefix("disk") else { return nil }
        let digits = name.dropFirst("disk".count).prefix { $0.isNumber }
        return digits.isEmpty ? nil : "disk" + digits
    }

    /// The mount that holds `path`.
    static func of(_ path: String) -> Mount? {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return nil }
        return Mount(info)
    }

    /// Every mounted file system, as the kernel last knew them, without waiting on any of them.
    static func all() -> [Mount] {
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&mounts, MNT_NOWAIT)
        guard count > 0, let mounts else { return [] }
        return (0 ..< Int(count)).map { Mount(mounts[$0]) }
    }

    init(path: String, device: String, type: String) {
        self.path = path
        self.device = device
        self.type = type
    }

    private init(_ info: statfs) {
        var info = info
        path = withUnsafeBytes(of: &info.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        device = withUnsafeBytes(of: &info.f_mntfromname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        type = withUnsafeBytes(of: &info.f_fstypename) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }
}
