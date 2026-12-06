import Foundation

/// Whether an item is synced with iCloud or a File Provider, as far as its metadata says.
public enum CloudStatus: Sendable, Hashable {
    /// Only on this Mac.
    case local
    /// Synced, or a placeholder whose content is in the cloud.
    case synced
    /// The item's metadata couldn't be read.
    case unknown
}

/// Live cloud metadata, shared by finding producers and the final cleanup check.
public protocol CloudFileChecking: Sendable {
    func status(of path: String) -> CloudStatus
}

extension CloudFileChecking {
    /// Anything not known to be local counts as synced, so a status that can't be read
    /// never lets a removal through.
    public func mayBeSynced(_ path: String) -> Bool {
        status(of: path) != .local
    }
}

public struct CloudFileProbe: CloudFileChecking {
    public init() {}

    /// Reads metadata only. A downloaded iCloud item is still synced even when it has no
    /// placeholder flag and lives in Desktop or Documents rather than Mobile Documents.
    /// Foundation leaves the ubiquity value out for items outside iCloud, so a missing value
    /// means local; only an item or a value that can't be read is unknown.
    public func status(of path: String) -> CloudStatus {
        guard let item = try? FileStatus.of(path) else { return .unknown }
        if item.isDataless { return .synced }
        let url = URL(fileURLWithPath: path, isDirectory: item.isDirectory)
        guard let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey]) else { return .unknown }
        return values.isUbiquitousItem == true ? .synced : .local
    }
}
