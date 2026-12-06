import Foundation
import RakerModel
import SystemKit
import Testing
@testable import AppShell

private struct TimedOut: Error {}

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

@Suite("Performance monitoring lifecycle")
@MainActor
struct PerformanceModelTests {
    @Test("History is bounded, and sampling stops when the last view stops watching")
    func boundedHistoryAndStop() async throws {
        let sampler = CountingSampler()
        let model = PerformanceModel(interval: .milliseconds(1), makeSampler: { sampler })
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
        let model = PerformanceModel(interval: .milliseconds(1), makeSampler: { queue.next() })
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

    @Test("A reading that finishes after sampling stopped never reaches the screen")
    func lateReading() async throws {
        let suspended = SuspendedSampler()
        let queue = SamplerQueue([suspended, CountingSampler()])
        let model = PerformanceModel(interval: .seconds(30), makeSampler: { queue.next() })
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
