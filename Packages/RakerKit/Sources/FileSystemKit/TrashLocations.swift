import Darwin
import Foundation
import RakerFoundation
import RakerModel

/// One Trash folder: the home folder's `.Trash`, or `.Trashes/<uid>` on another mounted volume.
/// Only `TrashLocations` makes them, so emptying can only ever be pointed at a Trash.
public struct TrashLocation: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable {
        /// `~/.Trash`, where macOS puts what's trashed on the volume with the home folder.
        case home
        /// `<volume>/.Trashes/<uid>`, for what's trashed on another volume.
        case volume
    }

    public let kind: Kind
    /// The Trash folder. Raker opens it one component at a time and never through a symlink.
    public let path: String
    /// The volume's name, as Finder shows it.
    public let volumeName: String
    /// The home folder for the home Trash; the volume's mount point for the others.
    public let root: String

    public var id: String { path }

    init(kind: Kind, path: String, volumeName: String, root: String) {
        self.kind = kind
        self.path = path
        self.volumeName = volumeName
        self.root = root
    }

    /// Whether the path ends the way a Trash folder's does: `/.Trash`, or `/.Trashes/` and a user
    /// ID. Opening a Trash to empty it checks this first, so nothing else can ever be emptied.
    var isTrashFolderPath: Bool {
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        switch kind {
        case .home:
            return components.last == ".Trash"
        case .volume:
            guard components.count >= 2, let user = components.last, !user.isEmpty else { return false }
            return components[components.count - 2] == ".Trashes" && user.allSatisfy(\.isASCII) && user.allSatisfy(\.isNumber)
        }
    }
}

/// Where the Trash folders are.
public enum TrashLocations {
    /// A mounted volume whose Trash to look for.
    public struct Volume: Sendable, Hashable {
        /// Where it's mounted.
        public var path: String
        public var name: String

        public init(path: String, name: String) {
            self.path = path
            self.name = name
        }
    }

    /// The Trash folders on this Mac for the person running Raker: the home folder's, and the
    /// Trash of each other mounted local volume that can be written to, where one exists. For the
    /// app and the command line; tests pass fake folders to `locations(homeDirectory:volumes:userID:)`.
    public static func current() -> [TrashLocation] {
        // The home folder is where it really is; its `.Trash`, and everything in it, must be a
        // real folder.
        let home = (try? FileStatus.resolvedPath(NSHomeDirectory())) ?? NSHomeDirectory()
        return locations(homeDirectory: home, volumes: mountedVolumes(besides: home))
    }

    /// The home folder's Trash, always, then each volume's `.Trashes/<uid>` that exists as a real
    /// folder, found without following symlinks. A volume's `.Trashes` is usually write-only, so
    /// it's only searched, never read.
    public static func locations(homeDirectory: String, volumes: [Volume], userID: uid_t = getuid()) -> [TrashLocation] {
        var locations = [
            TrashLocation(kind: .home, path: Paths.join(homeDirectory, ".Trash"),
                          volumeName: VolumeInfo.name(containing: homeDirectory) ?? "Home", root: homeDirectory),
        ]
        for volume in volumes {
            let path = Paths.join(Paths.join(volume.path, ".Trashes"), String(userID))
            guard case .success(let folder) = FolderPath.open(path, mode: .search) else { continue }
            close(folder)
            locations.append(TrashLocation(kind: .volume, path: path, volumeName: volume.name, root: volume.path))
        }
        return locations
    }

    /// Mounted local volumes that can be written to, other than the one with the home folder,
    /// whose Trash is the home folder's. Network volumes are left out: their file IDs aren't
    /// guaranteed to stay the same, and emptying matches items by them.
    static func mountedVolumes(besides home: String) -> [Volume] {
        let keys: [URLResourceKey] = [.volumeLocalizedNameKey, .volumeNameKey, .volumeIsLocalKey, .volumeIsReadOnlyKey]
        guard let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                               options: [.skipHiddenVolumes])
        else { return [] }
        var homeInfo = stat()
        let homeDevice = stat(home, &homeInfo) == 0 ? homeInfo.st_dev : nil
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.volumeIsLocal == true, values.volumeIsReadOnly == false
            else { return nil }
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_dev != homeDevice else { return nil }
            return Volume(path: url.path, name: values.volumeLocalizedName ?? values.volumeName ?? url.lastPathComponent)
        }
    }
}

// MARK: - Listing

/// One item at the top of a Trash, as it was when the Trash was listed.
public struct TrashItem: Sendable, Hashable, Identifiable {
    public let name: String
    /// Device, inode, size and modification time when listed. Emptying removes the item only
    /// while the entry with its name still has this device and inode, and for a file this size
    /// and modification time.
    public let identity: FileIdentity
    public let kind: EntryKind
    /// For a folder, everything in it: symlinks count as themselves, a hard-linked file once, and
    /// nothing on another volume. The reclaimable part leaves out hard-linked files, which free
    /// space only when their last link goes.
    public let size: SizeEstimate
    /// Files, folders and links inside a folder; 0 for anything else.
    public let contentCount: Int
    /// False when part of a folder couldn't be read, so its size is a lower bound.
    public let isComplete: Bool

    public var id: String { name }
}

/// What one Trash held when it was listed.
public struct TrashListing: Sendable {
    public let location: TrashLocation
    /// The Trash folder's own device and inode, or nil when it didn't exist. Emptying acts on
    /// this folder only.
    public let folderIdentity: ItemIdentity?
    /// The items at the top of the Trash, largest first.
    public let items: [TrashItem]
    public let listedAt: Date

    /// Everything in the Trash.
    public var size: SizeEstimate {
        items.reduce(into: SizeEstimate.zero) { total, item in
            total.logical &+= item.size.logical
            total.allocated &+= item.size.allocated
            total.reclaimable = total.reclaimable.map { $0 &+ (item.size.reclaimable ?? 0) }
        }
    }

    /// Items at the top of the Trash and everything inside them.
    public var totalItemCount: Int {
        items.reduce(0) { $0 + 1 + $1.contentCount }
    }

    /// False when part of the Trash couldn't be read, so its size is a lower bound.
    public var isComplete: Bool {
        items.allSatisfy(\.isComplete)
    }
}

/// Why a Trash couldn't be listed.
public enum TrashListingError: Error, Equatable, Sendable {
    /// macOS keeps the Trash private: Raker needs Full Disk Access to read it.
    case accessDenied
    /// The Trash, or a folder on the way to it, is a symlink or a file.
    case notAFolder
    case ioError(Int32)
}

extension TrashLocation {
    /// Lists what's at the top of the Trash, with each item's identity and size. Everything is
    /// read through open folders: symlinks are never followed, and nothing on another volume is
    /// counted. A Trash that doesn't exist yet is empty.
    public func list(at date: Date = Date()) throws(TrashListingError) -> TrashListing {
        let folder: Int32
        switch FolderPath.open(path, mode: .read) {
        case .success(let opened):
            folder = opened
        case .failure(.missing):
            return TrashListing(location: self, folderIdentity: nil, items: [], listedAt: date)
        case .failure(.accessDenied):
            throw .accessDenied
        case .failure(.notAFolder):
            throw .notAFolder
        case .failure(.ioError(let code)):
            throw .ioError(code)
        }
        defer { close(folder) }
        var folderInfo = stat()
        guard fstat(folder, &folderInfo) == 0 else { throw .ioError(errno) }

        let reader = BulkDirectoryReader()
        var batch = EntryBatch()
        switch reader.read(directory: folder, into: &batch) {
        case 0: break
        case EPERM, EACCES: throw .accessDenied
        case let code: throw .ioError(code)
        }

        var sizer = ContentSizer(device: folderInfo.st_dev, reader: reader)
        var items: [TrashItem] = []
        for index in 0 ..< batch.count {
            let name = batch.name(at: index)
            var info = stat()
            // Gone since the folder was read: not in the listing, so never emptied.
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let kind = EntryKind(mode: info.st_mode)
            var totals = ContentSizer.Totals()
            if kind == .directory {
                sizer.measure(name, in: folder, expecting: info, into: &totals)
            } else {
                // The bulk read's private size only when it describes this very item.
                let privateSize = batch.fileIDs[index] == info.st_ino && batch.flags[index].contains(.privateSizeKnown)
                    ? batch.privateSizes[index] : nil
                sizer.add(info, privateSize: privateSize, into: &totals)
            }
            items.append(TrashItem(
                name: name,
                identity: FileIdentity(device: info.st_dev, inode: info.st_ino, size: UInt64(max(0, info.st_size)),
                                       modificationTime: Self.nanoseconds(info.st_mtimespec)),
                kind: kind,
                size: SizeEstimate(logical: totals.logical, allocated: totals.allocated, reclaimable: totals.reclaimable),
                contentCount: totals.count,
                isComplete: totals.isComplete
            ))
        }
        items.sort { ($0.size.allocated, $1.name) > ($1.size.allocated, $0.name) }
        return TrashListing(location: self, folderIdentity: ItemIdentity(device: folderInfo.st_dev, inode: folderInfo.st_ino),
                            items: items, listedAt: date)
    }

    static func nanoseconds(_ time: timespec) -> Int64 {
        Int64(time.tv_sec) * 1_000_000_000 + Int64(time.tv_nsec)
    }
}

extension EntryKind {
    init(mode: mode_t) {
        switch mode & S_IFMT {
        case S_IFREG: self = .file
        case S_IFDIR: self = .directory
        case S_IFLNK: self = .symlink
        default: self = .other
        }
    }
}

/// Adds up what folders in a Trash hold, one open folder at a time.
struct ContentSizer {
    struct Totals {
        var logical: UInt64 = 0
        var allocated: UInt64 = 0
        var reclaimable: UInt64 = 0
        var count = 0
        var isComplete = true
    }

    /// The Trash's volume: folders elsewhere are never entered.
    let device: dev_t
    let reader: BulkDirectoryReader
    /// Hard-linked files already counted, so each counts once in the whole listing.
    private var linkedFiles: Set<UInt64> = []

    init(device: dev_t, reader: BulkDirectoryReader) {
        self.device = device
        self.reader = reader
    }

    /// Adds a file, symlink or other item that isn't a folder.
    mutating func add(_ info: stat, privateSize: UInt64?, into totals: inout Totals) {
        let allocated = UInt64(max(0, info.st_blocks)) * 512
        if info.st_nlink > 1 {
            guard linkedFiles.insert(UInt64(info.st_ino)).inserted else { return }
        } else {
            totals.reclaimable &+= privateSize ?? allocated
        }
        totals.logical &+= UInt64(max(0, info.st_size))
        totals.allocated &+= allocated
    }

    /// Adds everything inside the folder `name` of `parent`, if it's still the folder `expected`
    /// and on the Trash's volume.
    mutating func measure(_ name: String, in parent: Int32, expecting expected: stat, into totals: inout Totals) {
        guard expected.st_dev == device else {
            // Another volume is mounted here; emptying leaves it too.
            totals.isComplete = false
            return
        }
        let folder = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else {
            totals.isComplete = false
            return
        }
        defer { close(folder) }
        var opened = stat()
        guard fstat(folder, &opened) == 0, opened.st_dev == expected.st_dev, opened.st_ino == expected.st_ino else {
            totals.isComplete = false
            return
        }
        var batch = EntryBatch()
        if reader.read(directory: folder, into: &batch) != 0 { totals.isComplete = false }
        var subfolders: [String] = []
        for index in 0 ..< batch.count {
            totals.count += 1
            let flags = batch.flags[index]
            if flags.contains(.attributeError) { totals.isComplete = false }
            switch batch.kinds[index] {
            case .directory:
                if flags.contains(.mountPoint) {
                    totals.isComplete = false
                } else {
                    subfolders.append(batch.name(at: index))
                }
            case .file, .symlink, .other:
                if batch.linkCounts[index] > 1 {
                    guard linkedFiles.insert(batch.fileIDs[index]).inserted else { continue }
                } else {
                    totals.reclaimable &+= batch.privateSizes[index]
                }
                totals.logical &+= batch.logicalSizes[index]
                totals.allocated &+= batch.allocatedSizes[index]
            }
        }
        for name in subfolders {
            var info = stat()
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                totals.isComplete = false
                continue
            }
            measure(name, in: folder, expecting: info, into: &totals)
        }
    }
}

// MARK: - Opening folders

/// Opens a folder from `/` one component at a time, never following a symlink: a path that
/// leads through one, or ends at one, is refused. Folders on the way are opened for search
/// only, so a volume's write-only `.Trashes` can be passed through.
enum FolderPath {
    enum Failure: Error, Equatable {
        case missing
        /// A symlink or a file where a folder should be, or a path that isn't absolute and plain.
        case notAFolder
        case accessDenied
        case ioError(Int32)
    }

    enum Mode {
        /// To look items up in it, create, rename and remove them.
        case search
        /// To list it as well.
        case read
    }

    /// - Parameter device: Creates missing folders on the way and the folder itself, readable
    ///   and writable as the umask allows, but only inside folders on this device, as moving an
    ///   item back to where it was needs. Nil creates nothing.
    static func open(_ path: String, mode: Mode, creatingMissingOn device: dev_t? = nil) -> Result<Int32, Failure> {
        let components = path.split(separator: "/").map(String.init)
        guard path.hasPrefix("/"), !components.contains("."), !components.contains("..") else {
            return .failure(.notAFolder)
        }
        var folder = Darwin.open("/", O_SEARCH | O_CLOEXEC)
        guard folder >= 0 else { return .failure(.ioError(errno)) }
        for (index, component) in components.enumerated() {
            let isLast = index == components.count - 1
            let flags = (isLast && mode == .read ? O_RDONLY | O_DIRECTORY : O_SEARCH) | O_NOFOLLOW | O_CLOEXEC
            var next = openat(folder, component, flags)
            if next < 0, errno == ENOENT, let device {
                var info = stat()
                guard fstat(folder, &info) == 0, info.st_dev == device else {
                    close(folder)
                    return .failure(.missing)
                }
                if mkdirat(folder, component, 0o777) == 0 || errno == EEXIST {
                    next = openat(folder, component, flags)
                }
            }
            let code = errno
            close(folder)
            guard next >= 0 else { return .failure(failure(for: code)) }
            folder = next
        }
        if components.isEmpty, mode == .read {
            let readable = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            close(folder)
            guard readable >= 0 else { return .failure(failure(for: errno)) }
            folder = readable
        }
        return .success(folder)
    }

    static func failure(for code: Int32) -> Failure {
        switch code {
        case ENOENT: .missing
        case ELOOP, ENOTDIR: .notAFolder
        case EACCES, EPERM: .accessDenied
        default: .ioError(code)
        }
    }
}

// MARK: - Holding a Trash open

/// A Trash folder held open while Raker empties it or puts something back from it.
///
/// Every step looks items up in this folder, whatever happens to its path meanwhile, and the
/// exclusive lock it holds keeps two Raker processes, or two tasks in one, from emptying a Trash
/// and putting something back from it at the same time. Closing it releases the lock.
public final class OpenTrashFolder {
    public enum Failure: Error, Equatable, Sendable {
        /// The Trash folder isn't there.
        case missing
        /// macOS keeps the Trash private: Raker needs Full Disk Access.
        case accessDenied
        /// The Trash, or a folder on the way to it, is a symlink or a file, or the path isn't a
        /// Trash folder's.
        case notAFolder
        /// It isn't the folder that was listed: something replaced it since.
        case changed
        /// Raker is already emptying it, or putting something back from it.
        case busy
        case ioError(Int32)
    }

    /// What removing one listed item did.
    public enum Removal: Sendable, Equatable {
        /// Gone for good: how many entries went, and the space that released.
        case removed(items: Int, bytes: UInt64)
        /// Not in the Trash any more, for example put back in Finder.
        case gone
        /// Another item has its name now, or it changed since the listing: left alone.
        case changed
        /// Stopped partway. What went before stays gone; the rest is still in the Trash.
        case failed(RemovalError, removedItems: Int, removedBytes: UInt64)
    }

    public let path: String
    let descriptor: Int32

    private init(path: String, descriptor: Int32) {
        self.path = path
        self.descriptor = descriptor
    }

    deinit {
        close(descriptor)
    }

    /// Opens and locks the Trash folder a listing was made of, if it's still that folder.
    public static func open(_ listing: TrashListing) -> Result<OpenTrashFolder, Failure> {
        guard listing.location.isTrashFolderPath else { return .failure(.notAFolder) }
        guard let identity = listing.folderIdentity else { return .failure(.missing) }
        return open(listing.location.path, mode: .read, expecting: identity)
    }

    /// Opens and locks the folder at `path`, which must be a real folder all the way down and,
    /// when `identity` is given, still that folder.
    static func open(_ path: String, mode: FolderPath.Mode, expecting identity: ItemIdentity?) -> Result<OpenTrashFolder, Failure> {
        let descriptor: Int32
        switch FolderPath.open(path, mode: mode) {
        case .success(let opened): descriptor = opened
        case .failure(.missing): return .failure(.missing)
        case .failure(.notAFolder): return .failure(.notAFolder)
        case .failure(.accessDenied): return .failure(.accessDenied)
        case .failure(.ioError(let code)): return .failure(.ioError(code))
        }
        // The descriptor is closed on every way out but the last, which hands it to the folder.
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let code = errno
            close(descriptor)
            return .failure(.ioError(code))
        }
        if let identity, info.st_dev != identity.device || info.st_ino != identity.inode {
            close(descriptor)
            return .failure(.changed)
        }
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            switch code {
            // A volume that can't lock: Raker's own steps can't be kept apart there.
            case EOPNOTSUPP, ENOTSUP:
                break
            default:
                close(descriptor)
                return .failure(code == EWOULDBLOCK ? .busy : .ioError(code))
            }
        }
        return .success(OpenTrashFolder(path: path, descriptor: descriptor))
    }

    /// Deletes one listed item for good, only while the entry with its name is still that item:
    /// the same device and inode, and for a file the same size and modification time. It's
    /// removed through this open folder, symlinks are removed and never followed, nothing on
    /// another volume is touched, and it stops at once if the item leaves the Trash meanwhile.
    public func removePermanently(_ item: TrashItem) -> Removal {
        // A name at the top of the Trash, never a path that leads elsewhere.
        guard PutBack.isValidName(item.name) else { return .failed(.invalidPath, removedItems: 0, removedBytes: 0) }
        var info = stat()
        guard fstatat(descriptor, item.name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            let code = errno
            return code == ENOENT ? .gone : .failed(code == EACCES || code == EPERM
                ? .permissionDenied(path: Paths.join(path, item.name)) : .ioError(path: Paths.join(path, item.name), code: code),
                removedItems: 0, removedBytes: 0)
        }
        guard info.st_dev == item.identity.device, info.st_ino == item.identity.inode else { return .changed }
        if info.st_mode & S_IFMT == S_IFREG,
           UInt64(max(0, info.st_size)) != item.identity.size
            || TrashLocation.nanoseconds(info.st_mtimespec) != item.identity.modificationTime {
            return .changed
        }
        let identity = ItemIdentity(device: info.st_dev, inode: info.st_ino)
        let descriptor = descriptor
        let result = SafeRemover.remove(named: item.name, in: descriptor, expecting: identity, path: Paths.join(path, item.name)) {
            var now = stat()
            return fstatat(descriptor, item.name, &now, AT_SYMLINK_NOFOLLOW) == 0
                && now.st_dev == identity.device && now.st_ino == identity.inode
        }
        switch result.error {
        case nil:
            return .removed(items: result.items, bytes: result.allocatedBytes)
        case .notFound? where result.items == 0:
            return .gone
        case .changedDuringRemoval? where result.items == 0:
            return .changed
        case let error?:
            return .failed(error, removedItems: result.items, removedBytes: result.allocatedBytes)
        }
    }
}
