import Foundation
import RakerModel
import Testing

@Suite("Storage-monitor policy")
struct StorageMonitorTests {
    private let volume = "11111111-2222-3333-4444-555555555555"
    private func sample(_ availableGiB: UInt64, hour: Int = 0, volume: String? = nil) -> StorageObservation {
        StorageObservation(
            date: Date(timeIntervalSince1970: 1_700_000_000 + Double(hour) * 3600),
            volumeID: volume ?? self.volume, name: "Fixture",
            space: VolumeSpace(
                total: 100 * StorageMonitorState.gibibyte, free: 0,
                availableIncludingPurgeable: availableGiB * StorageMonitorState.gibibyte))
    }

    @Test("Alerts require opt-in and use available space including purgeable bytes")
    func consentAndPurgeable() {
        var state = StorageMonitorState()
        #expect(!state.shouldAlert(sample(1)))
        state.enabled = true
        #expect(!state.shouldAlert(sample(1)))
        state.alertsEnabled = true
        #expect(state.shouldAlert(sample(1)))
        #expect(!state.shouldAlert(sample(11)))  // Zero immediately free bytes alone is not low available capacity.
        #expect(!state.shouldAlert(sample(10)))
    }

    @Test("A sustained low episode is suppressed across relaunch, with headroom and cooldown")
    func suppression() throws {
        var state = StorageMonitorState()
        state.enabled = true
        state.alertsEnabled = true
        let first = sample(2)
        try state.record(first)
        state.markAlerted(first)
        state = try JSONDecoder().decode(StorageMonitorState.self, from: JSONEncoder().encode(state))
        #expect(!state.shouldAlert(sample(1, hour: 25)))
        try state.record(sample(10, hour: 26))
        #expect(!state.shouldAlert(sample(1, hour: 27)))
        try state.record(sample(11, hour: 28))
        #expect(state.shouldAlert(sample(1, hour: 29)))
        state.markAlerted(sample(1, hour: 29))
        try state.record(sample(20, hour: 30))
        #expect(!state.shouldAlert(sample(1, hour: 31)))
    }

    @Test("Hourly observations are bounded to seven days and never mix volumes")
    func boundedHistory() throws {
        var state = StorageMonitorState()
        for hour in 0...240 { try state.record(sample(20, hour: hour)) }
        #expect(state.history.count == 169)
        #expect(state.history.first?.date == sample(20, hour: 72).date)
        try state.record(sample(30, hour: 240))
        #expect(
            state.history.count == 169
                && state.history.last?.space.availableIncludingPurgeable == 30 * StorageMonitorState.gibibyte)
        try state.record(sample(10, hour: 241, volume: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        #expect(state.history.count == 1)
        try state.record(sample(10, hour: 239, volume: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        #expect(state.history.count == 1)
        try state.validate()
    }

    @Test("Missing or impossible readings do not become zero-space observations")
    func invalidReadings() throws {
        var state = StorageMonitorState()
        let invalid = StorageObservation(
            date: .distantFuture, volumeID: "", name: "",
            space: VolumeSpace(total: 0, free: 0, availableIncludingPurgeable: 0))
        #expect(throws: StorageMonitorError.self) { try state.record(invalid) }
        #expect(state.history.isEmpty)
        state.threshold = .max
        #expect(throws: StorageMonitorError.self) { try state.validate() }
    }
}
