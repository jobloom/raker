import CoreServices
import Darwin
import Foundation
import RakerFoundation
import Synchronization

/// A change a folder event source reports: an item's path and what happened to it.
public struct FolderEvent: Sendable, Hashable {
    public struct Flags: OptionSet, Sendable, Hashable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }

        public static let created = Flags(rawValue: 1 << 0)
        /// Moved in or out, or renamed.
        public static let renamed = Flags(rawValue: 1 << 1)
        public static let removed = Flags(rawValue: 1 << 2)
        public static let isDirectory = Flags(rawValue: 1 << 3)
        /// Events were lost: look at the folder itself to know what's there.
        public static let mustRescan = Flags(rawValue: 1 << 4)
    }

    public var path: String
    public var flags: Flags

    public init(path: String, flags: Flags) {
        self.path = path
        self.flags = flags
    }
}

/// Reports changes in one folder. FSEvents in the app; tests use a fake stream.
public protocol FolderEventSource: AnyObject, Sendable {
    /// Starts reporting changes in `folder` and below, in batches. Returns false when it can't.
    func start(watching folder: String, deliver: @escaping @Sendable ([FolderEvent]) -> Void) -> Bool
    func stop()
}

/// File-level FSEvents for one folder, delivered on a queue of their own about half a second
/// after they happen.
public final class FSEventsSource: FolderEventSource, @unchecked Sendable {
    // The stream is created, started and stopped under the lock, and its callback only reads
    // `deliver`, which is set before the stream starts.
    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    private var deliver: (@Sendable ([FolderEvent]) -> Void)?
    private let queue = DispatchQueue(label: "Raker folder events", qos: .utility)

    public init() {}

    deinit {
        stop()
    }

    public func start(watching folder: String, deliver: @escaping @Sendable ([FolderEvent]) -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard stream == nil else { return true }
        self.deliver = deliver
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
            | kFSEventStreamCreateFlagWatchRoot)
        guard let created = FSEventStreamCreate(kCFAllocatorDefault, Self.callback, &context, [folder] as CFArray,
                                                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5, flags)
        else { return false }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            return false
        }
        stream = created
        return true
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    private static let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
        guard let info else { return }
        let source = Unmanaged<FSEventsSource>.fromOpaque(info).takeUnretainedValue()
        guard let names = unsafeBitCast(paths, to: NSArray.self) as? [String] else { return }
        var events: [FolderEvent] = []
        for index in 0 ..< min(count, names.count) {
            events.append(FolderEvent(path: names[index], flags: FSEventsSource.flags(flags[index])))
        }
        source.deliver?(events)
    }

    private static func flags(_ raw: FSEventStreamEventFlags) -> FolderEvent.Flags {
        var flags: FolderEvent.Flags = []
        if raw & UInt32(kFSEventStreamEventFlagItemCreated) != 0 { flags.insert(.created) }
        if raw & UInt32(kFSEventStreamEventFlagItemRenamed) != 0 { flags.insert(.renamed) }
        if raw & UInt32(kFSEventStreamEventFlagItemRemoved) != 0 { flags.insert(.removed) }
        if raw & UInt32(kFSEventStreamEventFlagItemIsDir) != 0 { flags.insert(.isDirectory) }
        let lost = kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged
        if raw & UInt32(lost) != 0 { flags.insert(.mustRescan) }
        return flags
    }
}

/// Watches a Trash folder for apps landing in it: an app bundle moved to the Trash, by Finder or
/// anything else, reported once, with its name and bundle ID when its Info.plist can be read
/// (the Trash needs Full Disk Access). Apps already in the Trash when watching starts aren't
/// reported, nor anything deeper than the Trash's top, nor a symlink.
public final class TrashWatcher: Sendable {
    /// An app that landed in the Trash.
    public struct TrashedApp: Sendable, Hashable {
        /// Where it is in the Trash.
        public var path: String
        /// From its Info.plist; nil when that can't be read.
        public var bundleID: String?
        /// Its name, as its Info.plist gives it, or its file name without `.app`.
        public var name: String

        public init(path: String, bundleID: String?, name: String) {
            self.path = path
            self.bundleID = bundleID
            self.name = name
        }
    }

    private let folder: String
    private let folderKey: String?
    private let source: any FolderEventSource
    private let onApp: @Sendable (TrashedApp) -> Void
    /// The apps in the Trash already seen, by name, so each is reported once.
    private let seen = Mutex(Set<String>())

    /// - Parameters:
    ///   - folder: The Trash to watch, such as `~/.Trash`.
    ///   - onApp: Called on the source's queue for each app that lands there.
    public init(folder: String, source: any FolderEventSource = FSEventsSource(),
                onApp: @escaping @Sendable (TrashedApp) -> Void) {
        self.folder = folder
        folderKey = FolderKey.of(folder)
        self.source = source
        self.onApp = onApp
    }

    /// Starts watching; apps already in the Trash count as seen. False when the folder can't be watched.
    @discardableResult
    public func start() -> Bool {
        let present = Set(appNames())
        seen.withLock { $0 = present }
        return source.start(watching: folder) { [weak self] events in self?.handle(events) }
    }

    public func stop() {
        source.stop()
    }

    /// Reports the apps among the events that are in the Trash now and weren't before.
    func handle(_ events: [FolderEvent]) {
        var candidates: [String] = []
        if events.contains(where: { $0.flags.contains(.mustRescan) }) {
            // Events were lost: whatever app is in the Trash and wasn't seen has landed.
            candidates = appNames()
        }
        for event in events where !event.flags.contains(.mustRescan) {
            let name = Paths.lastComponent(event.path)
            guard Self.isAppName(name), FolderKey.of((event.path as NSString).deletingLastPathComponent) == folderKey
            else { continue }
            if event.flags.contains(.removed) || !exists(name) {
                // Gone again, such as put back: if it lands once more, it's new.
                _ = seen.withLock { $0.remove(name) }
                continue
            }
            if event.flags.contains(.created) || event.flags.contains(.renamed) { candidates.append(name) }
        }
        for name in candidates {
            guard exists(name), seen.withLock({ $0.insert(name).inserted }) else { continue }
            onApp(Self.app(at: Paths.join(folder, name)))
        }
    }

    /// The app bundles at the top of the Trash, by name.
    private func appNames() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { Self.isAppName($0) && exists($0) }
    }

    /// Whether an app bundle with this name is at the top of the Trash: a folder, not a symlink.
    private func exists(_ name: String) -> Bool {
        var info = stat()
        return lstat(Paths.join(folder, name), &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    static func isAppName(_ name: String) -> Bool {
        name.count > 4 && name.lowercased().hasSuffix(".app") && !name.hasPrefix(".")
    }

    /// The app's name and bundle ID from its Info.plist, or its file name alone.
    static func app(at path: String) -> TrashedApp {
        let fileName = String(Paths.lastComponent(path).dropLast(4))
        guard let data = FileManager.default.contents(atPath: Paths.join(path, "Contents/Info.plist")),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        else { return TrashedApp(path: path, bundleID: nil, name: fileName) }
        let names = [plist["CFBundleDisplayName"], plist["CFBundleName"]].compactMap { $0 as? String }.filter { !$0.isEmpty }
        let bundleID = (plist["CFBundleIdentifier"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return TrashedApp(path: path, bundleID: bundleID, name: names.first ?? fileName)
    }
}

private enum FolderKey {
    /// A path compared the way the file system does on a default volume: without case or
    /// trailing slashes, `/tmp`, `/var` and `/etc` as their folders in /private.
    static func of(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        var components = path.split(separator: "/").map(String.init)
        if let first = components.first, ["tmp", "var", "etc"].contains(first.lowercased()) { components.insert("private", at: 0) }
        return ("/" + components.joined(separator: "/")).precomposedStringWithCanonicalMapping.lowercased()
    }
}
