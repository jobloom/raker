import FileSystemKit
import Foundation
import Observation
import RakerModel
import SystemKit

/// Live readings for the Monitor, kept in memory only. One sampling loop runs while at least
/// one view watches, so windows share it and one window going away doesn't stop another.
@MainActor
@Observable
final class PerformanceModel {
    /// How many readings the charts keep.
    static let historyLimit = 60

    private(set) var snapshot: PerformanceSnapshot?
    private(set) var history: [PerformanceSnapshot] = []
    private(set) var volume: VolumeSpace?
    /// Whether the sampling loop is running.
    private(set) var isMonitoring = false

    private let interval: Duration
    private let makeSampler: () -> any PerformanceSampling
    @ObservationIgnored private var watchers = 0
    @ObservationIgnored private var loop: Task<Void, Never>?

    /// - Parameters:
    ///   - interval: The time between readings.
    ///   - makeSampler: A new sampler each time the loop starts, so a reading never spans a
    ///     time when nothing watched.
    init(interval: Duration = .seconds(2),
         makeSampler: @escaping () -> any PerformanceSampling = { PerformanceSampler() }) {
        self.interval = interval
        self.makeSampler = makeSampler
    }

    /// Keeps the readings coming until the calling task is cancelled. A view calls this from
    /// its `.task`, which SwiftUI cancels when the view goes away; the loop stops when the
    /// last watcher leaves.
    func watch() async {
        watchers += 1
        if loop == nil { start() }
        defer {
            watchers -= 1
            if watchers == 0 { stop() }
        }
        // Waits for cancellation; Task.sleep returns as soon as the task is cancelled.
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3_600))
        }
    }

    private func start() {
        isMonitoring = true
        snapshot = nil
        history = []
        let sampler = makeSampler()
        loop = Task { [weak self] in await self?.sample(with: sampler) }
    }

    private func stop() {
        loop?.cancel()
        loop = nil
        isMonitoring = false
    }

    private func sample(with sampler: any PerformanceSampling) async {
        while !Task.isCancelled {
            let reading = await sampler.sample()
            let space = await Task.detached(priority: .utility) {
                try? VolumeInfo.space(containing: "/")
            }.value
            // A reading that finishes after the loop stopped never reaches the screen.
            guard !Task.isCancelled else { return }
            snapshot = reading
            volume = space
            history.append(reading)
            if history.count > Self.historyLimit { history.removeFirst(history.count - Self.historyLimit) }
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }
}
