/// An installed app, as Launch Services knows it.
public struct InstalledApp: Codable, Sendable, Hashable {
    public var bundleID: String
    public var name: String
    public var path: String

    public init(bundleID: String, name: String, path: String) {
        self.bundleID = bundleID
        self.name = name
        self.path = path
    }
}

/// Looks up installed and running apps. SystemKit implements it with Launch Services;
/// tests use a fake.
public protocol AppDirectory: Sendable {
    func installedApp(bundleID: String) -> InstalledApp?
    func isRunning(bundleID: String) -> Bool
}

/// Finds app bundles anywhere the Mac's search index reaches, such as Downloads or another
/// volume. SystemKit implements it with Spotlight; tests use a fake.
public protocol AppBundleSearch: Sendable {
    /// Paths of app bundles, or nil when the search couldn't run or didn't finish in time.
    /// They're hints: whoever asks checks each one on disk.
    func appBundlePaths() -> [String]?
}
