import Foundation
import RakerModel

/// Capacity and identity of the volume that holds a path.
public enum VolumeInfo {
    public static func space(containing path: String) throws -> VolumeSpace {
        let values = try URL(fileURLWithPath: path).resourceValues(forKeys: [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
        ])
        let total = UInt64(max(0, values.volumeTotalCapacity ?? 0))
        let free = UInt64(max(0, values.volumeAvailableCapacity ?? 0))
        let important = UInt64(max(0, values.volumeAvailableCapacityForImportantUsage ?? Int64(free)))
        return VolumeSpace(total: total, free: free, availableIncludingPurgeable: max(important, free))
    }

    /// The volume's name as Finder shows it, such as "Macintosh HD".
    public static func name(containing path: String) -> String? {
        try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName
    }

    /// The volume's UUID as uppercase text, or nil when the volume doesn't report one.
    public static func identifier(containing path: String) -> String? {
        let value = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        return value.flatMap(UUID.init(uuidString:))?.uuidString
    }

    /// The volume that holds `path`, in one query: its identity, name and space. Only the
    /// volume is asked; nothing on it is opened or listed. A missing identity or size throws
    /// instead of counting as zero, so a failed reading never looks like a full disk.
    public static func reading(containing path: String, at date: Date = Date()) throws -> VolumeReading {
        let values = try URL(fileURLWithPath: path).resourceValues(forKeys: [
            .volumeUUIDStringKey,
            .volumeLocalizedNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
        ])
        guard let id = values.volumeUUIDString.flatMap(UUID.init(uuidString:))?.uuidString,
              let capacity = values.volumeTotalCapacity, capacity > 0,
              let reportedFree = values.volumeAvailableCapacity, reportedFree >= 0
        else { throw StorageMonitorError.incompleteReading }
        let total = UInt64(capacity)
        let free = min(UInt64(reportedFree), total)
        // What's free now is available either way, whatever macOS estimates it can purge.
        let important = values.volumeAvailableCapacityForImportantUsage.map { UInt64(max(0, $0)) } ?? free
        let name = values.volumeLocalizedName.flatMap { $0.isEmpty ? nil : $0 } ?? "Disk"
        return VolumeReading(
            volumeName: name,
            sample: StorageSample(
                volumeID: id, observedAt: date,
                space: VolumeSpace(total: total, free: free, availableIncludingPurgeable: min(max(important, free), total))))
    }
}
