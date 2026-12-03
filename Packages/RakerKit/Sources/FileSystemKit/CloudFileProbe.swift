import Foundation

/// Live cloud metadata, shared by finding producers and the final cleanup check.
public protocol CloudFileChecking: Sendable {
    func isSynced(_ path: String) -> Bool
}

public struct CloudFileProbe: CloudFileChecking {
    public init() {}

    /// Reads metadata only. A downloaded iCloud item is still synced even when it has
    /// no dataless flag and lives in Desktop or Documents rather than Mobile Documents.
    public func isSynced(_ path: String) -> Bool {
        if (try? FileStatus.of(path))?.isDataless == true { return true }
        let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isUbiquitousItemKey])
        return values?.isUbiquitousItem == true
    }
}
