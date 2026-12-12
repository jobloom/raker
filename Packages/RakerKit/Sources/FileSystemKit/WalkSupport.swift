import Darwin
import Foundation
import RakerModel
import Synchronization

/// Receives what the walker reads. Called concurrently from worker threads.
public protocol WalkSink: AnyObject, Sendable {
    /// Called once before the walk starts. Returns the token for the root directory.
    func begin(rootPath: String) -> UInt32

    /// Called after directory `token` has been read.
    /// - Parameter descend: Indices of the subdirectories the walker will read next.
    /// - Returns: One token per index in `descend`, in the same order.
    func directoryRead(token: UInt32, path: String, batch: EntryBatch, descend: [Int]) -> [UInt32]

    /// Called when directory `token` couldn't be opened or read completely.
    func directoryFailed(token: UInt32, path: String, error: Int32)
}

/// Names a folder the walk couldn't read as a gap, by what keeps it closed:
///
/// - **Root-only:** its permissions keep this user out (`EACCES`), as for the folders of macOS's
///   own accounts and of other people. An administrator can read it.
/// - **SIP-protected:** macOS refused (`EPERM`) and the folder is sealed off even from looking at
///   it, or carries the flags that ask for an entitlement (`UF_DATAVAULT`, `SF_RESTRICTED`), or it's
///   outside the home folder and other disks, where privacy protection doesn't reach.
/// - **Privacy-protected:** macOS refused a folder in the home folder or on another disk, which
///   Full Disk Access or the area's switch in System Settings opens. The area comes from the path.
public enum UnreadableFolder {
    /// What `lstat` tells about a folder the walk couldn't read.
    public struct Details: Sendable, Equatable {
        /// The file flags, `st_flags`.
        public var flags: UInt32

        public init(flags: UInt32) {
            self.flags = flags
        }
    }

    /// The skipped location for a folder the walk couldn't open or read completely.
    /// - Parameters:
    ///   - walkPath: Where the walk read it. Only its metadata is looked at again.
    ///   - shownPath: Where the scan shows it, which names its area: on a whole-disk scan, below
    ///     the root for what's in a folder the root shows.
    ///   - error: The `errno` the walk got.
    public static func location(walkPath: String, shownPath: String, error: Int32, homeDirectory: String) -> SkippedLocation {
        var info = stat()
        let details = lstat(walkPath, &info) == 0 ? Details(flags: info.st_flags) : nil
        return location(shownPath, error: error, details: details, homeDirectory: homeDirectory)
    }

    /// The skipped location, from what's known about the folder.
    /// - Parameter details: What `lstat` said about it; nil when even that was refused.
    public static func location(_ path: String, error: Int32, details: Details?, homeDirectory: String) -> SkippedLocation {
        switch error {
        case ENOENT:
            return SkippedLocation(path: path, reason: .notFound)
        case EACCES:
            // Unix permissions said no, before anything else was asked.
            return SkippedLocation(path: path, reason: .permissionDenied(area: .rootOnly), protection: .rootOnly)
        case EPERM:
            // macOS itself said no: System Integrity Protection, or privacy protection, which only
            // covers the home folder and other disks.
            let sealed = details.map { $0.flags & (UInt32(UF_DATAVAULT) | UInt32(SF_RESTRICTED)) != 0 } ?? true
            let area = ProtectedArea.classify(path: path, homeDirectory: homeDirectory)
            guard sealed || area == .rootOnly else {
                return SkippedLocation(path: path, reason: .permissionDenied(area: area), protection: .privacy)
            }
            // Not an area the person can open: it isn't counted against Full Disk Access.
            return SkippedLocation(path: path, reason: .permissionDenied(area: .rootOnly), protection: .systemIntegrity)
        default:
            return SkippedLocation(path: path, reason: .ioError(code: error))
        }
    }
}

/// Lets any thread stop a walk.
public final class CancellationFlag: Sendable {
    private let flag = Atomic<Bool>(false)

    public init() {}

    public func cancel() {
        flag.store(true, ordering: .relaxed)
    }

    public var isCancelled: Bool {
        flag.load(ordering: .relaxed)
    }
}

/// Running totals, safe to read from any thread while a walk is in progress.
public final class WalkCounters: Sendable {
    public struct Snapshot: Sendable, Hashable {
        public var files = 0
        public var directories = 0
        public var allocatedBytes: UInt64 = 0
        public var unreadableDirectories = 0

        public init() {}

        public var items: Int { files + directories }
    }

    private let files = Atomic<Int>(0)
    private let directories = Atomic<Int>(0)
    private let allocatedBytes = Atomic<UInt64>(0)
    private let unreadableDirectories = Atomic<Int>(0)

    public init() {}

    func record(files fileCount: Int, directories directoryCount: Int, allocatedBytes bytes: UInt64) {
        files.wrappingAdd(fileCount, ordering: .relaxed)
        directories.wrappingAdd(directoryCount, ordering: .relaxed)
        allocatedBytes.wrappingAdd(bytes, ordering: .relaxed)
    }

    func recordUnreadableDirectory() {
        unreadableDirectories.wrappingAdd(1, ordering: .relaxed)
    }

    public var snapshot: Snapshot {
        var snapshot = Snapshot()
        snapshot.files = files.load(ordering: .relaxed)
        snapshot.directories = directories.load(ordering: .relaxed)
        snapshot.allocatedBytes = allocatedBytes.load(ordering: .relaxed)
        snapshot.unreadableDirectories = unreadableDirectories.load(ordering: .relaxed)
        return snapshot
    }
}

/// Directories waiting to be read, shared by the worker threads.
///
/// `outstanding` counts directories queued or being read; when it reaches zero the walk
/// is complete and every waiting worker is released.
final class WorkQueue: @unchecked Sendable {
    struct Item: Sendable {
        let token: UInt32
        let path: String
    }

    // All state below is guarded by `condition`.
    private let condition = NSCondition()
    private var items: [Item] = []
    private var outstanding = 0
    private var isClosed = false

    func push(_ newItems: [Item]) {
        guard !newItems.isEmpty else { return }
        condition.lock()
        if !isClosed {
            items.append(contentsOf: newItems)
            outstanding += newItems.count
            condition.broadcast()
        }
        condition.unlock()
    }

    /// Blocks until an item is available. Returns `nil` once the walk is complete or closed.
    func pop() -> Item? {
        condition.lock()
        defer { condition.unlock() }
        while items.isEmpty, !isClosed {
            condition.wait()
        }
        // Last in, first out: depth-first order keeps the queue short.
        return items.popLast()
    }

    /// Marks one popped item as done.
    func finish() {
        condition.lock()
        outstanding -= 1
        if outstanding <= 0 {
            isClosed = true
            condition.broadcast()
        }
        condition.unlock()
    }

    /// Stops the walk: drops queued items and releases every waiting worker.
    func close() {
        condition.lock()
        isClosed = true
        items.removeAll()
        condition.broadcast()
        condition.unlock()
    }
}
