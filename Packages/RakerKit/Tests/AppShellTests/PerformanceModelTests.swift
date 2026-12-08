import Foundation
import RakerModel
import Synchronization
import SystemKit
import Testing
@testable import AppShell

private struct TimedOut: Error {}

/// Counts disk reads, which happen on a detached task.
private final class ReadCounter: Sendable {
    private let reads = Mutex(0)
    func increment() { reads.withLock { $0 += 1 } }
    var count: Int { reads.withLock { $0 } }
}

/// Keeps the tests off the real disk.
private let noDisk: @Sendable () -> VolumeSpace? = { nil }

private actor CountingSampler: PerformanceSampling {
    private(set) var count = 0
    func sample() -> PerformanceSnapshot {
        count += 1
        return PerformanceSnapshot(date: Date(timeIntervalSince1970: Double(count)), cpuUsage: 0.25)
    }
}

private actor SuspendedSampler: PerformanceSampling {
    private(set) var isWaiting = false
    private var continuation: CheckedContinuation<PerformanceSnapshot, Never>?
    func sample() async -> PerformanceSnapshot {
        await withCheckedContinuation {
            continuation = $0
            isWaiting = true
        }
    }
    func finish() {
        continuation?.resume(returning: PerformanceSnapshot(cpuUsage: 0.8))
        continuation = nil
    }
}

/// Hands out samplers in order, one each time the sampling loop starts.
@MainActor
private final class SamplerQueue {
    private var samplers: [any PerformanceSampling]
    private(set) var handedOut = 0
    init(_ samplers: [any PerformanceSampling]) { self.samplers = samplers }
    func next() -> any PerformanceSampling {
        handedOut += 1
        return samplers.count > 1 ? samplers.removeFirst() : samplers[0]
    }
}

@MainActor
private func waitUntil(_ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !(await condition()) {
        guard ContinuousClock.now < deadline else { throw TimedOut() }
        try await Task.sleep(for: .milliseconds(5))
    }
}

@Suite("Monitor cards")
struct MonitorCardTests {
    @Test("The battery symbol follows the charge, with a bolt while charging")
    func batterySymbol() {
        func symbol(_ charge: Double, charging: Bool = false) -> String {
            BatteryStatus(charge: charge, isCharging: charging, isOnACPower: charging).symbol
        }
        #expect(symbol(0.05) == "battery.0percent")
        #expect(symbol(0.3) == "battery.25percent")
        #expect(symbol(0.5) == "battery.50percent")
        #expect(symbol(0.81) == "battery.75percent")
        #expect(symbol(0.95) == "battery.100percent")
        #expect(symbol(0.2, charging: true) == "battery.100percent.bolt")
    }
}

@Suite("Performance monitoring lifecycle")
@MainActor
struct PerformanceModelTests {
    @Test("History is bounded, and sampling stops when the last view stops watching")
    func boundedHistoryAndStop() async throws {
        let sampler = CountingSampler()
        let model = PerformanceModel(interval: .milliseconds(1), makeSampler: { sampler }, readVolume: noDisk)
        let watcher = Task { await model.watch() }
        try await waitUntil { (model.snapshot?.date.timeIntervalSince1970 ?? 0) >= 65 }
        #expect(model.history.count == PerformanceModel.historyLimit)
        #expect(model.history.first?.date.timeIntervalSince1970 ?? 0 >= 6)
        #expect(model.isMonitoring)

        watcher.cancel()
        await watcher.value
        #expect(!model.isMonitoring)
        let stopped = await sampler.count
        try await Task.sleep(for: .milliseconds(20))
        #expect(await sampler.count == stopped)
    }

    @Test("Every watching view shares one loop, which stops only when the last one leaves")
    func sharedLoop() async throws {
        let sampler = CountingSampler()
        let queue = SamplerQueue([sampler])
        let model = PerformanceModel(interval: .milliseconds(1), makeSampler: { queue.next() }, readVolume: noDisk)
        let first = Task { await model.watch() }
        let second = Task { await model.watch() }
        try await waitUntil { await sampler.count >= 3 }

        // One window going away, or its scene going to the background, leaves the other live.
        first.cancel()
        await first.value
        #expect(model.isMonitoring)
        let afterFirst = await sampler.count
        try await waitUntil { await sampler.count >= afterFirst + 3 }

        second.cancel()
        await second.value
        #expect(!model.isMonitoring)
        #expect(queue.handedOut == 1)
    }

    @Test("The startup disk is read once per volume interval, not with every reading")
    func diskInterval() async throws {
        let space = VolumeSpace(total: 1_000, free: 400, availableIncludingPurgeable: 500)
        let sampler = CountingSampler()
        let reads = ReadCounter()
        let model = PerformanceModel(interval: .milliseconds(1), volumeInterval: .seconds(3_600),
                                     makeSampler: { sampler }, readVolume: { reads.increment(); return space })
        let watcher = Task { await model.watch() }
        try await waitUntil { await sampler.count >= 20 }
        watcher.cancel()
        await watcher.value
        #expect(reads.count == 1)
        #expect(model.volume == space)

        // Without an interval, every reading would read the disk as well.
        let everyTime = ReadCounter()
        let eager = PerformanceModel(interval: .milliseconds(1), volumeInterval: .zero,
                                     makeSampler: { CountingSampler() }, readVolume: { everyTime.increment(); return space })
        let eagerWatcher = Task { await eager.watch() }
        try await waitUntil { eager.history.count >= 20 }
        eagerWatcher.cancel()
        await eagerWatcher.value
        #expect(everyTime.count >= 20)
    }

    @Test("The last reading stays on screen until a new run of the loop replaces it")
    func lastReadingStays() async throws {
        let suspended = SuspendedSampler()
        let queue = SamplerQueue([CountingSampler(), suspended])
        let model = PerformanceModel(interval: .seconds(30), makeSampler: { queue.next() }, readVolume: noDisk)
        let first = Task { await model.watch() }
        try await waitUntil { model.snapshot != nil }
        first.cancel()
        await first.value
        #expect(model.snapshot?.cpuUsage == 0.25)

        let second = Task { await model.watch() }
        try await waitUntil { await suspended.isWaiting }
        // Waiting for its first reading, the new run still shows the last one; the charts start over.
        #expect(model.isMonitoring)
        #expect(model.snapshot?.cpuUsage == 0.25)
        #expect(model.history.isEmpty)
        await suspended.finish()
        try await waitUntil { model.snapshot?.cpuUsage == 0.8 }
        #expect(model.history.count == 1)
        second.cancel()
        await second.value
    }

    @Test("A reading that finishes after sampling stopped never reaches the screen")
    func lateReading() async throws {
        let suspended = SuspendedSampler()
        let queue = SamplerQueue([suspended, CountingSampler()])
        let model = PerformanceModel(interval: .seconds(30), makeSampler: { queue.next() }, readVolume: noDisk)
        let old = Task { await model.watch() }
        try await waitUntil { await suspended.isWaiting }
        old.cancel()
        await old.value
        #expect(!model.isMonitoring)

        let current = Task { await model.watch() }
        try await waitUntil { model.snapshot != nil }
        await suspended.finish()
        try await Task.sleep(for: .milliseconds(20))
        #expect(model.snapshot?.cpuUsage == 0.25)
        #expect(model.history.count == 1)
        #expect(model.isMonitoring)
        current.cancel()
        await current.value
        #expect(!model.isMonitoring)
    }
}
