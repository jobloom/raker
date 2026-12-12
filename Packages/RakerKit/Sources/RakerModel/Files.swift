/// Identifies the exact file a finding was made about, so the executor can refuse to act
/// if the item changed between scan and cleanup.
public struct FileIdentity: Codable, Sendable, Hashable {
    public var device: Int32
    public var inode: UInt64
    public var size: UInt64
    /// Modification time in nanoseconds since 1970.
    public var modificationTime: Int64

    public init(device: Int32, inode: UInt64, size: UInt64, modificationTime: Int64) {
        self.device = device
        self.inode = inode
        self.size = size
        self.modificationTime = modificationTime
    }
}

/// What to remove at a path.
public enum RemovalScope: Codable, Sendable, Hashable {
    /// The item itself.
    case item
    /// The folder's contents; the folder stays.
    case contents
}

public struct FileRef: Codable, Sendable, Hashable {
    public var path: String
    public var identity: FileIdentity
    public var scope: RemovalScope

    public init(path: String, identity: FileIdentity, scope: RemovalScope = .item) {
        self.path = path
        self.identity = identity
        self.scope = scope
    }
}

/// A location a scan could not read, and why.
public struct SkippedLocation: Codable, Sendable, Hashable {
    public enum Reason: Codable, Sendable, Hashable {
        /// macOS privacy protection or file permissions refused access.
        case permissionDenied(area: ProtectedArea)
        case notFound
        case ioError(code: Int32)
    }

    /// What keeps a location Raker wasn't let into closed, which says what would open it.
    public enum Protection: String, Codable, Sendable, Hashable, CaseIterable {
        /// macOS's privacy protection: Full Disk Access, or the area's own switch in System
        /// Settings, lets Raker in. The reason names the area.
        case privacy
        /// Its permissions let only macOS's own accounts, or another person's, read it: an
        /// administrator can, with `sudo`.
        case rootOnly
        /// System Integrity Protection: no app may read it, an administrator's included. macOS
        /// looks after it, and nothing needs changing.
        case systemIntegrity
    }

    public var path: String
    public var reason: Reason
    /// What keeps it closed, when Raker wasn't let in; nil for a location that went away or
    /// couldn't be read for another reason.
    public var protection: Protection?

    /// - Parameter protection: What keeps it closed; by default, what the reason implies: an
    ///   area only an administrator can read is root-only, any other area privacy-protected.
    public init(path: String, reason: Reason, protection: Protection? = nil) {
        self.path = path
        self.reason = reason
        self.protection = protection ?? Self.protection(impliedBy: reason)
    }

    /// The protection a reason implies on its own, without anything else known about the location.
    public static func protection(impliedBy reason: Reason) -> Protection? {
        guard case .permissionDenied(let area) = reason else { return nil }
        return area.permission == .administrator ? .rootOnly : .privacy
    }
}
