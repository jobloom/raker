import Foundation
import RakerModel
import SystemKit
import Testing
@testable import AppShell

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

@Suite("Performance monitoring lifecycle")
@MainActor
struct PerformanceModelTests {
    @Test("History is bounded and cancelling a session stops sampling")
    func boundedHistoryAndCancellation() async throws {
        let model = PerformanceModel()
        let sampler = CountingSampler()
        let task = Task { await model.run(sampler: sampler, interval: .milliseconds(1)) }
        defer { task.cancel() }
        let deadline = ContinuousClock.now + .seconds(10)
        while (model.snapshot?.date.timeIntervalSince1970 ?? 0) < 65, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.history.count == 60)
        #expect(model.history.first?.date.timeIntervalSince1970 ?? 0 >= 6)
        task.cancel()
        await task.value
        let stoppedCount = await sampler.count
        try await Task.sleep(for: .milliseconds(20))
        #expect(await sampler.count == stoppedCount)
        #expect(!model.isMonitoring)
    }

    @Test("A paused reading cannot update a later session")
    func pausedReading() async throws {
        let model = PerformanceModel()
        let sampler = SuspendedSampler()
        let old = Task { await model.run(sampler: sampler) }
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await sampler.isWaiting), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await sampler.isWaiting)
        model.pause()
        #expect(!model.isMonitoring)
        let current = Task { await model.run(sampler: CountingSampler(), interval: .seconds(30)) }
        defer { current.cancel() }
        while model.snapshot == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        await sampler.finish()
        await old.value
        #expect(model.snapshot?.cpuUsage == 0.25)
        #expect(model.isMonitoring)
        current.cancel()
        await current.value
        #expect(!model.isMonitoring)
    }
}
