import Foundation
import RakerModel

public enum StorageCapacityReader {
    /// Only volume resource keys are read; no folders, files, or Trash are enumerated.
    public static func read(containing path: String = NSHomeDirectory(), at date: Date = Date()) throws
        -> StorageObservation
    {
        let values = try URL(fileURLWithPath: path).resourceValues(forKeys: [
            .volumeUUIDStringKey, .volumeLocalizedNameKey, .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
        ])
        guard let id = values.volumeUUIDString, let name = values.volumeLocalizedName,
            let capacity = values.volumeTotalCapacity, capacity > 0,
            let free = values.volumeAvailableCapacity, free >= 0,
            let available = values.volumeAvailableCapacityForImportantUsage, available >= 0
        else { throw StorageMonitorError.invalidObservation }
        // Some macOS volumes report zero for important usage while immediately free bytes are known.
        // Availability cannot be less than those free bytes; do not turn this into a false alert.
        let sample = StorageObservation(
            date: date, volumeID: id.lowercased(), name: name,
            space: VolumeSpace(
                total: UInt64(capacity), free: UInt64(free),
                availableIncludingPurgeable: max(UInt64(free), UInt64(available))))
        guard sample.isValid else { throw StorageMonitorError.invalidObservation }
        return sample
    }
}
