import FileSystemKit
import Foundation
import RakerFoundation
import RakerModel
import Synchronization

/// Builds a `SizeTree` from a walk. Workers append each directory's entries under a lock,
/// so a directory's children always occupy one contiguous index range.
///
/// For a scan of the whole startup disk, the walk reads the Data volume from its mount point,
/// and the tree shows it as the root does: each top-level folder the root shows through a firmlink,
/// such as Users or Applications, sits below the root, once, and the Data volume's other folders
/// sit at their own path, in /System/Volumes/Data. The sealed system volume is one item, "macOS",
/// and each of the disk's other volumes one item at its mount point (`StartupDisk`).
public final class TreeBuilder: WalkSink {
    private let storage = Mutex(Storage())
    private let homeDirectory: String
    /// The startup disk, with its volumes measured, for a whole-disk scan; nil for a folder.
    private let disk: StartupDisk?

    /// The name the sealed system volume goes by, as one item.
    public static let systemVolumeName = "macOS"

    /// - Parameter startupDisk: For a scan of the whole startup disk, the disk with its volumes
    ///   measured (`StartupDisk.measured()`); the walk then reads its Data volume. Nil for a folder.
    public init(homeDirectory: String = NSHomeDirectory(), startupDisk: StartupDisk? = nil) {
        self.homeDirectory = homeDirectory
        self.disk = startupDisk
    }

    public func begin(rootPath: String) -> UInt32 {
        let root = disk?.root ?? rootPath
        // The walk reads what's inside the root; the root's own date comes from the root.
        let modified = Self.modified(root)
        return storage.withLock { storage in
            storage = Storage()
            storage.appendRoot(name: root, modified: modified)
            return 0
        }
    }

    public func directoryRead(token: UInt32, path: String, batch: EntryBatch, descend: [Int]) -> [UInt32] {
        if token == 0, let disk {
            return appendDiskRoot(batch, descend: descend, disk: disk)
        }
        let volumes = disk.map { volumesMounted(in: batch, at: path, on: $0) } ?? [:]
        return storage.withLock { storage in
            storage.append(batch, under: token, descend: descend, volumes: volumes)
        }
    }

    /// On the whole disk, the mount points among a folder's entries where one of the disk's own
    /// volumes is mounted, such as Recovery in /Volumes, with what each volume uses: each is that
    /// volume, as one item. The walk doesn't go into them.
    private func volumesMounted(in batch: EntryBatch, at path: String, on disk: StartupDisk) -> [Int: UInt64] {
        guard let others = disk.volumes?.others, !others.isEmpty,
              batch.flags.contains(where: { $0.contains(.mountPoint) })
        else { return [:] }
        let folder = disk.pathShown(forWalkPath: path, shownAtRoot: storage.withLock { $0.shownAtRoot })
        var volumes: [Int: UInt64] = [:]
        for index in 0 ..< batch.count where batch.flags[index].contains(.mountPoint) {
            let mount = Paths.join(folder, batch.name(at: index))
            if let volume = others.first(where: { $0.mountPath == mount }) { volumes[index] = volume.usedBytes }
        }
        return volumes
    }

    public func directoryFailed(token: UInt32, path: String, error: Int32) {
        let shown = disk.map { disk in disk.pathShown(forWalkPath: path, shownAtRoot: storage.withLock { $0.shownAtRoot }) } ?? path
        let location = UnreadableFolder.location(walkPath: path, shownPath: shown, error: error, homeDirectory: homeDirectory)
        storage.withLock { storage in
            storage.markUnreadable(token, location: location)
        }
    }

    /// Aggregates sizes and returns the finished tree. Call once, after the walk.
    public func makeTree(rootPath: String) -> SizeTree {
        storage.withLock { storage in
            let tree = storage.finish(rootPath: rootPath, rootName: disk?.volumes?.diskName)
            storage = Storage()
            return tree
        }
    }

    /// The Data volume's top level, laid out as the root shows it: the folders the root shows,
    /// then macOS and the volumes folder, and in it the Data volume's own path with its other
    /// folders and the volumes mounted beside it.
    private func appendDiskRoot(_ batch: EntryBatch, descend: [Int], disk: StartupDisk) -> [UInt32] {
        // Everything that asks the disk is done before taking the lock: workers wait on it.
        let shown = Set((0 ..< batch.count).map { batch.name(at: $0) }.filter(disk.isShownAtRoot))
        let volumes = disk.volumes ?? StartupDisk.Volumes(diskName: Paths.lastComponent(disk.root), system: nil)
        let systemAnchor = Paths.join(disk.root, "System")
        let systemModified = Self.modified(systemAnchor)
        // The folder holding the Data volume's mount point, named by its path below the root:
        // "System/Volumes". Nil when the Data volume is mounted right below the root.
        let volumesFolder = Self.parent(of: disk.dataVolume)
        let volumesName = Self.relative(volumesFolder, below: disk.root)
        let volumesModified = Self.modified(volumesFolder)
        let dataName = Paths.lastComponent(disk.dataVolume)
        let dataModified = Self.modified(disk.dataVolume)
        // Volumes mounted in a folder the walk reads are sized where it meets them; the rest,
        // such as Preboot and VM in /System/Volumes, go beside the Data volume.
        let beside = volumes.others.filter { volume in
            let inShownFolder = Self.relative(volume.mountPath, below: disk.root)
                .map { shown.contains(String($0.prefix { $0 != "/" })) } ?? false
            return !inShownFolder && !volume.mountPath.hasPrefix(disk.dataVolume + "/")
        }.map { (volume: $0, modified: Self.modified($0.mountPath)) }

        return storage.withLock { storage in
            storage.shownAtRoot = shown
            var positions = [UInt32](repeating: 0, count: batch.count)

            // Below the root: the folders it shows, macOS, and the folder of volumes, or the Data
            // volume and the other volumes themselves when there's no such folder.
            let rootStart = storage.count
            for index in 0 ..< batch.count where shown.contains(batch.name(at: index)) {
                positions[index] = storage.appendEntry(batch, index, under: 0)
            }
            if let system = volumes.system {
                let macOS = storage.appendItem(name: Self.systemVolumeName, under: 0, kind: .other, flags: .wholeVolume,
                                               bytes: system, modified: systemModified)
                storage.anchors[Int(macOS)] = systemAnchor
            }
            var holder: UInt32 = 0
            var start = rootStart
            if let volumesName {
                holder = storage.appendItem(name: volumesName, under: 0, kind: .directory, flags: [], bytes: 0,
                                            modified: volumesModified)
                storage.setChildren(of: 0, from: rootStart)
                start = storage.count
            }
            let data = storage.appendItem(name: dataName, under: holder, kind: .directory, flags: [], bytes: 0,
                                          modified: dataModified)
            for (volume, modified) in beside {
                let item = storage.appendItem(name: Paths.lastComponent(volume.mountPath), under: holder, kind: .other,
                                              flags: .wholeVolume, bytes: volume.usedBytes, modified: modified)
                if Self.parent(of: volume.mountPath) != volumesFolder { storage.anchors[Int(item)] = volume.mountPath }
            }
            storage.setChildren(of: holder, from: start)

            // In the Data volume's own path: the rest of its top level.
            let dataStart = storage.count
            for index in 0 ..< batch.count where !shown.contains(batch.name(at: index)) {
                positions[index] = storage.appendEntry(batch, index, under: data)
            }
            storage.setChildren(of: data, from: dataStart)
            return descend.map { positions[$0] }
        }
    }

    /// `path` below `root`, without the leading slash: "System/Volumes" for /System/Volumes. Nil
    /// for the root itself and for a path outside it.
    static func relative(_ path: String, below root: String) -> String? {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard path.hasPrefix(prefix), path.count > prefix.count else { return nil }
        return String(path.dropFirst(prefix.count))
    }

    /// The folder holding `path`: "/System/Volumes" for /System/Volumes/Data.
    static func parent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return slash == path.startIndex ? "/" : String(path[..<slash])
    }

    /// When the item at `path` was last modified, in seconds since 1970; 0 when it can't be read.
    private static func modified(_ path: String) -> Int64 {
        (try? FileStatus.of(path)).map { $0.modificationTime / 1_000_000_000 } ?? 0
    }
}

/// Column storage for the tree under construction.
struct Storage: ~Copyable {
    var nameBytes: [UInt8] = []
    var nameOffsets: [UInt32] = []
    var nameLengths: [UInt16] = []
    var parents: [UInt32] = []
    var childStarts: [UInt32] = []
    var childCounts: [UInt32] = []
    var kinds: [EntryKind] = []
    var flags: [EntryFlags] = []
    var logical: [UInt64] = []
    var allocated: [UInt64] = []
    var reclaimable: [UInt64] = []
    var modificationTimes: [Int64] = []
    /// File IDs of multiply-linked files already counted once.
    var linkedFileIDs: Set<UInt64> = []
    var skipped: [SkippedLocation] = []
    /// Items whose path is given rather than made from their folder's.
    var anchors: [Int: String] = [:]
    /// On the whole disk, the Data volume's top-level names the root shows too.
    var shownAtRoot: Set<String> = []

    var count: UInt32 { UInt32(kinds.count) }

    mutating func appendRoot(name: String, modified: Int64) {
        appendName(Array(name.utf8)[...])
        parents.append(.max)
        childStarts.append(0)
        childCounts.append(0)
        kinds.append(.directory)
        flags.append([])
        logical.append(0)
        allocated.append(0)
        reclaimable.append(0)
        modificationTimes.append(modified)
    }

    /// Appends a directory's entries as its children.
    /// - Parameter volumes: Mount points of the disk's own volumes among the entries, by index,
    ///   with what each volume uses: each becomes that volume, as one item.
    mutating func append(_ batch: EntryBatch, under parent: UInt32, descend: [Int], volumes: [Int: UInt64] = [:]) -> [UInt32] {
        let start = count
        childStarts[Int(parent)] = start
        childCounts[Int(parent)] = UInt32(batch.count)
        for index in 0 ..< batch.count {
            if let bytes = volumes[index] {
                appendItem(name: batch.nameUTF8(at: index), under: parent, kind: .other,
                           flags: batch.flags[index].union(.wholeVolume), bytes: bytes,
                           modified: batch.modificationTimes[index])
            } else {
                appendEntry(batch, index, under: parent)
            }
        }
        return descend.map { start + UInt32($0) }
    }

    /// Appends one entry of a batch below `parent`, and returns its index. The caller makes the
    /// parent's children one contiguous range.
    @discardableResult
    mutating func appendEntry(_ batch: EntryBatch, _ index: Int, under parent: UInt32) -> UInt32 {
        let kind = batch.kinds[index]
        var entryFlags = batch.flags[index]
        var entryLogical = batch.logicalSizes[index]
        var entryAllocated = batch.allocatedSizes[index]
        var entryReclaimable = batch.privateSizes[index]

        if kind == .directory {
            // Directory totals come from their children.
            entryLogical = 0
            entryAllocated = 0
            entryReclaimable = 0
        } else if entryFlags.contains(.multiplyLinked) {
            // Count the data once. Removing one link frees nothing while others remain,
            // so hard-linked files never add to the reclaimable lower bound.
            entryReclaimable = 0
            if !linkedFileIDs.insert(batch.fileIDs[index]).inserted {
                entryFlags.insert(.duplicateHardLink)
                entryLogical = 0
                entryAllocated = 0
            }
        }

        let position = count
        appendName(batch.nameUTF8(at: index))
        parents.append(parent)
        childStarts.append(0)
        childCounts.append(0)
        kinds.append(kind)
        flags.append(entryFlags)
        logical.append(entryLogical)
        allocated.append(entryAllocated)
        reclaimable.append(entryReclaimable)
        modificationTimes.append(batch.modificationTimes[index])
        return position
    }

    /// Appends an item the walk didn't read, such as a volume measured as one item, below `parent`.
    /// Removing a whole volume frees nothing anyone can choose, so none of it is reclaimable.
    @discardableResult
    mutating func appendItem(name: some Collection<UInt8>, under parent: UInt32, kind: EntryKind, flags itemFlags: EntryFlags,
                             bytes: UInt64, modified: Int64) -> UInt32 {
        let position = count
        appendName(ArraySlice(name))
        parents.append(parent)
        childStarts.append(0)
        childCounts.append(0)
        kinds.append(kind)
        flags.append(itemFlags)
        logical.append(kind == .directory ? 0 : bytes)
        allocated.append(kind == .directory ? 0 : bytes)
        reclaimable.append(0)
        modificationTimes.append(modified)
        return position
    }

    @discardableResult
    mutating func appendItem(name: String, under parent: UInt32, kind: EntryKind, flags itemFlags: EntryFlags,
                             bytes: UInt64, modified: Int64) -> UInt32 {
        appendItem(name: Array(name.utf8), under: parent, kind: kind, flags: itemFlags, bytes: bytes, modified: modified)
    }

    /// Makes the items from `start` to the end `folder`'s children.
    mutating func setChildren(of folder: UInt32, from start: UInt32) {
        childStarts[Int(folder)] = start
        childCounts[Int(folder)] = count - start
    }

    mutating func markUnreadable(_ token: UInt32, location: SkippedLocation) {
        flags[Int(token)].insert(.unreadable)
        skipped.append(location)
    }

    private mutating func appendName(_ bytes: ArraySlice<UInt8>) {
        nameOffsets.append(UInt32(nameBytes.count))
        nameLengths.append(UInt16(clamping: bytes.count))
        nameBytes.append(contentsOf: bytes.prefix(Int(UInt16.max)))
    }

    /// Children always get higher indices than their parent, so one reverse pass adds every
    /// node's totals into its parent.
    mutating func finish(rootPath: String, rootName: String? = nil) -> SizeTree {
        var descendants = [UInt32](repeating: 0, count: kinds.count)
        var index = kinds.count - 1
        while index > 0 {
            let parent = Int(parents[index])
            logical[parent] &+= logical[index]
            allocated[parent] &+= allocated[index]
            reclaimable[parent] &+= reclaimable[index]
            descendants[parent] &+= descendants[index] &+ 1
            index -= 1
        }
        return SizeTree(
            rootPath: rootPath,
            nameBytes: nameBytes,
            nameOffsets: nameOffsets,
            nameLengths: nameLengths,
            parents: parents,
            childStarts: childStarts,
            childCounts: childCounts,
            kinds: kinds,
            flags: flags,
            logical: logical,
            allocated: allocated,
            reclaimable: reclaimable,
            modificationTimes: modificationTimes,
            descendants: descendants,
            skipped: skipped,
            rootName: rootName,
            anchors: anchors
        )
    }
}
