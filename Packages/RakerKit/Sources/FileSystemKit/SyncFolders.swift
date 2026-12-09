import Darwin
import Foundation
import RakerFoundation
import SQLite3
import Synchronization

/// A sync client whose settings name the folders it keeps in sync.
public enum SyncClient: String, Sendable, Hashable, CaseIterable {
    case dropbox = "Dropbox"
    case syncthing = "Syncthing"
    case googleDrive = "Google Drive"
    case boxSync = "Box Sync"
}

/// The folders sync clients keep in sync, wherever the person put them, as each client's own
/// settings and marker files say.
///
/// Files in these folders carry no iCloud metadata, so only the client knows they're synced:
/// removing one here removes it on every device. Raker finds them through:
/// - **Settings:** Dropbox's `~/.dropbox/info.json`, Syncthing's `config.xml`, Google Drive's list
///   of the folders it syncs from this Mac (`root_preference_sqlite.db`) and Box Sync's
///   `SyncRootFolder` preference. Each is read again whenever it changes.
/// - **Marker files:** Syncthing's `.stfolder` and Dropbox's `.dropbox.cache`, at the top of the
///   folders they sync, and Creative Cloud's folder name, "Creative Cloud Files…".
/// - **Links:** OneDrive, Dropbox and Box keep their folders in `~/Library/CloudStorage` and
///   leave a link where the person chose to put it. Folders on an item's way are resolved, so an
///   item reached through such a link is in `CloudStorage`, as is anything in iCloud Drive.
///
/// An item counts as synced when it is such a folder, is inside one, or, for a folder, holds one,
/// since removing it would remove that folder too. When that can't be told, such as when a
/// client's settings are there but can't be read, the answer is unknown, which counts as
/// synced. macOS's temporary folders, which no client keeps a folder in, go by markers alone.
public struct SyncFolders: Sendable {
    /// A folder a client's settings name.
    public struct Folder: Sendable, Hashable {
        public var client: SyncClient
        public var path: String

        public init(client: SyncClient, path: String) {
            self.client = client
            self.path = path
        }
    }

    /// What the clients' settings name right now.
    public struct Listing: Sendable, Hashable {
        public var folders: [Folder]
        /// Clients whose settings are there but couldn't be read: any item may be in their folders.
        public var unreadable: [SyncClient]
    }

    /// What a client keeps at the top of each folder it syncs: Syncthing's `.stfolder` (a folder,
    /// or a file in older versions), and the cache folder the Dropbox app keeps in a Dropbox
    /// folder outside `~/Library/CloudStorage`.
    static let markers = [".stfolder", ".dropbox.cache"]

    private let home: String
    private let systemLibrary: String
    private let temporaryFolders: [String]
    private let cache = SettingsCache()
    private let memo = Memo()

    /// - Parameters:
    ///   - home: The home folder whose clients' settings are read.
    ///   - systemLibrary: The Library folder for all users, where an administrator may place Box
    ///     Sync's folder.
    ///   - temporaryFolders: macOS's temporary folders, resolved: settings aren't consulted for
    ///     items in them, as no client keeps a folder there.
    public init(home: String = NSHomeDirectory(), systemLibrary: String = "/Library",
                temporaryFolders: [String] = ["/private/var/folders", "/private/tmp"]) {
        self.home = home
        self.systemLibrary = systemLibrary
        self.temporaryFolders = temporaryFolders
    }

    /// Where each client keeps the setting that names its folders.
    var sources: [(client: SyncClient, path: String)] {
        [
            (.dropbox, home + "/.dropbox/info.json"),
            (.syncthing, home + "/Library/Application Support/Syncthing/config.xml"),
            (.syncthing, home + "/.local/state/syncthing/config.xml"),
            (.syncthing, home + "/.config/syncthing/config.xml"),
            (.googleDrive, home + "/Library/Application Support/Google/DriveFS/root_preference_sqlite.db"),
            (.boxSync, home + "/Library/Preferences/com.box.sync.plist"),
            (.boxSync, systemLibrary + "/Preferences/com.box.sync.plist"),
        ]
    }

    /// The folders the clients' settings name, reading only the settings that changed since the
    /// last time.
    public func listing() -> Listing {
        var listing = Listing(folders: [], unreadable: [])
        for (client, path) in sources {
            let folders = cache.read(path, client: client) { try Self.folders(in: path, client: client, home: home) }
            switch folders {
            case .success(let paths):
                listing.folders += paths.map { Folder(client: client, path: $0) }
            case .failure:
                if !listing.unreadable.contains(client) { listing.unreadable.append(client) }
            }
        }
        return listing
    }

    /// Whether the item at `path`, whose `lstat` is `item`, is in a sync client's folder: synced,
    /// unknown when that couldn't be told, or local.
    ///
    /// What's found about a folder, and where a path's folders really are, is kept for a second,
    /// so a long list of files in the same folders is quick; the clients' settings are looked at
    /// every time.
    func status(of path: String, item: FileStatus) -> CloudStatus {
        // Folders on the way are resolved; the item isn't: removing a link removes only the link.
        var resolvedParent: String?
        if path != "/" {
            let parent = Self.parent(of: path)
            guard !parent.isEmpty, let resolved = memo.resolved(parent) else { return .unknown }
            resolvedParent = resolved
        }
        let resolved = resolvedParent.map { Paths.join($0, Paths.lastComponent(path)) } ?? "/"
        // In a temporary folder only markers count, so nothing in the home folder is read.
        let temporary = temporaryFolders.contains { resolved == $0 || resolved.hasPrefix($0 + "/") }
        let cloud = [home + "/Library/CloudStorage", home + "/Library/Mobile Documents"]
        let roots = temporary ? Roots.none : memo.roots(for: listing(), cloud: cloud)
        let itemIdentity = Identity(device: item.device, inode: item.inode)

        if roots.identities.contains(itemIdentity) { return .synced }
        var answer = CloudStatus.local
        if item.isDirectory {
            // The folder itself may be one a client syncs, or hold one.
            if roots.holders.contains(itemIdentity) { return .synced }
            answer = Self.ownStatus(of: resolved, identity: itemIdentity, roots: roots)
            if answer == .synced { return .synced }
        }
        if let resolvedParent {
            let above = folderStatus(resolvedParent, roots: roots)
            if above == .synced { return .synced }
            if above == .unknown { answer = .unknown }
        }
        return roots.unreadable ? .unknown : answer
    }

    /// Whether `folder`, resolved, or a folder above it is one a client syncs.
    private func folderStatus(_ folder: String, roots: Roots) -> CloudStatus {
        if let known = memo.answer(for: folder, roots: roots) { return known }
        var answer: CloudStatus
        if let identity = Identity(folder, followingLinks: false) {
            answer = Self.ownStatus(of: folder, identity: identity, roots: roots)
        } else {
            answer = .unknown
        }
        if answer != .synced, folder != "/" {
            let above = folderStatus(Self.parent(of: folder), roots: roots)
            if above != .local { answer = above == .synced ? .synced : .unknown }
        }
        memo.remember(answer, for: folder, roots: roots)
        return answer
    }

    /// Whether the folder at `path` is itself one a client syncs: one its settings name, one
    /// holding a client's marker, or Creative Cloud's.
    private static func ownStatus(of path: String, identity: Identity, roots: Roots) -> CloudStatus {
        if roots.identities.contains(identity) || isCreativeCloudFolder(Paths.lastComponent(path)) { return .synced }
        var answer = CloudStatus.local
        for marker in markers {
            switch exists(Paths.join(path, marker)) {
            case true?: return .synced
            case false?: break
            case nil: answer = .unknown
            }
        }
        return answer
    }

    /// Creative Cloud names its folder "Creative Cloud Files", or after the account in newer
    /// versions ("Creative Cloud Files Personal Account …"), wherever the person put it.
    static func isCreativeCloudFolder(_ name: String) -> Bool {
        guard name.utf8.count >= 20, name.utf8.first.map({ $0 | 0x20 }) == UInt8(ascii: "c") else { return false }
        let folded = name.lowercased()
        return folded == "creative cloud files" || folded.hasPrefix("creative cloud files ")
    }

    /// True when `path` exists, false when it doesn't, nil when that couldn't be told.
    private static func exists(_ path: String) -> Bool? {
        var info = stat()
        if lstat(path, &info) == 0 { return true }
        return errno == ENOENT || errno == ENOTDIR ? false : nil
    }

    /// The folders `path` is in, from its parent up to the root.
    static func ancestors(of path: String) -> [String] {
        var result: [String] = []
        var current = path
        while current != "/", !current.isEmpty {
            current = parent(of: current)
            result.append(current)
        }
        return result
    }

    /// The folder an absolute path is in: "/a/b" → "/a", "/a" → "/".
    static func parent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return slash == path.startIndex ? "/" : String(path[..<slash])
    }

    // MARK: - Reading settings

    /// The folders Dropbox's `info.json` names, one per account: `{"personal": {"path": …}, "business": {"path": …}}`.
    static func dropboxFolders(infoJSON data: Data) throws -> [String] {
        guard let accounts = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw UnreadableSettings() }
        return accounts.values.compactMap { ($0 as? [String: Any])?["path"] as? String }
    }

    /// The folders Syncthing's `config.xml` lists, `<configuration><folder path="…">`, with `~`
    /// for the home folder. The folder in `<defaults>` is only the template for new folders.
    static func syncthingFolders(config data: Data, home: String) throws -> [String] {
        let reader = SyncthingConfigReader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        guard parser.parse(), reader.root == "configuration" else { throw UnreadableSettings() }
        return reader.paths.map { path in
            path == "~" ? home : path.hasPrefix("~/") ? home + path.dropFirst() : path
        }
    }

    /// The folders Google Drive syncs from this Mac (`roots`) and where it mounted its own drive,
    /// when it did (`media`), from its settings database, opened read-only.
    static func googleDriveFolders(database path: String) throws -> [String] {
        do {
            return try readDriveDatabase(path, immutable: false)
        } catch {
            // Drive may hold the database locked, or its write-ahead log may be gone: read the
            // file as it is, without taking part in Drive's locking.
            return try readDriveDatabase(path, immutable: true)
        }
    }

    private static func readDriveDatabase(_ path: String, immutable: Bool) throws -> [String] {
        let uri = URL(fileURLWithPath: path).absoluteString + (immutable ? "?mode=ro&immutable=1" : "?mode=ro")
        var database: OpaquePointer?
        defer { sqlite3_close_v2(database) }
        guard sqlite3_open_v2(uri, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            throw UnreadableSettings()
        }
        sqlite3_busy_timeout(database, 250)
        let roots = try strings(database, "SELECT last_seen_absolute_path FROM roots")
        // Where Drive mounted a drive of its own, in versions that did; without the table, none.
        let mounts = (try? strings(database, "SELECT last_mount_point FROM media")) ?? []
        return (roots + mounts).filter { $0.hasPrefix("/") }
    }

    private static func strings(_ database: OpaquePointer?, _ query: String) throws -> [String] {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else { throw UnreadableSettings() }
        var result: [String] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                if let text = sqlite3_column_text(statement, 0) { result.append(String(cString: text)) }
            case SQLITE_DONE:
                return result
            default:
                throw UnreadableSettings()
            }
        }
    }

    /// The folder Box Sync's preferences name (`SyncRootFolder`), if they name one.
    static func boxSyncFolders(preferences data: Data) throws -> [String] {
        guard let preferences = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw UnreadableSettings()
        }
        return (preferences["SyncRootFolder"] as? String).map { [$0] } ?? []
    }

    /// The folders the settings file at `path`, in `client`'s format, names.
    static func folders(in path: String, client: SyncClient, home: String) throws -> [String] {
        switch client {
        case .googleDrive:
            return try googleDriveFolders(database: path)
        case .dropbox:
            return try dropboxFolders(infoJSON: Data(contentsOf: URL(fileURLWithPath: path)))
        case .syncthing:
            return try syncthingFolders(config: Data(contentsOf: URL(fileURLWithPath: path)), home: home)
        case .boxSync:
            return try boxSyncFolders(preferences: Data(contentsOf: URL(fileURLWithPath: path)))
        }
    }

    struct UnreadableSettings: Error {}

    /// Each settings file's folders, kept until the file changes.
    private final class SettingsCache: Sendable {
        private struct Entry {
            let files: [FileState]
            let folders: Result<[String], UnreadableSettings>
        }

        private let entries = Mutex<[String: Entry]>([:])

        /// The folders `parse` reads from the settings file at `path`: none when there's no such
        /// file, the last answer while the file is unchanged.
        func read(_ path: String, client: SyncClient, parse: () throws -> [String]) -> Result<[String], UnreadableSettings> {
            let state = FileState(path)
            if state == .absent { return .success([]) }
            // Google Drive writes to its database's log first: a change may be there alone for a while.
            let files = client == .googleDrive ? [state, FileState(path + "-wal")] : [state]
            if let entry = entries.withLock({ $0[path] }), entry.files == files { return entry.folders }
            var folders = Result<[String], UnreadableSettings>.failure(UnreadableSettings())
            if case .present = state, let read = try? parse() {
                folders = .success(read)
            } else {
                Log.safety.error("\(client.rawValue, privacy: .public)'s settings couldn't be read, so where its folders are is unknown")
            }
            entries.withLock { $0[path] = Entry(files: files, folders: folders) }
            return folders
        }
    }

    /// A settings file as `stat` sees it, following links: whether it's there, and its device,
    /// inode, size and modification time, which change whenever it's written.
    private enum FileState: Hashable {
        case absent
        case unreadable
        case present(device: Int32, inode: UInt64, size: Int64, modified: Int64)

        init(_ path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else {
                self = errno == ENOENT || errno == ENOTDIR ? .absent : .unreadable
                return
            }
            self = .present(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                            modified: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec))
        }
    }
}

/// The folders clients sync, as items on disk: their identities, and the identities of the
/// folders that hold them.
private struct Roots: Equatable {
    /// The listing they come from, so a change to it is noticed.
    var source: [String]
    var identities: Set<Identity>
    var holders: Set<Identity>
    var unreadable: Bool

    static let none = Roots(source: [], identities: [], holders: [], unreadable: false)
}

/// What `SyncFolders` found recently: where paths' folders really are, the folders clients sync,
/// and whether a folder is in one. Everything is forgotten after a second, and answers about
/// folders whenever the folders clients sync change.
private final class Memo: Sendable {
    private struct State {
        var since: ContinuousClock.Instant
        var resolved: [String: String] = [:]
        var roots: Roots?
        /// Whether a folder, or one above it, is synced: found from the clients' settings and
        /// marker files (true), or from marker files alone, for temporary folders (false).
        var answers: [Bool: [String: CloudStatus]] = [:]
    }

    static let lifetime: Duration = .seconds(1)
    private let state = Mutex(State(since: ContinuousClock.now))

    /// `withLock` on a state that's still fresh.
    private func fresh<T>(_ body: (inout State) -> T) -> T {
        state.withLock { state in
            if ContinuousClock.now - state.since > Self.lifetime { state = State(since: ContinuousClock.now) }
            return body(&state)
        }
    }

    /// `path` with every link resolved, or nil when it can't be.
    func resolved(_ path: String) -> String? {
        if let known = fresh({ $0.resolved[path] }) { return known }
        guard let resolved = try? FileStatus.resolvedPath(path) else { return nil }
        fresh { $0.resolved[path] = resolved }
        return resolved
    }

    /// The folders `listing` and `cloud` name, as items on disk. A folder that isn't there holds
    /// nothing; one Raker may not look at holds nothing it could reach either.
    func roots(for listing: SyncFolders.Listing, cloud: [String]) -> Roots {
        let source = listing.folders.map(\.path) + cloud
        if let known = fresh({ $0.roots }), known.source == source, known.unreadable == !listing.unreadable.isEmpty { return known }
        var roots = Roots(source: source, identities: [], holders: [], unreadable: !listing.unreadable.isEmpty)
        for folder in source {
            guard let resolved = try? FileStatus.resolvedPath(folder), let identity = Identity(resolved) else { continue }
            roots.identities.insert(identity)
            for holder in SyncFolders.ancestors(of: resolved) {
                if let identity = Identity(holder, followingLinks: false) { roots.holders.insert(identity) }
            }
        }
        fresh { state in
            if state.roots != roots { state.answers[true] = nil }
            state.roots = roots
        }
        return roots
    }

    /// What was found about `folder` with these roots, or nil.
    func answer(for folder: String, roots: Roots) -> CloudStatus? {
        fresh { state in
            let withSettings = roots != .none
            return !withSettings || state.roots == roots ? state.answers[withSettings]?[folder] : nil
        }
    }

    func remember(_ answer: CloudStatus, for folder: String, roots: Roots) {
        fresh { state in
            let withSettings = roots != .none
            if !withSettings || state.roots == roots { state.answers[withSettings, default: [:]][folder] = answer }
        }
    }
}

/// A file's device and inode: the same item however its path is spelled.
private struct Identity: Hashable {
    let device: Int32
    let inode: UInt64

    init(device: Int32, inode: UInt64) {
        self.device = device
        self.inode = inode
    }

    init?(_ path: String, followingLinks: Bool = true) {
        var info = stat()
        guard (followingLinks ? stat(path, &info) : lstat(path, &info)) == 0 else { return nil }
        self.init(device: info.st_dev, inode: info.st_ino)
    }
}

/// Reads the paths of `<configuration><folder>` elements, and the root element's name.
private final class SyncthingConfigReader: NSObject, XMLParserDelegate {
    var root: String?
    var paths: [String] = []
    private var depth = 0

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        depth += 1
        if depth == 1 { root = elementName }
        if depth == 2, elementName == "folder", let path = attributes["path"], !path.isEmpty { paths.append(path) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        depth -= 1
    }
}
