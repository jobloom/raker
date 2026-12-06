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
    /// Icons for the listed processes.
    let icons = ProcessIcons()

    private let interval: Duration
    private let volumeInterval: Duration
    private let makeSampler: () -> any PerformanceSampling
    private let readVolume: @Sendable () -> VolumeSpace?
    @ObservationIgnored private var watchers = 0
    @ObservationIgnored private var loop: Task<Void, Never>?

    /// - Parameters:
    ///   - interval: The time between readings.
    ///   - volumeInterval: The time between readings of the startup disk's free space, which
    ///     changes slowly and costs more to read than everything else together.
    ///   - makeSampler: A new sampler each time the loop starts, so a reading never spans a
    ///     time when nothing watched.
    ///   - readVolume: Reads the startup disk's capacity.
    init(interval: Duration = .seconds(2),
         volumeInterval: Duration = .seconds(30),
         makeSampler: @escaping () -> any PerformanceSampling = { PerformanceSampler() },
         readVolume: @escaping @Sendable () -> VolumeSpace? = { try? VolumeInfo.space(containing: "/") }) {
        self.interval = interval
        self.volumeInterval = volumeInterval
        self.makeSampler = makeSampler
        self.readVolume = readVolume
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
        // The last reading stays on screen until the first new one replaces it, so the cards
        // don't flash "Unavailable". The charts start over: a gap in time wouldn't show in them.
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
        var volumeRead: ContinuousClock.Instant?
        while !Task.isCancelled {
            let reading = await sampler.sample()
            let readsVolume = volumeRead.map { ContinuousClock.now - $0 >= volumeInterval } ?? true
            var space: VolumeSpace?
            if readsVolume {
                volumeRead = .now
                let read = readVolume
                space = await Task.detached(priority: .utility) { read() }.value
            }
            // A reading that finishes after the loop stopped never reaches the screen.
            guard !Task.isCancelled else { return }
            snapshot = reading
            icons.keep(only: reading.processes.map(\.id))
            if readsVolume { volume = space }
            history.append(reading)
            if history.count > Self.historyLimit { history.removeFirst(history.count - Self.historyLimit) }
            // The slack lets macOS wake Raker together with other timers.
            do { try await Task.sleep(for: interval, tolerance: interval / 4) } catch { return }
        }
    }
}
