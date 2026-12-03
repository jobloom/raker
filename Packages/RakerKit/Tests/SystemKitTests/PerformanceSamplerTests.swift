import RakerModel
import Testing
@testable import SystemKit

@Suite("Performance counter calculations")
struct PerformanceSamplerTests {
    @Test("CPU uses interval ticks, including nice time, and needs a baseline")
    func cpuInterval() throws {
        let before = CPUTicks(user: 100, system: 100, idle: 500, nice: 50)
        let after = CPUTicks(user: 120, system: 110, idle: 550, nice: 70)
        #expect(after.usage(since: nil) == nil)
        #expect(before.usage(since: before) == nil)
        #expect(try #require(after.usage(since: before)) == 0.5)
    }

    @Test("CPU counters wrap without overflow or a false spike")
    func cpuWrap() {
        let before = CPUTicks(user: .max - 4, system: 0, idle: 0, nice: 0)
        let after = CPUTicks(user: 5, system: 0, idle: 10, nice: 0)
        #expect(after.usage(since: before) == 0.5)
    }

    @Test("Network uses elapsed time and excludes newly attached interfaces from a rate")
    func networkInterval() throws {
        let before = ["en0": NetworkCounters(received: 100, sent: 200), "en2": NetworkCounters(received: 20, sent: 20)]
        let after = ["en0": NetworkCounters(received: 300, sent: 300), "en1": NetworkCounters(received: 90_000, sent: 90_000)]
        #expect(NetworkCounters.rate(current: after, previous: nil, elapsed: 2) == nil)
        #expect(NetworkCounters.rate(current: after, previous: before, elapsed: 0) == nil)
        let rate = try #require(NetworkCounters.rate(current: after, previous: before, elapsed: 2))
        #expect(rate.receivedBytesPerSecond == 100)
        #expect(rate.sentBytesPerSecond == 50)
    }

    @Test("Network counters wrap and disconnected interfaces contribute no traffic")
    func networkWrap() throws {
        let before = ["en0": NetworkCounters(received: .max - 4, sent: .max - 4)]
        let after = ["en0": NetworkCounters(received: 5, sent: 15)]
        let rate = try #require(NetworkCounters.rate(current: after, previous: before, elapsed: 2))
        #expect(rate.receivedBytesPerSecond == 5)
        #expect(rate.sentBytesPerSecond == 10)
        #expect(NetworkCounters.rate(current: [:], previous: before, elapsed: 2)?.receivedBytesPerSecond == 0)
    }

    @Test("Pressure uses macOS dispatch flags, with an unavailable state for unknown values")
    func pressure() {
        #expect(pressureLevel(1) == .normal)
        #expect(pressureLevel(2) == .warning)
        #expect(pressureLevel(4) == .critical)
        #expect(pressureLevel(0) == nil)
        #expect(pressureLevel(3) == nil)
    }
}
