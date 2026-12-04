import Foundation
import Observation
import Persistence
import RakerModel
import ScanEngine
import SpaceIndex

/// History stays separate from the live report used to stage cleanup findings.
@MainActor @Observable
public final class ScanHistoryModel {
    public private(set) var summaries: [ScanSnapshotSummary] = []
    public private(set) var comparison: SnapshotComparison?
    public private(set) var busy = false
    public private(set) var problem: String?
    public var rootPath: String?
    public var olderID: UUID? { didSet { if oldValue != olderID { clearComparison() } } }
    public var newerID: UUID? { didSet { if oldValue != newerID { clearComparison() } } }
    public var minimumBytes = SnapshotCapture.defaultMinimumBytes
    public var pendingRemoval: ScanSnapshotSummary?
    private let store: SnapshotStore?
    @ObservationIgnored private var generation = 0

    public init(store: SnapshotStore?) { self.store = store }
    public var isAvailable: Bool { store != nil }
    public var roots: [String] { Array(Set(summaries.map(\.rootPath))).sorted() }
    public var scoped: [ScanSnapshotSummary] {
        summaries.filter { $0.rootPath == rootPath }.sorted {
            $0.capturedAt == $1.capturedAt ? $0.id.uuidString < $1.id.uuidString : $0.capturedAt > $1.capturedAt
        }
    }

    public func pickRoot(_ path: String?) {
        rootPath = path
        choosePair()
        comparison = nil
        problem = nil
    }

    public func clearComparison() {
        comparison = nil
        problem = nil
    }

    public func refresh() async {
        guard let store else {
            problem = "Raker's local history database is unavailable."
            return
        }
        generation += 1
        let current = generation
        busy = true
        defer { if generation == current { busy = false } }
        do {
            let records = try await Task.detached { try store.list() }.value
            guard generation == current else { return }
            summaries = records
            if rootPath == nil || !roots.contains(rootPath!) { rootPath = records.first?.rootPath }
            choosePair()
            comparison = nil
            problem = nil
        } catch { if generation == current { problem = error.localizedDescription } }
    }

    public func save(_ report: ScanReport) async {
        guard let store else {
            problem = "Raker's local history database is unavailable."
            return
        }
        generation += 1
        let current = generation
        let minimum = minimumBytes
        busy = true
        defer { if generation == current { busy = false } }
        do {
            let (snapshot, records) = try await Task.detached(priority: .userInitiated) {
                let snapshot = try SnapshotCapture.make(report, minimumBytes: minimum)
                try store.save(snapshot)
                return (snapshot.summary, try store.list())
            }.value
            guard generation == current else { return }
            summaries = records
            rootPath = snapshot.rootPath
            choosePair()
            comparison = nil
            problem = nil
        } catch { if generation == current { problem = error.localizedDescription } }
    }

    public func compare() async {
        guard let store, let olderID, let newerID, olderID != newerID else { return }
        generation += 1
        let current = generation
        busy = true
        defer { if generation == current { busy = false } }
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try SnapshotComparison.compare(store.load(olderID), with: store.load(newerID))
            }.value
            guard generation == current, self.olderID == olderID, self.newerID == newerID,
                self.rootPath == result.after.rootPath
            else { return }
            comparison = result
            problem = nil
        } catch {
            if generation == current {
                comparison = nil
                problem = error.localizedDescription
            }
        }
    }

    public func remove(_ id: UUID) async {
        guard let store else { return }
        generation += 1
        let current = generation
        busy = true
        defer { if generation == current { busy = false } }
        do {
            let records = try await Task.detached {
                try store.remove(id)
                return try store.list()
            }.value
            guard generation == current else { return }
            summaries = records
            if rootPath == nil || !roots.contains(rootPath!) { rootPath = records.first?.rootPath }
            choosePair()
            comparison = nil
            problem = nil
        } catch { if generation == current { problem = error.localizedDescription } }
    }

    private func choosePair() {
        newerID = scoped.first?.id
        if let latest = scoped.first {
            olderID =
                scoped.dropFirst().first {
                    $0.volumeID?.lowercased() == latest.volumeID?.lowercased()
                        && $0.crossesMountPoints == latest.crossesMountPoints
                }?.id
        } else {
            olderID = nil
        }
    }
}
