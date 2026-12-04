import Foundation

public struct StorageObservation: Codable, Sendable, Equatable, Identifiable {
    public let date: Date
    public let volumeID: String
    public let name: String
    public let space: VolumeSpace
    public var id: Date { date }

    public init(date: Date = Date(), volumeID: String, name: String, space: VolumeSpace) {
        self.date = date
        self.volumeID = volumeID
        self.name = name
        self.space = space
    }

    public var isValid: Bool {
        date.timeIntervalSince1970.isFinite && date.timeIntervalSince1970 >= 0
            && date.timeIntervalSince1970 <= 253_402_300_799
            && UUID(uuidString: volumeID) != nil && !name.isEmpty
            && space.total > 0 && space.free <= space.total
            && space.availableIncludingPurgeable >= space.free
            && space.availableIncludingPurgeable <= space.total
    }
}

/// Small, bounded history of the volume holding the user's home folder. No directory traversal.
public struct StorageMonitorState: Codable, Sendable, Equatable {
    public static let gibibyte: UInt64 = 1_073_741_824
    public static let thresholds: [UInt64] = [5, 10, 20, 50].map { $0 * gibibyte }
    private var version = 1
    public var enabled = false
    public var alertsEnabled = false
    public var threshold: UInt64 = 10 * gibibyte
    public private(set) var history: [StorageObservation] = []
    public private(set) var alertedVolume: String?
    public private(set) var lastAlertAt: Date?

    public init() {}

    public func validate() throws {
        guard version == 1, Self.thresholds.contains(threshold), history.count <= 169,
            history.allSatisfy(\.isValid), Set(history.map(\.volumeID)).count <= 1,
            zip(history, history.dropFirst()).allSatisfy({ $0.date < $1.date }),
            alertedVolume == nil || UUID(uuidString: alertedVolume!) != nil,
            lastAlertAt == nil || lastAlertAt!.timeIntervalSince1970.isFinite
        else { throw StorageMonitorError.invalidState }
    }

    public mutating func record(_ sample: StorageObservation) throws {
        guard Self.thresholds.contains(threshold) else { throw StorageMonitorError.invalidState }
        guard sample.isValid else { throw StorageMonitorError.invalidObservation }
        if history.last?.volumeID != sample.volumeID {
            history = []
            alertedVolume = nil
            lastAlertAt = nil
        }
        // A clock moving backwards must not make an old sample the newest trend point.
        if let last = history.last, sample.date < last.date { history = [] }
        let cutoff = sample.date.addingTimeInterval(-7 * 86_400)
        history.removeAll { $0.date < cutoff }
        if let last = history.last,
            Int(last.date.timeIntervalSince1970 / 3600) == Int(sample.date.timeIntervalSince1970 / 3600)
        {
            history.removeLast()
        }
        history.append(sample)
        history = Array(history.suffix(169))
        if sample.space.availableIncludingPurgeable >= threshold + Self.gibibyte {
            alertedVolume = nil
        }
    }

    public func shouldAlert(_ sample: StorageObservation) -> Bool {
        enabled && alertsEnabled && sample.isValid
            && sample.space.availableIncludingPurgeable < threshold
            && alertedVolume != sample.volumeID
            && (lastAlertAt == nil || sample.date.timeIntervalSince(lastAlertAt!) >= 86_400)
    }

    public mutating func markAlerted(_ sample: StorageObservation) {
        alertedVolume = sample.volumeID
        lastAlertAt = sample.date
    }
}

public enum StorageMonitorError: LocalizedError, Sendable {
    case invalidState, invalidObservation, unavailable, notificationsDenied, bundleRequired
    public var errorDescription: String? {
        switch self {
        case .invalidState: "The saved storage-monitor settings could not be read. They have been preserved."
        case .invalidObservation: "macOS did not return a complete volume-capacity reading."
        case .unavailable: "Raker's local storage-monitor database is unavailable."
        case .notificationsDenied: "Allow Raker notifications in System Settings to receive low-space alerts."
        case .bundleRequired: "Open the bundled Raker.app to enable notifications."
        }
    }
}
