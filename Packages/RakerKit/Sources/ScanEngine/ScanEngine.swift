import FileSystemKit
import Foundation
import RakerFoundation
import RakerModel
import SpaceIndex

/// What to scan.
public struct ScanScope: Sendable, Hashable {
    public var path: String
    public var crossesMountPoints: Bool

    public init(path: String, crossesMountPoints: Bool = false) {
        self.path = path
        self.crossesMountPoints = crossesMountPoints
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

    public init(workerCount: Int = BulkWalker.defaultWorkerCount, homeDirectory: String = NSHomeDirectory()) {
        self.workerCount = workerCount
        self.homeDirectory = homeDirectory
    }

    /// Scans `scope`. Cancelling the calling task stops the scan promptly; the report then
    /// has `completed == false` and holds what was read so far.
    /// - Parameter tallyingKinds: Count bytes per kind as folders are read, for progress to
    ///   carry (`ScanProgress.kindBytes`), as the Overview's ring does. It costs a little time
    ///   per item, so other scans leave it off.
    public func scan(
        _ scope: ScanScope,
        tallyingKinds: Bool = false,
        onProgress: @escaping @Sendable (ScanProgress) -> Void = { _ in }
    ) async throws(ScanError) -> ScanReport {
        let rootPath = try Self.resolveRoot(scope.path)
        let volumeAtStart = VolumeInfo.identifier(containing: rootPath)
        let walker = BulkWalker(options: .init(crossesMountPoints: scope.crossesMountPoints, workerCount: workerCount))
        let builder = TreeBuilder(homeDirectory: homeDirectory)
        let tally = tallyingKinds ? KindTally(wrapping: builder) : nil
        let sink: any WalkSink = tally ?? builder
        let counters = WalkCounters()
        let cancellation = CancellationFlag()
        let clock = ContinuousClock()
        let start = clock.now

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
                        thread.start()
                    }
                }
                group.addTask {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(100))
                        onProgress(ScanProgress(counters: counters.snapshot, elapsed: clock.now - start,
                                                kindBytes: tally?.bytes ?? [:]))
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
        onProgress(ScanProgress(counters: counters.snapshot, elapsed: duration, kindBytes: tally?.bytes ?? [:]))
        let tree = builder.makeTree(rootPath: rootPath)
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
