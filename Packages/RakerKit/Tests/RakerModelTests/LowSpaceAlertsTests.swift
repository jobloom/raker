import Foundation
import RakerModel
import Testing

@Suite("When to notify about low space")
struct LowSpaceAlertsTests {
    private static let disk = "F2CE1DC1-307C-41A8-9B73-31444C2E4326"
    private static let otherDisk = "11111111-2222-4333-8444-555555555555"
    private static let gigabyte: UInt64 = 1_000_000_000

    /// A reading `hours` after a fixed moment, with `available` decimal GB available and
    /// nothing free right now, so only the space including purgeable data counts.
    private static func reading(_ available: Double, hours: Double = 0, volume: String = disk) -> StorageSample {
        StorageSample(
            volumeID: volume, observedAt: Date(timeIntervalSince1970: 1_796_551_200 + hours * 3_600),
            space: VolumeSpace(
                total: 500 * gigabyte, free: 0, availableIncludingPurgeable: UInt64(available * Double(gigabyte))))
    }

    /// Takes in each reading in turn, notifying when the policy says so, and returns the hours
    /// at which it notified.
    private static func notifications(
        _ readings: [StorageSample], threshold: UInt64, alerts: inout LowSpaceAlerts
    ) -> [Double] {
        var hours: [Double] = []
        for reading in readings {
            alerts.observe(reading, threshold: threshold)
            if alerts.shouldNotify(reading, threshold: threshold) {
                alerts.notified(reading)
                hours.append((reading.observedAt.timeIntervalSince1970 - 1_796_551_200) / 3_600)
            }
        }
        return hours
    }

    @Test("Thresholds are decimal gigabytes, as Finder counts them")
    func decimalThresholds() {
        #expect(LowSpaceAlerts.thresholds == [5_000_000_000, 10_000_000_000, 20_000_000_000, 50_000_000_000])
        #expect(LowSpaceAlerts.thresholds.contains(LowSpaceAlerts.defaultThreshold))
        #expect(LowSpaceAlerts.headroom(above: 5_000_000_000) == 1_000_000_000)
        #expect(LowSpaceAlerts.headroom(above: 10_000_000_000) == 1_000_000_000)
        #expect(LowSpaceAlerts.headroom(above: 50_000_000_000) == 5_000_000_000)
    }

    @Test("Notifies below the threshold, counting space macOS can purge")
    func belowThreshold() {
        let alerts = LowSpaceAlerts()
        let threshold = 10 * Self.gigabyte
        #expect(alerts.shouldNotify(Self.reading(9.99), threshold: threshold))
        #expect(!alerts.shouldNotify(Self.reading(10), threshold: threshold))
        // Nothing is free right now, but 11 GB can be purged: not low.
        #expect(!alerts.shouldNotify(Self.reading(11), threshold: threshold))
    }

    @Test("Space hovering around the threshold notifies once, not on every dip")
    func hovering() {
        var alerts = LowSpaceAlerts()
        let readings = [9.9, 10.1, 9.8, 10.9, 9.7, 10.5, 9.9].enumerated().map {
            Self.reading($0.element, hours: Double($0.offset) * 30)
        }
        #expect(Self.notifications(readings, threshold: 10 * Self.gigabyte, alerts: &alerts) == [0])
    }

    @Test("After space rises well above the threshold, a new drop notifies, but at most once a day")
    func rearmAndInterval() {
        var alerts = LowSpaceAlerts()
        let threshold = 50 * Self.gigabyte
        let readings = [
            Self.reading(49, hours: 0),  // notifies
            Self.reading(54.9, hours: 1),  // under 55 GB: still the same spell
            Self.reading(48, hours: 2),
            Self.reading(55, hours: 3),  // 50 GB plus a tenth: the spell is over
            Self.reading(40, hours: 4),  // a new spell, but within a day of the last notification
            Self.reading(40, hours: 23.9),
            Self.reading(40, hours: 24),  // a day later
            Self.reading(30, hours: 60),  // the spell that notified at 24 h goes on
        ]
        #expect(Self.notifications(readings, threshold: threshold, alerts: &alerts) == [0, 24])
    }

    @Test("A reading of another volume ends the spell; the daily limit still holds")
    func otherVolume() {
        var alerts = LowSpaceAlerts()
        let readings = [
            Self.reading(4, hours: 0),
            Self.reading(4, hours: 1, volume: Self.otherDisk),
            Self.reading(4, hours: 30, volume: Self.otherDisk),
        ]
        #expect(Self.notifications(readings, threshold: 5 * Self.gigabyte, alerts: &alerts) == [0, 30])
        #expect(alerts.notifiedVolumeID == Self.otherDisk)
    }

    @Test("A clock set back doesn't hold notifications back for the time it lost")
    func clockSetBack() {
        var alerts = LowSpaceAlerts(notifiedVolumeID: nil, lastNotifiedAt: Self.reading(1, hours: 1_000).observedAt)
        #expect(alerts.shouldNotify(Self.reading(1, hours: 0), threshold: 5 * Self.gigabyte))
        alerts.notified(Self.reading(1, hours: 0))
        // The spell it notified still holds back a repeat.
        #expect(!alerts.shouldNotify(Self.reading(1, hours: -5), threshold: 5 * Self.gigabyte))
    }
}
