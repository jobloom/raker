import Foundation

/// The space on one volume at one moment, as the storage monitor keeps it for the trend.
public struct StorageSample: Sendable, Hashable {
    /// The volume's UUID in uppercase.
    public let volumeID: String
    public let observedAt: Date
    public let space: VolumeSpace

    public init(volumeID: String, observedAt: Date, space: VolumeSpace) {
        self.volumeID = volumeID
        self.observedAt = observedAt
        self.space = space
    }
}

/// A reading of the volume that holds the home folder, with its name as Finder shows it.
public struct VolumeReading: Sendable, Hashable {
    public let volumeName: String
    public let sample: StorageSample

    public init(volumeName: String, sample: StorageSample) {
        self.volumeName = volumeName
        self.sample = sample
    }

    public var volumeID: String { sample.volumeID }
    public var observedAt: Date { sample.observedAt }
    public var space: VolumeSpace { sample.space }
}

public enum StorageMonitorError: LocalizedError, Sendable, Equatable {
    /// macOS didn't report the volume's identity or size. Never read as zero bytes available.
    case incompleteReading
    case notificationsDenied
    /// Notifications need the app bundle; the bare executable `swift run` starts has none.
    case notificationsNeedApp

    public var errorDescription: String? {
        switch self {
        case .incompleteReading:
            "macOS didn't say how much space the disk has."
        case .notificationsDenied:
            "Notifications for Raker are off. Turn them on in System Settings → Notifications, then try again."
        case .notificationsNeedApp:
            "Notifications work only in Raker.app, not when Raker runs from the command line."
        }
    }
}
