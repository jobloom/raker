import Foundation

/// When to notify that space is running low: once when the space available drops below the
/// threshold, again only after it has risen well above the threshold and dropped once more,
/// and never twice within a day. Space that hovers around the threshold notifies once.
public struct LowSpaceAlerts: Sendable, Hashable {
    /// The thresholds offered, in decimal units like every size Raker shows (architecture §11.14).
    public static let thresholds: [UInt64] = [5, 10, 20, 50].map { $0 * 1_000_000_000 }
    public static let defaultThreshold: UInt64 = 10_000_000_000
    /// The shortest time between two notifications.
    public static let minimumInterval: TimeInterval = 86_400

    /// The volume whose low space was last notified, until space there rises well above the
    /// threshold again.
    public private(set) var notifiedVolumeID: String?
    /// When the last notification was shown.
    public private(set) var lastNotifiedAt: Date?

    public init(notifiedVolumeID: String? = nil, lastNotifiedAt: Date? = nil) {
        self.notifiedVolumeID = notifiedVolumeID
        self.lastNotifiedAt = lastNotifiedAt
    }

    /// How far above the threshold space must rise before another notification can follow:
    /// a tenth of the threshold, and at least 1 GB.
    public static func headroom(above threshold: UInt64) -> UInt64 {
        max(1_000_000_000, threshold / 10)
    }

    /// Takes in a reading. Space well above the threshold, or a reading of another volume,
    /// ends the spell of low space that was notified.
    public mutating func observe(_ sample: StorageSample, threshold: UInt64) {
        guard let notified = notifiedVolumeID else { return }
        let (rearm, overflow) = threshold.addingReportingOverflow(Self.headroom(above: threshold))
        if notified != sample.volumeID || (!overflow && sample.space.availableIncludingPurgeable >= rearm) {
            notifiedVolumeID = nil
        }
    }

    /// Whether this reading calls for a notification.
    public func shouldNotify(_ sample: StorageSample, threshold: UInt64) -> Bool {
        guard sample.space.availableIncludingPurgeable < threshold, notifiedVolumeID != sample.volumeID else {
            return false
        }
        guard let last = lastNotifiedAt else { return true }
        // A clock set back before the last notification can't tell how long ago it was. The
        // spell it notified still holds back a repeat until space recovers.
        return sample.observedAt < last || sample.observedAt.timeIntervalSince(last) >= Self.minimumInterval
    }

    /// Records a notification that was shown.
    public mutating func notified(_ sample: StorageSample) {
        notifiedVolumeID = sample.volumeID
        lastNotifiedAt = sample.observedAt
    }
}
