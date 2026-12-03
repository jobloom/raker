import FileSystemKit
import Foundation
import Observation
import RakerModel
import SystemKit

/// Bounded, in-memory readings. The view's task owns the session and cancels it on exit.
@MainActor
@Observable
final class PerformanceModel {
    private(set) var snapshot: PerformanceSnapshot?
    private(set) var history: [PerformanceSnapshot] = []
    private(set) var volume: VolumeSpace?
    private(set) var isMonitoring = false
    private var generation = 0

    func run(sampler: any PerformanceSampling = PerformanceSampler(), interval: Duration = .seconds(2)) async {
        guard !Task.isCancelled else { return }
        generation += 1
        let session = generation
        isMonitoring = true
        snapshot = nil
        history = []
        defer { if generation == session { isMonitoring = false } }

        while !Task.isCancelled, generation == session {
            let reading = await sampler.sample()
            let space = await Task.detached(priority: .utility) {
                try? VolumeInfo.space(containing: "/")
            }.value
            guard !Task.isCancelled, generation == session else { return }
            snapshot = reading
            volume = space
            history.append(reading)
            if history.count > 60 { history.removeFirst(history.count - 60) }
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }

    func pause() {
        generation += 1
        isMonitoring = false
    }
}
