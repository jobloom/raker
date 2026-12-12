import FileSystemKit
import Foundation
import RakerFoundation
import RakerModel
import SpaceIndex

/// What to scan.
public struct ScanScope: Sendable, Hashable {
    public var path: String
    public var crossesMountPoints: Bool
    /// For a scan of the whole startup disk, the disk: its Data volume is walked once, and its
    /// sealed system volume and other volumes are one item each. Nil for a folder. In a finished
    /// scan's report, it holds what the volumes used when the scan started.
    public var startupDisk: StartupDisk?

    public init(path: String, crossesMountPoints: Bool = false) {
        self.path = path
        self.crossesMountPoints = crossesMountPoints
    }

    /// The whole startup disk, such as Macintosh HD, from its root.
    public static func wholeDisk(_ disk: StartupDisk) -> ScanScope {
        var scope = ScanScope(path: disk.root)
        scope.startupDisk = disk
        return scope
    }
}

/// Live progress, delivered about ten times a second.
public struct ScanProgress: Sendable, Hashable {
    public var counters: WalkCounters.Snapshot
    public var elapsed: Duration
    /// Bytes read so far per kind, when the scan was asked to count them; empty otherwise.
    public var kindBytes: [StorageKind: UInt64]

    public init(counters: WalkCounters.Snapshot, elapsed: Duration, kindBytes: [StorageKind: UInt64] = [:]) {
        self.counters = counters
        self.elapsed = elapsed
        self.kindBytes = kindBytes
    }
}

public struct ScanReport: Sendable {
    public let scope: ScanScope
    public let tree: SizeTree
    public let duration: Duration
    /// False if the scan was cancelled; the tree then holds partial results.
    public let completed: Bool
    /// When the walk ended.
    public let finishedAt: Date
    /// The UUID, in uppercase, of the volume that held the scanned folder from the start of
    /// the scan to its end; nil when the volume reports none or changed during the scan.
    public let volumeID: String?
    public var skipped: [SkippedLocation] { tree.skipped }

    public init(
        scope: ScanScope, tree: SizeTree, duration: Duration, completed: Bool, finishedAt: Date = Date(),
        volumeID: String? = nil
    ) {
        self.scope = scope
        self.tree = tree
        self.duration = duration
        self.completed = completed
        self.finishedAt = finishedAt
        self.volumeID = volumeID
    }
}

public enum ScanError: Error, Equatable, Sendable {
    case rootNotFound(String)
    case rootNotDirectory(String)
    case rootUnreadable(String, POSIXErrorCode)
}

/// Scans a folder or volume and builds its size tree.
public struct ScanEngine: Sendable {
    private let workerCount: Int
    private let homeDirectory: String
    /// How urgent the walk's threads are: user-initiated for a scan the person started, utility
    /// for one that runs on a schedule, so it never competes with what they're doing.
    public let qualityOfService: QualityOfService

    public init(
        workerCount: Int = BulkWalker.defaultWorkerCount, homeDirectory: String = NSHomeDirectory(),
        qualityOfService: QualityOfService = .userInitiated
    ) {
        self.workerCount = workerCount
        self.homeDirectory = homeDirectory
        self.qualityOfService = qualityOfService
    }

    /// Scans `scope`: a folder, or the whole startup disk (`ScanScope.wholeDisk(_:)`). Cancelling
    /// the calling task stops the scan promptly; the report then has `completed == false` and
    /// holds what was read so far.
    /// - Parameter tallyingKinds: Count bytes per kind as folders are read, for progress to
    ///   carry (`ScanProgress.kindBytes`), as the Overview's ring does. It costs a little time
    ///   per item, so other scans leave it off.
    public func scan(
        _ scope: ScanScope,
        tallyingKinds: Bool = false,
        onProgress: @escaping @Sendable (ScanProgress) -> Void = { _ in }
    ) async throws(ScanError) -> ScanReport {
        var scope = scope
        // A whole disk: the walk reads its Data volume, and its other volumes are measured now.
        let disk = scope.startupDisk?.measured()
        scope.startupDisk = disk
        let rootPath = try Self.resolveRoot(disk?.dataVolume ?? scope.path)
        let volumeAtStart = VolumeInfo.identifier(containing: rootPath)
        let walker = BulkWalker(options: .init(
            crossesMountPoints: scope.crossesMountPoints, workerCount: workerCount, qualityOfService: qualityOfService))
        let builder = TreeBuilder(homeDirectory: homeDirectory, startupDisk: disk)
        let tally = tallyingKinds ? KindTally(wrapping: builder) : nil
        let sink: any WalkSink = tally ?? builder
        let counters = WalkCounters()
        let cancellation = CancellationFlag()
        let clock = ContinuousClock()
        let start = clock.now
        // The volumes measured as one item each count from the start, as other.
        let volumeBytes = disk?.volumes?.bytes ?? 0
        let progress: @Sendable () -> ScanProgress = {
            var read = counters.snapshot
            read.allocatedBytes &+= volumeBytes
            var kinds = tally?.bytes ?? [:]
            if tally != nil, volumeBytes > 0 { kinds[.other, default: 0] &+= volumeBytes }
            return ScanProgress(counters: read, elapsed: clock.now - start, kindBytes: kinds)
        }

        let completed = await withTaskCancellationHandler {
            await withTaskGroup(of: Bool?.self) { group in
                group.addTask {
                    await withCheckedContinuation { continuation in
                        // The walk blocks, so it gets a thread of its own.
                        let thread = Thread {
                            let finished = walker.walk(
                                rootPath: rootPath, sink: sink, counters: counters, cancellation: cancellation)
                            continuation.resume(returning: finished)
                        }
                        thread.name = "Raker scan coordinator"
                        thread.qualityOfService = qualityOfService
                        thread.start()
                    }
                }
                group.addTask {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(100))
                        onProgress(progress())
                    }
                    return nil
                }
                var result = false
                for await value in group {
                    if let finished = value {
                        result = finished
                        group.cancelAll()
                    }
                }
                return result
            }
        } onCancel: {
            cancellation.cancel()
        }

        let duration = clock.now - start
        let finishedAt = Date()
        // A volume swapped in at the same path mid-scan leaves the identity unknown rather
        // than attributing the sizes to either volume.
        let volumeAtEnd = VolumeInfo.identifier(containing: rootPath)
        var last = progress()
        last.elapsed = duration
        onProgress(last)
        let tree = builder.makeTree(rootPath: disk?.root ?? rootPath)
        Log.scan.info("Scanned \(tree.count) items in \(duration.formatted(), privacy: .public)")
        return ScanReport(
            scope: scope, tree: tree, duration: duration, completed: completed, finishedAt: finishedAt,
            volumeID: volumeAtStart == volumeAtEnd ? volumeAtStart : nil)
    }

    /// Resolves symlinks in the root (such as `/tmp`) and checks that it's a readable folder.
    static func resolveRoot(_ path: String) throws(ScanError) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let resolved: String
        do {
            resolved = try FileStatus.resolvedPath(expanded)
        } catch {
            throw error.code == .ENOENT ? .rootNotFound(expanded) : .rootUnreadable(expanded, error.code)
        }
        let status: FileStatus
        do {
            status = try FileStatus.of(resolved)
        } catch {
            throw .rootUnreadable(resolved, error.code)
        }
        guard status.isDirectory else { throw .rootNotDirectory(resolved) }
        return resolved
    }
}
