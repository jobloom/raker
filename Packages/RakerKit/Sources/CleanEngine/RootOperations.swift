import Darwin
import FileSystemKit
import Foundation
import Persistence
import RakerFoundation
import RakerModel
import SafetyPolicy

/// The few jobs only root can do, run as `sudo raker root …` instead of a resident helper: sizes of
/// folders a person can't read; moving items out of the system's caches and logs, or an app's launch
/// daemon or privileged helper tool, to the person's Trash; forgetting a package receipt; booting out
/// a launch daemon; flushing the DNS cache; and reindexing Spotlight.
///
/// Each operation takes only what its fixed allow-list names (`SafetyPolicy.rootTarget`), and checks
/// it twice: when the plan is made, with the safety policy and the person's own exclusions and
/// locked originals (L4, and L7 when the app handed the job over), and again on disk right before
/// acting (L5): the way to the item opened folder by folder without following a symlink, nothing
/// protected by System Integrity Protection or locked, inside it either, nothing on another volume,
/// and still the item that was checked. Items go to the person's Trash, moved by one rename that
/// never replaces anything (L6), where `raker root restore` can put them back; what can't go to a
/// Trash, such as a forgotten receipt, is recorded instead. Every result is recorded in the person's
/// journal before the next item starts, and nothing is acted on without one (L8). Tools run by
/// absolute path with argument lists, never through a shell.
///
/// The process acts as the person and becomes root only around each operation
/// (`PrivilegeSwitching`), so whatever it writes to their journal stays theirs.
public struct RootOperations: Sendable {
    public typealias Scope = SafetyPolicy.RootScope

    public let fileSystem: RootFileSystem
    public let person: RootPerson
    /// The person's Trash, where removed items go, as a path on disk.
    public let trashFolder: String
    let runner: any ProcessRunning
    let privileges: any PrivilegeSwitching
    let protection: any ProtectionReading
    let journal: (any RootJournaling)?
    let policy: SafetyPolicy
    /// Folded extensions of library packages apps manage, which no root operation takes along.
    let libraryExtensions: Set<String>
    let mountedVolumes: @Sendable () -> [MountedVolume]
    let now: @Sendable () -> Date

    /// - Parameters:
    ///   - trashFolder: The person's Trash on disk; their `~/.Trash` unless given.
    ///   - journal: The person's journal. Nothing is acted on without one; dry runs don't need it.
    ///   - policy: The safety policy with the person's home folder, exclusions, locked originals and
    ///     the data apps manage.
    public init(
        fileSystem: RootFileSystem = .system,
        person: RootPerson,
        trashFolder: String? = nil,
        runner: any ProcessRunning = ProcessRunner(),
        privileges: any PrivilegeSwitching,
        protection: any ProtectionReading = SystemProtection(),
        journal: (any RootJournaling)?,
        policy: SafetyPolicy,
        managedData: [ManagedLocation] = [],
        mountedVolumes: @escaping @Sendable () -> [MountedVolume] = MountedVolume.current,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileSystem = fileSystem
        self.person = person
        self.trashFolder = trashFolder ?? fileSystem.diskPath(person.home + "/.Trash")
        self.runner = runner
        self.privileges = privileges
        self.protection = protection
        self.journal = journal
        self.policy = policy
        libraryExtensions = Set(managedData.flatMap(\.extensions).map { name in
            (name.hasPrefix(".") ? String(name.dropFirst()) : name).lowercased()
        }.filter { !$0.isEmpty })
        self.mountedVolumes = mountedVolumes
        self.now = now
    }

    /// Whether this can change anything: acting as root is possible, and on the real disk only when
    /// the process really is root, so a test can never reach the real system folders.
    var mayAct: Bool {
        privileges.canActAsRoot && (!fileSystem.isSystem || getuid() == 0)
    }
}

// MARK: - Where root operations act

/// The disk root operations act on: the real startup disk, or, in tests, a folder that stands in for
/// its root, so `<folder>/Library/Caches` plays /Library/Caches. The allow-lists always apply to the
/// path as the root shows it.
public struct RootFileSystem: Sendable, Hashable {
    /// The real startup disk.
    public static let system = RootFileSystem(prefix: "")

    /// "" for the real disk; otherwise the folder standing in for "/", with symlinks resolved.
    public let prefix: String

    private init(prefix: String) {
        self.prefix = prefix
    }

    /// A folder that stands in for the startup disk's root, for tests.
    public init(standingInAt folder: String) throws {
        let resolved = try FileStatus.resolvedPath(folder)
        precondition(resolved != "/", "A stand-in root can't be the real one.")
        prefix = resolved
    }

    public var isSystem: Bool { prefix.isEmpty }

    /// Where a path, as the root shows it, is on disk.
    public func diskPath(_ path: String) -> String {
        prefix.isEmpty ? path : (path == "/" ? prefix : prefix + path)
    }

    /// The path as the root shows it, for a path on disk; nil when it's outside the stand-in root.
    public func rootPath(_ diskPath: String) -> String? {
        guard !prefix.isEmpty else { return diskPath }
        if diskPath == prefix { return "/" }
        guard diskPath.hasPrefix(prefix + "/") else { return nil }
        return String(diskPath.dropFirst(prefix.count))
    }
}

/// The person a root operation works for: whose Trash it moves items to, whose exclusions and locked
/// originals it keeps, and whose journal records it.
public struct RootPerson: Sendable, Hashable {
    public let uid: uid_t
    public let gid: gid_t
    public let name: String
    /// Their home folder, as the root shows it.
    public let home: String

    public init(uid: uid_t, gid: gid_t, name: String, home: String) {
        self.uid = uid
        self.gid = gid
        self.name = name
        self.home = home
    }

    /// Why the person couldn't be told.
    public enum Problem: Error, Hashable, Sendable {
        /// Running as root with neither sudo's `SUDO_UID` nor `--user`.
        case unknown
        /// No account has this user ID, or it has no home folder of its own.
        case noAccount(uid_t)
        /// Root itself: root operations always work for a person.
        case root
        /// `--user` names someone other than the person who ran sudo.
        case mismatch(sudo: uid_t, given: uid_t)
    }

    /// The account with this user ID, with a home folder of its own.
    public static func account(_ uid: uid_t) -> RootPerson? {
        var entry = passwd()
        var found: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 16_384)
        guard getpwuid_r(uid, &entry, &buffer, buffer.count, &found) == 0, found != nil,
              let directory = entry.pw_dir, let user = entry.pw_name
        else { return nil }
        let home = String(cString: directory)
        var info = stat()
        guard home.hasPrefix("/"), home != "/", lstat(home, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == uid
        else { return nil }
        return RootPerson(uid: uid, gid: entry.pw_gid, name: String(cString: user), home: home)
    }

    /// Who a root operation is for: the person who ran sudo (`SUDO_UID`); else the user ID the app
    /// passes; else, when not running as root, the person running it.
    public static func resolve(
        given: uid_t?, environment: [String: String] = ProcessInfo.processInfo.environment, realUID: uid_t = getuid(),
        account: (uid_t) -> RootPerson? = RootPerson.account
    ) -> Result<RootPerson, Problem> {
        let sudo = environment["SUDO_UID"].flatMap { uid_t($0) }
        let uid: uid_t
        if realUID != 0 {
            if let given, given != realUID { return .failure(.mismatch(sudo: realUID, given: given)) }
            uid = realUID
        } else if let sudo {
            if let given, given != sudo { return .failure(.mismatch(sudo: sudo, given: given)) }
            uid = sudo
        } else if let given {
            uid = given
        } else {
            return .failure(.unknown)
        }
        guard uid != 0 else { return .failure(.root) }
        guard let person = account(uid) else { return .failure(.noAccount(uid)) }
        return .success(person)
    }

    /// The person's Raker database, as the root shows it.
    public var database: String {
        home + "/Library/Application Support/" + AppPaths.bundleIdentifier + "/raker.sqlite"
    }
}

/// Switches between acting as the person and as root.
public protocol PrivilegeSwitching: Sendable {
    /// Whether acting as root is possible at all.
    var canActAsRoot: Bool { get }
    /// Runs `body` as root, then goes back to acting as the person.
    func asRoot<T>(_ body: () throws -> T) rethrows -> T
}

/// The process's own privileges. Under sudo, or when macOS's administrator prompt starts the CLI,
/// the process is root: it acts as the person, with their effective user and group IDs, and becomes
/// root only for the length of each operation. Otherwise it's the person already, and nothing
/// switches. User IDs are the process's, not a thread's: keep to one thread around `asRoot`.
public struct ProcessPrivileges: PrivilegeSwitching {
    private let person: (uid: uid_t, gid: gid_t)?

    private init(person: (uid: uid_t, gid: gid_t)?) {
        self.person = person
    }

    /// Starts acting as `person` when the process is root; nil when that couldn't be done. A process
    /// that isn't root gets privileges that never switch.
    public static func actingAs(_ person: RootPerson) -> ProcessPrivileges? {
        guard getuid() == 0 else { return ProcessPrivileges(person: nil) }
        guard setegid(person.gid) == 0, seteuid(person.uid) == 0, geteuid() == person.uid else { return nil }
        return ProcessPrivileges(person: (person.uid, person.gid))
    }

    public var canActAsRoot: Bool { person != nil }

    public func asRoot<T>(_ body: () throws -> T) rethrows -> T {
        guard let person else { return try body() }
        // The real user ID is root's, so the effective one can come back. Should it not, the body
        // runs as the person and macOS refuses what needs root.
        _ = seteuid(0)
        _ = setegid(0)
        defer {
            // Nothing may go on as root after the operation, writing the person's journal least of all.
            let group = setegid(person.gid)
            let user = seteuid(person.uid)
            precondition(group == 0 && user == 0 && geteuid() == person.uid, "Couldn't stop acting as root.")
        }
        return try body()
    }
}

/// Why macOS protects an item from root operations.
public enum ItemProtection: Sendable, Hashable {
    /// System Integrity Protection: the restricted flag, a data vault, or the rootless attribute.
    /// No root operation touches such an item, measuring included.
    case systemIntegrity
    /// Locked: immutable, append-only, never to be unlinked, or a firmlink. Nothing removes it.
    case locked
}

/// Reads what protects an item, from its file flags and extended attributes.
public protocol ProtectionReading: Sendable {
    /// - Parameters:
    ///   - path: The item on disk, for its extended attributes; a final symlink isn't followed.
    ///   - flags: Its `st_flags`.
    func protection(of path: String, flags: UInt32) -> ItemProtection?
}

/// What macOS itself says about an item.
public struct SystemProtection: ProtectionReading {
    public init() {}

    public func protection(of path: String, flags: UInt32) -> ItemProtection? {
        if flags & RootOperations.systemIntegrityFlags != 0
            || getxattr(path, "com.apple.rootless", nil, 0, 0, XATTR_NOFOLLOW) >= 0 {
            return .systemIntegrity
        }
        return flags & RootOperations.lockFlags != 0 ? .locked : nil
    }
}

/// A mounted volume, as reindexing Spotlight needs to know it.
public struct MountedVolume: Sendable, Hashable {
    public var path: String
    public var isLocal: Bool
    public var isReadOnly: Bool

    public init(path: String, isLocal: Bool, isReadOnly: Bool) {
        self.path = path
        self.isLocal = isLocal
        self.isReadOnly = isReadOnly
    }

    /// Every volume mounted now.
    @Sendable public static func current() -> [MountedVolume] {
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&mounts, MNT_NOWAIT)
        guard count > 0, let mounts else { return [] }
        return (0 ..< Int(count)).map { index in
            var entry = mounts[index]
            let path = withUnsafeBytes(of: &entry.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return MountedVolume(path: path, isLocal: entry.f_flags & UInt32(MNT_LOCAL) != 0,
                                 isReadOnly: entry.f_flags & UInt32(MNT_RDONLY) != 0)
        }
    }
}

// MARK: - Removing items

extension RootOperations {
    /// The flags that mean System Integrity Protection: restricted, or a data vault.
    public static let systemIntegrityFlags = UInt32(SF_RESTRICTED) | UInt32(UF_DATAVAULT)
    /// The flags that lock an item: immutable, append-only, never to be unlinked, or a firmlink.
    public static let lockFlags = UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE) | UInt32(UF_APPEND) | UInt32(SF_APPEND)
        | UInt32(SF_NOUNLINK) | UInt32(SF_FIRMLINK)
    /// The allow-listed folders that hold logs: their files may go, never the folders services write into.
    static let logFolders: Set<String> = ["/Library/Logs", "/private/var/log"]
    /// How deep inside a folder the check before moving it goes before giving up on it.
    static let deepestCheck = 200

    /// Why a root operation leaves an item where it is.
    public enum Refusal: Error, Sendable, Hashable {
        /// The allow-list refuses the path itself.
        case path(SafetyPolicy.RootRefusal)
        /// The safety policy refuses it, as it would for any cleanup.
        case policy(SafetyPolicy.Reason)
        /// The person excluded it or locked it as an original, or it's a folder holding such an item.
        case kept(SafetyPolicy.KeptItem, isInside: Bool)
        /// Data an app manages, or a folder holding some.
        case managedByApp(String)
        case missing
        /// It isn't the item that was checked: another one has its name now.
        case changed
        /// The way to it goes through a symlink.
        case symlinkOnTheWay
        /// macOS protects it, or something inside it, at this path.
        case protected(ItemProtection, path: String)
        /// It, or part of it, is on another volume than its folder.
        case otherVolume
        /// A folder in the logs, which services write into: it stays, and its files can go one by one.
        case logFolder
        /// Not the kind of item its folder may give up: a launch daemon goes only as a file, and
        /// neither it nor a helper tool as a link.
        case wrongKind
        /// Nested too deep to check everything inside.
        case tooDeep
        /// It couldn't be checked: macOS refused to let the check read it, or the disk failed.
        case unreadable(path: String, code: Int32)
        /// The person's Trash isn't there, or isn't on the item's disk.
        case trashUnavailable
        /// Not an item of the cleanup that handed the job over, still waiting for its result.
        case notWaiting
    }

    /// One item a removal takes, and what the checks found.
    public struct Removal: Sendable, Hashable {
        /// The path as given, on disk.
        public var path: String
        public var target: SafetyPolicy.RootTarget?
        /// Nil when the item may go.
        public var refusal: Refusal?
        /// Its size, once the disk was checked.
        public var size: SizeEstimate?
        /// The item that was checked, or that it must be.
        public var identity: ItemIdentity?

        public var isReady: Bool { refusal == nil }
    }

    /// What a removal did with each item.
    public struct RemovalReport: Sendable {
        public enum Problem: Error, Sendable, Hashable {
            /// Acting needs root; nothing was changed.
            case notRoot
            /// The person's journal couldn't be read or written, so nothing was changed.
            case journalUnavailable
            /// The cleanup that handed the job over isn't there, or isn't running any more.
            case cleanupNotRunning
        }

        /// The cleanup the results are recorded in.
        public var cleanupID: UUID?
        /// Each item with what happened to it: its outcome as receipts show it, and for a skipped
        /// item the refusal that says why.
        public var items: [(removal: Removal, outcome: ItemOutcome)]
        public var problem: Problem?
        /// With `bootingOut`, what stopping each launchd job whose property list went to the Trash
        /// did, by the property list's path as given.
        public var bootouts: [(path: String, report: ActionReport)] = []
    }

    /// Checks items for removal as they are now, changing nothing: the allow-lists of `scopes`, the
    /// person's rules, and the disk, read as root when that's possible. A dry run is this.
    /// - Parameter identities: The item each path must still be, in order; nil to take what's there.
    public func check(_ paths: [String], scopes: [Scope], expecting identities: [ItemIdentity?]? = nil) -> [Removal] {
        paths.enumerated().map { index, path in
            let expected = identities.flatMap { index < $0.count ? $0[index] : nil }
            return check(path, scopes: scopes, expecting: expected)
        }
    }

    private func check(_ path: String, scopes: [Scope], expecting identity: ItemIdentity?) -> Removal {
        var removal = Removal(path: path, identity: identity)
        switch plannedTarget(path, scopes: scopes) {
        case .failure(let refusal):
            removal.refusal = refusal
        case .success(let target):
            removal.target = target
            switch privileges.asRoot({ inspect(target, expecting: identity, moving: false) }) {
            case .ready(let size, let found):
                removal.size = size
                removal.identity = found
            case .refused(let refusal):
                removal.refusal = refusal
            case .moved, .failed:
                break
            }
        }
        return removal
    }

    /// What removal would take from the allow-listed folders of `scopes`: each item at the top of
    /// each folder, checked as `check` checks it. For a dry run to list. Nothing is changed.
    public func candidates(in scopes: [Scope]) -> [Removal] {
        scopes.filter(\.removes).flatMap { scope in
            scope.folders.flatMap { folder -> [Removal] in
                let names = privileges.asRoot { entryNames(of: fileSystem.diskPath(folder)) } ?? []
                return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                    .map { check(fileSystem.diskPath(folder + "/" + $0), scopes: [scope], expecting: nil) }
            }
        }
    }

    /// Moves the items to the person's Trash: each is checked again right before (L5), moved by one
    /// rename that never replaces anything (L6), and its result recorded before the next item starts
    /// (L8). Items refused before anything was asked of the disk are recorded as skipped too.
    /// - Parameters:
    ///   - handedOverBy: The cleanup the app saved, whose waiting items these are. Without it, the
    ///     removal records a cleanup of its own, as `raker clean` does.
    ///   - bootingOut: Once a launch daemon's or launch agent's property list is in the Trash, stop
    ///     the job launchd loaded from it (`bootout`), with the label read from that very file just
    ///     before it moved: only a job loaded from that path, recorded as a root action of the same
    ///     cleanup. A job loaded from anywhere else, or a property list without a label, is left alone.
    ///   - labels: For each item, in order, the label the person was shown for a launch daemon's or
    ///     agent's property list, or nil when none was. A property list shown with a label must still
    ///     give that label as it moves, or it stays where it is as changed, and only a job shown so is
    ///     ever stopped. Without labels, a job is stopped by the label its file gives as it moves, as
    ///     a person running `--bootout` in Terminal asks.
    public func remove(_ paths: [String], scopes: [Scope], expecting identities: [ItemIdentity?]? = nil,
                       handedOverBy cleanupID: UUID? = nil, bootingOut: Bool = false, labels: [String?]? = nil) -> RemovalReport {
        guard mayAct else { return RemovalReport(cleanupID: cleanupID, items: [], problem: .notRoot) }
        guard let journal else { return RemovalReport(cleanupID: cleanupID, items: [], problem: .journalUnavailable) }
        // The plan, checked as the person's rules are now (L7: whatever the app checked, this
        // process checks again itself).
        var removals = check(paths, scopes: scopes, expecting: identities)

        // Where each result goes: the waiting items of the cleanup that handed the job over, or a
        // cleanup of this removal's own, saved before anything is touched.
        let id = cleanupID ?? UUID()
        var executed: [ExecutedItem] = []
        var positions: [Int] = []
        var intent: CleanupReceipt?
        if let cleanupID {
            let receipt: CleanupReceipt?
            do { receipt = try journal.receipt(id: cleanupID) } catch {
                return RemovalReport(cleanupID: cleanupID, items: [], problem: .journalUnavailable)
            }
            guard let receipt, receipt.state == .running else {
                return RemovalReport(cleanupID: cleanupID, items: [], problem: .cleanupNotRunning)
            }
            var claimed = Set<Int>()
            for (index, removal) in removals.enumerated() {
                let position = receipt.items.indices.first { position in
                    !claimed.contains(position) && receipt.items[position].path == removal.path
                        && receipt.items[position].outcome == .interrupted && receipt.items[position].destination == .trash
                }
                if let position {
                    claimed.insert(position)
                    executed.append(receipt.items[position])
                    positions.append(position)
                } else {
                    removals[index].refusal = .notWaiting
                    executed.append(ExecutedItem(findingID: "", path: removal.path, destination: .trash,
                                                 size: SizeEstimate(logical: 0, allocated: 0, reclaimable: 0), outcome: .interrupted))
                    positions.append(-1)
                }
            }
        } else {
            executed = removals.map { removal in
                let size = removal.size ?? SizeEstimate(logical: 0, allocated: 0, reclaimable: 0)
                // Recorded by its canonical spelling, /private/var/log rather than /var/log, so putting
                // it back never goes through a symlink.
                let path = removal.target.map { fileSystem.diskPath($0.path) } ?? removal.path
                return ExecutedItem(findingID: "root:" + path, path: path, destination: .trash, size: size, outcome: .interrupted)
            }
            positions = Array(executed.indices)
            let started = now()
            let saved = CleanupReceipt(id: id, startedAt: started, finishedAt: started, items: executed,
                                       spaceBefore: try? VolumeInfo.space(containing: fileSystem.diskPath("/")),
                                       spaceAfter: nil)
            do { try journal.save(saved) } catch {
                return RemovalReport(cleanupID: nil, items: [], problem: .journalUnavailable)
            }
            intent = saved
        }

        var report = RemovalReport(cleanupID: id, items: [], problem: nil)
        var stopped = false
        var recorded = Set<Int>()
        // The launchd jobs to stop, by item: the label read from the property list as it moved, and
        // where launchd must have loaded it from.
        var stopping: [Int: (label: String, plist: String)] = [:]
        for (index, removal) in removals.enumerated() {
            var item = executed[index]
            guard positions[index] >= 0 else {
                report.items.append((removal, .skipped(.unsupported)))
                continue
            }
            if stopped {
                item.outcome = .failed(.journalUnavailable)
            } else if let refusal = removal.refusal {
                item.outcome = Self.outcome(for: refusal)
            } else if let target = removal.target {
                // Last of all, everything about the item once more, as root, and the move itself.
                let shown = Self.labelShown(at: index, in: labels)
                switch privileges.asRoot({ inspect(target, expecting: removal.identity, moving: true, labelShown: shown) }) {
                case .moved(let trashPath, let identity, _, let label):
                    item.outcome = .movedToTrash(trashPath: trashPath)
                    item.trashedIdentity = identity
                    // Only the job the person was shown, or with no labels given, the one the file named.
                    if bootingOut, target.scope.holdsLaunchJobs, let label, labels == nil || shown == .some(label) {
                        stopping[index] = (label, target.path)
                    }
                case .refused(let refusal):
                    item.outcome = Self.outcome(for: refusal)
                    removals[index].refusal = refusal
                case .failed(let failure):
                    item.outcome = .failed(failure)
                case .ready:
                    item.outcome = .interrupted
                }
            }
            executed[index] = item
            if !stopped {
                do {
                    try journal.record(item, cleanupID: id, position: positions[index])
                    recorded.insert(index)
                } catch {
                    // This result stays known here; nothing more is touched.
                    stopped = true
                    report.problem = .journalUnavailable
                }
            }
            report.items.append((removals[index], item.outcome))
            // Its property list is in the Trash and recorded there: stop what launchd loaded from it,
            // recorded before anything else is touched.
            if !stopped, let job = stopping[index] {
                let stop = bootout(job.label, dryRun: false, loadedFrom: job.plist, cleanupID: id)
                report.bootouts.append((removal.path, stop))
                if stop.journalFailed {
                    stopped = true
                    report.problem = .journalUnavailable
                }
            }
        }
        // After a journal error, try once more to record what's known, so History says which items
        // were never touched.
        for index in executed.indices where positions[index] >= 0 && !recorded.contains(index) {
            try? journal.record(executed[index], cleanupID: id, position: positions[index])
        }

        if var finished = intent {
            finished.finishedAt = now()
            finished.items = positions.indices.filter { positions[$0] >= 0 }.map { executed[$0] }
            finished.spaceAfter = try? VolumeInfo.space(containing: fileSystem.diskPath("/"))
            try? journal.finish(finished)
        }
        return report
    }

    /// The label shown for the item at `index`: nil without labels or when none was shown for it.
    static func labelShown(at index: Int, in labels: [String?]?) -> String?? {
        guard let labels else { return .none }
        return index < labels.count ? .some(labels[index]) : .some(nil)
    }

    /// The outcome a receipt shows for an item left where it was.
    static func outcome(for refusal: Refusal) -> ItemOutcome {
        switch refusal {
        case .missing: .skipped(.missing)
        case .changed, .symlinkOnTheWay: .skipped(.changedSinceScan)
        case .kept(let item, let isInside):
            switch (item.isLockedOriginal, isInside) {
            case (true, false): .skipped(.lockedOriginal)
            case (false, false): .skipped(.excluded)
            case (true, true): .skipped(.holdsLockedOriginal(path: item.path))
            case (false, true): .skipped(.holdsExcluded(path: item.path))
            }
        case .managedByApp(let app): .skipped(.managedByApp(name: app))
        case .unreadable(_, let code): code == EACCES || code == EPERM ? .failed(.permissionDenied) : .failed(.ioError(code: code))
        case .trashUnavailable: .failed(.trashUnavailable)
        case .notWaiting: .skipped(.unsupported)
        case .path, .policy, .protected, .otherVolume, .logFolder, .wrongKind, .tooDeep: .skipped(.protected)
        }
    }

    /// The target in one of `scopes`, and what the person's rules say about it. Changes nothing and
    /// reads nothing from the disk.
    func plannedTarget(_ diskPath: String, scopes: [Scope]) -> Result<SafetyPolicy.RootTarget, Refusal> {
        guard let rootPath = fileSystem.rootPath(diskPath) else { return .failure(.path(.outsideAllowList)) }
        let target: SafetyPolicy.RootTarget
        // Only the scopes that remove things take part in a removal: measuring's list is for reading.
        switch SafetyPolicy.rootTarget(rootPath, inAny: scopes.filter(\.removes)) {
        case .failure(let refusal): return .failure(.path(refusal))
        case .success(let found): target = found
        }
        // The person's own rules hold here too: what they excluded or locked, a folder holding some,
        // data an app manages, and whatever else the policy never lets a cleanup remove. Their rules
        // name places on disk, so that's what's asked about.
        let path = fileSystem.diskPath(target.path)
        switch policy.evaluate(path) {
        case .denied(.userExcluded), .denied(.lockedOriginal):
            if let item = policy.keptItem(affecting: path) { return .failure(.kept(item, isInside: false)) }
            return .failure(.policy(.userExcluded))
        case .denied(.holdsExcludedItem), .denied(.holdsLockedOriginal):
            if let item = policy.keptItem(inside: path) { return .failure(.kept(item, isInside: true)) }
            return .failure(.policy(.holdsExcludedItem))
        case .denied(let reason):
            return .failure(.policy(reason))
        case .selectionOnly(.managedByApp):
            return .failure(.managedByApp(policy.managedLocation(of: path)?.app ?? "An app"))
        case .selectionOnly(.syncedFolder):
            return .failure(.policy(.syncedFolder))
        case .allowed, .selectionOnly:
            return .success(target)
        }
    }

    // MARK: On disk

    enum Inspection {
        case ready(size: SizeEstimate, identity: ItemIdentity)
        /// For a launchd job's property list, `label` is the label it gave just before it moved.
        case moved(trashPath: String, identity: ItemIdentity, size: SizeEstimate, label: String?)
        case refused(Refusal)
        case failed(FailureReason)
    }

    /// The label of the launchd property list `name` in the open folder, read through a descriptor
    /// that's checked to be the item looked at (`being`): a regular file of at most 1 MB. Nil when it
    /// can't be read so, or gives no label launchctl could be asked about.
    static func launchLabel(in folder: Int32, named name: String, being info: stat) -> String? {
        let file = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var opened = stat()
        guard fstat(file, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
              opened.st_mode & S_IFMT == S_IFREG, opened.st_size >= 0, opened.st_size <= 1 << 20
        else { return nil }
        var data = Data(count: Int(opened.st_size))
        let count = data.withUnsafeMutableBytes { buffer in
            buffer.baseAddress.map { pread(file, $0, buffer.count, 0) } ?? 0
        }
        guard count == data.count else { return nil }
        return Launchd.label(fromPropertyList: data)
    }

    /// Opens the way to the item from its allow-listed folder, checks everything about it, and, when
    /// `moving`, moves it to the person's Trash. Run as root, so the checks see what root would act on.
    /// - Parameter labelShown: For a launch job's property list, the label the person was shown, which
    ///   it must still give as it moves; `.some(nil)` when none was shown, so any goes and no job will
    ///   be stopped; `.none` when nothing was said about labels.
    func inspect(_ target: SafetyPolicy.RootTarget, expecting identity: ItemIdentity?, moving: Bool,
                 labelShown: String?? = .none) -> Inspection {
        let below = target.componentsBelowFolder
        guard let name = below.last else { return .refused(.path(.allowListFolder)) }
        // The allow-listed folder and the folders above it are macOS's and stay, whatever their flags
        // (/Library can't be unlinked, for one); the checks start inside it.
        let folderPath = fileSystem.diskPath(target.diskFolder)
        let folder: Int32
        switch Self.openFolder(folderPath) {
        case .failure(let refusal): return .refused(refusal)
        case .success(let opened): folder = opened
        }
        var folderInfo = stat()
        guard fstat(folder, &folderInfo) == 0 else {
            let code = errno
            close(folder)
            return .refused(.unreadable(path: folderPath, code: code))
        }

        // Down to the item's own folder, each step a real folder on the same volume, unprotected.
        var parent = folder
        var parentPath = folderPath
        for component in below.dropLast() {
            // Searched, never read: only what's on the item's way is looked up.
            let next = openat(parent, component, O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let code = errno
            close(parent)
            parentPath += "/" + component
            guard next >= 0 else { return .refused(Self.refusal(opening: parentPath, code: code)) }
            parent = next
            var info = stat()
            guard fstat(parent, &info) == 0 else {
                let failure = errno
                close(parent)
                return .refused(.unreadable(path: parentPath, code: failure))
            }
            if info.st_dev != folderInfo.st_dev {
                close(parent)
                return .refused(.otherVolume)
            }
            if let protected = protection.protection(of: parentPath, flags: info.st_flags) {
                close(parent)
                return .refused(.protected(protected, path: parentPath))
            }
        }
        defer { close(parent) }

        let itemPath = parentPath + "/" + name
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return .refused(Self.refusal(looking: itemPath, code: errno))
        }
        if let identity, info.st_dev != identity.device || info.st_ino != identity.inode { return .refused(.changed) }
        guard info.st_dev == folderInfo.st_dev else { return .refused(.otherVolume) }
        let kind = info.st_mode & S_IFMT
        switch target.scope {
        case .systemCaches where Self.logFolders.contains(target.folder):
            if kind == S_IFDIR { return .refused(.logFolder) }
        case .launchDaemons, .launchAgents:
            if kind != S_IFREG { return .refused(.wrongKind) }
        case .privilegedHelpers:
            if kind != S_IFREG && kind != S_IFDIR { return .refused(.wrongKind) }
        case .systemCaches, .measure:
            break
        }
        if let protected = protection.protection(of: itemPath, flags: info.st_flags) {
            return .refused(.protected(protected, path: itemPath))
        }
        if libraryExtensions.contains(Paths.pathExtension(name)) {
            return .refused(.managedByApp(policy.managedLocation(of: itemPath)?.app ?? "An app"))
        }

        // Everything inside a folder: unprotected, on the same volume, none of it an app's library.
        var size = SizeEstimate(logical: UInt64(max(0, info.st_size)), allocated: UInt64(max(0, info.st_blocks)) * 512,
                                reclaimable: info.st_nlink > 1 ? 0 : UInt64(max(0, info.st_blocks)) * 512)
        if kind == S_IFDIR {
            let opened = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard opened >= 0 else { return .refused(Self.refusal(opening: itemPath, code: errno)) }
            defer { close(opened) }
            var check = stat()
            guard fstat(opened, &check) == 0, check.st_dev == info.st_dev, check.st_ino == info.st_ino else {
                return .refused(.changed)
            }
            var survey = Survey(device: info.st_dev, protection: protection, libraryExtensions: libraryExtensions,
                                stopsAtFirstProblem: true)
            survey.add(info)
            survey.walk(opened, path: itemPath, depth: 0)
            if let problem = survey.problem { return .refused(problem) }
            size = survey.size
        }
        let found = ItemIdentity(device: info.st_dev, inode: info.st_ino)
        guard moving else { return .ready(size: size, identity: found) }

        // The person's Trash: a real folder of theirs, on the item's volume.
        let trash: Int32
        switch Self.openFolder(trashFolder) {
        case .failure: return .refused(.trashUnavailable)
        case .success(let opened): trash = opened
        }
        defer { close(trash) }
        var trashInfo = stat()
        guard fstat(trash, &trashInfo) == 0, trashInfo.st_uid == person.uid else { return .refused(.trashUnavailable) }
        guard trashInfo.st_dev == info.st_dev else { return .refused(.trashUnavailable) }

        // A launchd job's label, from the very file that moves, so the job stopped afterwards is the
        // one it names; a file that no longer gives the label the person was shown isn't what they chose.
        let label = target.scope.holdsLaunchJobs ? Self.launchLabel(in: parent, named: name, being: info) : nil
        if target.scope.holdsLaunchJobs, case .some(.some(let shown)) = labelShown, label != shown { return .refused(.changed) }

        // One last look through the open folder, then one rename that never replaces anything.
        var last = stat()
        guard fstatat(parent, name, &last, AT_SYMLINK_NOFOLLOW) == 0 else {
            return .refused(Self.refusal(looking: itemPath, code: errno))
        }
        guard last.st_dev == info.st_dev, last.st_ino == info.st_ino else { return .refused(.changed) }
        for number in 1 ... 999 {
            let candidate = Self.numbered(name, number)
            guard candidate.utf8.count <= Int(NAME_MAX) else { break }
            if renameatx_np(parent, name, trash, candidate, UInt32(RENAME_EXCL)) == 0 {
                var moved = stat()
                let identity = fstatat(trash, candidate, &moved, AT_SYMLINK_NOFOLLOW) == 0
                    ? ItemIdentity(device: moved.st_dev, inode: moved.st_ino) : found
                return .moved(trashPath: trashFolder + "/" + candidate, identity: identity, size: size, label: label)
            }
            switch errno {
            case EEXIST: continue
            case ENOENT: return .refused(.missing)
            case EXDEV: return .refused(.otherVolume)
            case EACCES, EPERM: return .failed(.permissionDenied)
            case let code: return .failed(.ioError(code: code))
            }
        }
        return .failed(.trashUnavailable)
    }

    /// "report.pdf" for 1, "report 2.pdf" for 2, as the Trash names a second item with a taken name.
    static func numbered(_ name: String, _ number: Int) -> String {
        guard number > 1 else { return name }
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "\(name) \(number)" }
        return "\(name[..<dot]) \(number)\(name[dot...])"
    }

    /// Opens a folder from "/", one component at a time, never through a symlink.
    /// - Parameter reading: Opens the folder itself to list it; otherwise only to look items up in
    ///   it and move them there, which is all a move into the person's Trash needs of macOS.
    static func openFolder(_ path: String, reading: Bool = false) -> Result<Int32, Refusal> {
        let components = path.split(separator: "/").map(String.init)
        guard path.hasPrefix("/"), !components.contains("."), !components.contains("..") else {
            return .failure(.path(.notPlain))
        }
        var folder = open("/", (components.isEmpty && reading ? O_RDONLY : O_SEARCH) | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { return .failure(.unreadable(path: "/", code: errno)) }
        var walked = ""
        for (index, component) in components.enumerated() {
            let access = index == components.count - 1 && reading ? O_RDONLY : O_SEARCH
            let next = openat(folder, component, access | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let code = errno
            close(folder)
            walked += "/" + component
            guard next >= 0 else { return .failure(refusal(opening: walked, code: code)) }
            folder = next
        }
        return .success(folder)
    }

    static func refusal(opening path: String, code: Int32) -> Refusal {
        switch code {
        case ELOOP, ENOTDIR: .symlinkOnTheWay
        default: refusal(looking: path, code: code)
        }
    }

    /// Why an item couldn't be looked at. In the system's folders, macOS refusing even root
    /// (`EPERM`) is System Integrity Protection, as for a data vault; permissions (`EACCES`) only
    /// keep out someone who isn't root.
    static func refusal(looking path: String, code: Int32) -> Refusal {
        switch code {
        case ENOENT: .missing
        case EPERM: .protected(.systemIntegrity, path: path)
        default: .unreadable(path: path, code: code)
        }
    }

    /// The names in a folder on disk, opened without following a symlink; nil when it can't be read.
    func entryNames(of path: String) -> [String]? {
        guard case .success(let folder) = Self.openFolder(path, reading: true) else { return nil }
        defer { close(folder) }
        return Survey.names(in: folder)
    }
}

/// Walks a folder through open descriptors, never following a symlink: adds up what it holds, and
/// notes what keeps it from being moved or read.
struct Survey {
    let device: dev_t
    let protection: any ProtectionReading
    let libraryExtensions: Set<String>
    /// For a removal, the first problem ends the walk; measuring goes on around it.
    let stopsAtFirstProblem: Bool

    private(set) var logical: UInt64 = 0
    private(set) var allocated: UInt64 = 0
    private(set) var reclaimable: UInt64 = 0
    private(set) var items = 0
    /// Folders that couldn't be read, or that macOS protects and were left unread.
    private(set) var unread = 0
    private(set) var problem: RootOperations.Refusal?
    private var linked = Set<UInt64>()

    init(device: dev_t, protection: any ProtectionReading, libraryExtensions: Set<String>, stopsAtFirstProblem: Bool) {
        self.device = device
        self.protection = protection
        self.libraryExtensions = libraryExtensions
        self.stopsAtFirstProblem = stopsAtFirstProblem
    }

    var size: SizeEstimate { SizeEstimate(logical: logical, allocated: allocated, reclaimable: reclaimable) }
    var isPartial: Bool { unread > 0 }

    mutating func add(_ info: stat) {
        items += 1
        guard info.st_mode & S_IFMT != S_IFDIR else { return }
        let blocks = UInt64(max(0, info.st_blocks)) * 512
        if info.st_nlink > 1 {
            // A hard-linked file counts once, and never as space its removal frees.
            guard linked.insert(UInt64(info.st_ino)).inserted else { return }
        } else {
            reclaimable &+= blocks
        }
        logical &+= UInt64(max(0, info.st_size))
        allocated &+= blocks
    }

    private mutating func note(_ found: RootOperations.Refusal) {
        if problem == nil { problem = found }
    }

    private var isDone: Bool { stopsAtFirstProblem && problem != nil }

    /// Adds up what's inside the open folder `directory`.
    mutating func walk(_ directory: Int32, path: String, depth: Int) {
        guard !isDone else { return }
        guard depth < RootOperations.deepestCheck else {
            note(.tooDeep)
            unread += 1
            return
        }
        guard let names = Self.names(in: directory) else {
            note(RootOperations.refusal(looking: path, code: errno))
            unread += 1
            return
        }
        for name in names {
            guard !isDone else { return }
            let entryPath = path + "/" + name
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                note(RootOperations.refusal(looking: entryPath, code: errno))
                unread += 1
                continue
            }
            if libraryExtensions.contains(Paths.pathExtension(name)) { note(.managedByApp("An app")) }
            let isFolder = info.st_mode & S_IFMT == S_IFDIR
            if let protected = protection.protection(of: entryPath, flags: info.st_flags) {
                note(.protected(protected, path: entryPath))
                // macOS keeps root out of a protected folder too: it's left unread.
                if protected == .systemIntegrity, isFolder {
                    unread += 1
                    continue
                }
            }
            add(info)
            guard isFolder else { continue }
            // Another volume mounted inside isn't part of it, and isn't read.
            guard info.st_dev == device else {
                note(.otherVolume)
                continue
            }
            let child = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else {
                note(RootOperations.refusal(opening: entryPath, code: errno))
                unread += 1
                continue
            }
            walk(child, path: entryPath, depth: depth + 1)
            close(child)
        }
    }

    /// The names in an open folder, without "." and ".."; nil, with errno set, when it can't be read.
    static func names(in directory: Int32) -> [String]? {
        let copy = dup(directory)
        guard copy >= 0, let stream = fdopendir(copy) else {
            let code = errno
            if copy >= 0 { close(copy) }
            errno = code
            return nil
        }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                String(decoding: raw.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != ".", name != ".." { names.append(name) }
        }
        return names
    }
}

// MARK: - Measuring

extension RootOperations {
    /// The size of a folder root can read, or why it wasn't measured.
    public struct Measurement: Sendable, Hashable {
        public var path: String
        public var size: SizeEstimate?
        /// Files and folders inside, the folder itself included.
        public var items: Int
        /// Folders inside that couldn't be read, by root either, such as ones macOS protects: the
        /// size is a lower bound.
        public var unreadFolders: Int
        public var refusal: Refusal?

        public var isPartial: Bool { unreadFolders > 0 }
    }

    /// Sizes of folders a person can't read, read as root: only in the measuring allow-list, never
    /// through a symlink, never into another volume or into what System Integrity Protection keeps.
    /// Reads metadata only, and changes nothing, so nothing is recorded.
    public func measure(_ paths: [String]) -> [Measurement] {
        paths.map { path in
            var measurement = Measurement(path: path, size: nil, items: 0, unreadFolders: 0, refusal: nil)
            guard let rootPath = fileSystem.rootPath(path) else {
                measurement.refusal = .path(.outsideAllowList)
                return measurement
            }
            switch SafetyPolicy.rootTarget(rootPath, in: .measure) {
            case .failure(let refusal):
                measurement.refusal = .path(refusal)
            case .success(let target):
                privileges.asRoot { measure(target, into: &measurement) }
            }
            return measurement
        }
    }

    private func measure(_ target: SafetyPolicy.RootTarget, into measurement: inout Measurement) {
        // From the allow-listed folder down: no symlink on the way, nothing System Integrity
        // Protection keeps. The folders above it are macOS's, whatever their flags.
        var walked = fileSystem.diskPath(target.diskFolder)
        var parent: Int32
        switch Self.openFolder(walked, reading: true) {
        case .failure(let refusal):
            measurement.refusal = refusal
            return
        case .success(let opened):
            parent = opened
        }
        defer { close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0 else {
            measurement.refusal = .unreadable(path: walked, code: errno)
            return
        }
        if protection.protection(of: walked, flags: info.st_flags) == .systemIntegrity {
            measurement.refusal = .protected(.systemIntegrity, path: walked)
            return
        }
        let below = target.componentsBelowFolder
        for (index, component) in below.enumerated() {
            walked += "/" + component
            guard fstatat(parent, component, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                measurement.refusal = Self.refusal(looking: walked, code: errno)
                return
            }
            if info.st_mode & S_IFMT == S_IFLNK {
                measurement.refusal = .symlinkOnTheWay
                return
            }
            if protection.protection(of: walked, flags: info.st_flags) == .systemIntegrity {
                measurement.refusal = .protected(.systemIntegrity, path: walked)
                return
            }
            guard info.st_mode & S_IFMT == S_IFDIR else {
                // A file is measured as it is; a file on the way means the path isn't there.
                if index == below.count - 1 { break }
                measurement.refusal = .missing
                return
            }
            let next = openat(parent, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else {
                measurement.refusal = Self.refusal(opening: walked, code: errno)
                return
            }
            close(parent)
            parent = next
        }
        var survey = Survey(device: info.st_dev, protection: protection, libraryExtensions: [], stopsAtFirstProblem: false)
        survey.add(info)
        if info.st_mode & S_IFMT == S_IFDIR { survey.walk(parent, path: walked, depth: 0) }
        measurement.size = survey.size
        measurement.items = survey.items
        measurement.unreadFolders = survey.unread
    }
}

// MARK: - Receipts, daemons, DNS and Spotlight

extension RootOperations {
    static let pkgutil = "/usr/sbin/pkgutil"
    static let launchctl = "/bin/launchctl"
    static let dscacheutil = "/usr/bin/dscacheutil"
    static let killall = "/usr/bin/killall"
    static let mdutil = "/usr/bin/mdutil"

    /// What a root action did, or would do.
    public struct ActionReport: Sendable, Hashable {
        public enum Outcome: Sendable, Hashable {
            /// A dry run: it would run these commands.
            case wouldRun(String)
            case refused(String)
            case done(String)
            /// There was nothing to do.
            case skipped(String)
            case failed(String)
            /// It ran, but its result couldn't be recorded: Raker stopped there.
            case notRecorded(String)
        }

        public var operation: RootActionRecord.Operation
        public var target: String?
        public var outcome: Outcome
        /// The commands it ran, or would run, each by absolute path with its arguments.
        public var commands: [ProcessRunner.Command]
        /// The person's journal couldn't record it, before or after it ran: whatever comes next
        /// stops there.
        public var journalFailed = false

        public init(operation: RootActionRecord.Operation, target: String?, outcome: Outcome,
                    commands: [ProcessRunner.Command]) {
            self.operation = operation
            self.target = target
            self.outcome = outcome
            self.commands = commands
        }
    }

    /// Forgets a package's receipt with `pkgutil --forget`, after recording what the receipt said:
    /// its version, where it installed and when. The files it installed stay. Apple's packages are
    /// never forgotten.
    public func forgetReceipt(_ packageID: String, dryRun: Bool, cleanupID: UUID? = nil) -> ActionReport {
        var report = ActionReport(operation: .forgetReceipt, target: packageID, outcome: .refused(""), commands: [])
        guard Self.isPackageID(packageID) else {
            report.outcome = .refused("“\(packageID)” isn't a package ID, such as com.example.app.pkg")
            return report
        }
        guard !packageID.lowercased().hasPrefix("com.apple.") else {
            report.outcome = .refused("it's Apple's own package, which macOS keeps track of")
            return report
        }
        let info = ProcessRunner.Command(Self.pkgutil, ["--pkg-info-plist", packageID], timeout: .seconds(30))
        guard let output = privileges.asRoot({ try? runner.run(info) }), output.succeeded else {
            report.outcome = .refused("no package with that ID is installed on this Mac")
            return report
        }
        let details = Self.receiptDetails(output.standardOutput)
        let forget = ProcessRunner.Command(Self.pkgutil, ["--forget", packageID], timeout: .seconds(60))
        report.commands = [forget]
        if dryRun {
            report.outcome = .wouldRun(details)
            return report
        }
        return run(report, commands: [forget], detail: details, cleanupID: cleanupID)
    }

    /// Stops a launchd job now, with `launchctl bootout`: a daemon launchd loaded from
    /// /Library/LaunchDaemons, in the system domain, or an agent for every user loaded from
    /// /Library/LaunchAgents, in the person's own session (`gui/<uid>`). Never Apple's, and never a
    /// job loaded from anywhere else. Its property list stays where it is.
    /// - Parameter plist: The property list, as the root shows it, that launchd must have loaded the
    ///   job from: the one the person saw, or the one a removal just moved to the Trash. Without it,
    ///   any in those two folders will do.
    public func bootout(_ label: String, dryRun: Bool, loadedFrom plist: String? = nil, cleanupID: UUID? = nil) -> ActionReport {
        var report = ActionReport(operation: .bootoutDaemon, target: label, outcome: .refused(""), commands: [])
        guard Self.isLabel(label) else {
            report.outcome = .refused("“\(label)” isn't a launchd label")
            return report
        }
        guard !label.lowercased().hasPrefix("com.apple.") else {
            report.outcome = .refused("it's Apple's own, which macOS manages")
            return report
        }
        if let plist, case .failure = SafetyPolicy.rootTarget(plist, inAny: [Scope.launchDaemons, .launchAgents]) {
            report.outcome = .refused("only a job loaded from /Library/LaunchDaemons or /Library/LaunchAgents is stopped")
            return report
        }
        // A daemon is in the system domain; an agent for every user in each person's session, here
        // only the person's own.
        let places: [(service: String, scope: Scope, folder: String)] = [
            ("system/" + label, .launchDaemons, "/Library/LaunchDaemons"),
            ("gui/\(person.uid)/" + label, .launchAgents, "/Library/LaunchAgents"),
        ]
        for place in places {
            let print = ProcessRunner.Command(Self.launchctl, ["print", place.service], timeout: .seconds(15))
            guard let output = privileges.asRoot({ try? runner.run(print) }), output.succeeded else { continue }
            let service = Launchd.service(fromPrint: output.text)
            // launchctl printed nothing about it: it isn't there.
            guard !service.fields.isEmpty else { continue }
            // launchd says which property list it loaded the job from; only that folder is allowed.
            guard let path = service.path, case .success = SafetyPolicy.rootTarget(path, in: place.scope) else {
                report.outcome = .refused("launchd didn't load it from \(place.folder)")
                return report
            }
            if let plist, !Launchd.isSameJobFile(path, plist) {
                report.outcome = .refused("launchd loaded it from \(path), not \(plist)")
                return report
            }
            let bootout = ProcessRunner.Command(Self.launchctl, ["bootout", place.service], timeout: .seconds(30))
            report.commands = [bootout]
            let detail = "loaded from \(path)" + (place.scope == .launchAgents ? " in \(person.name)'s session" : "")
            if dryRun {
                report.outcome = .wouldRun(detail)
                return report
            }
            return run(report, commands: [bootout], detail: detail, cleanupID: cleanupID) { output in
                // A job that's gone after the command is booted out, whatever launchctl answered.
                output.succeeded || privileges.asRoot({ try? runner.run(print) })?.succeeded == false
            }
        }
        report.outcome = .skipped("it isn't loaded")
        return report
    }

    /// Empties the DNS cache: `dscacheutil -flushcache`, then `killall -HUP mDNSResponder`.
    public func flushDNS(dryRun: Bool) -> ActionReport {
        let commands = [
            ProcessRunner.Command(Self.dscacheutil, ["-flushcache"], timeout: .seconds(30)),
            ProcessRunner.Command(Self.killall, ["-HUP", "mDNSResponder"], timeout: .seconds(30)),
        ]
        let report = ActionReport(operation: .flushDNS, target: nil, outcome: .wouldRun("the DNS cache"), commands: commands)
        return dryRun ? report : run(report, commands: commands, detail: "the DNS cache", cleanupID: nil)
    }

    /// Erases a volume's Spotlight index and builds it again, with `mdutil -E`: the startup disk
    /// ("/"), or another local disk mounted in /Volumes that can be written to.
    public func reindexSpotlight(volume: String, dryRun: Bool) -> ActionReport {
        var report = ActionReport(operation: .reindexSpotlight, target: volume, outcome: .refused(""), commands: [])
        let components = volume.split(separator: "/")
        guard volume.hasPrefix("/"), !components.contains("."), !components.contains(".."),
              let canonical = PathCanonicalizer.canonicalize(volume)
        else {
            report.outcome = .refused("“\(volume)” isn't a volume's path, such as / or /Volumes/Backup")
            return report
        }
        let isStartupDisk = canonical == "/"
        let mounted = mountedVolumes().first { $0.path == canonical }
        guard isStartupDisk || (canonical.hasPrefix("/Volumes/") && canonical.split(separator: "/").count == 2
                                && mounted.map { $0.isLocal && !$0.isReadOnly } == true)
        else {
            report.outcome = .refused("only the startup disk (/) or a local disk mounted in /Volumes can be reindexed")
            return report
        }
        report.target = canonical
        let erase = ProcessRunner.Command(Self.mdutil, ["-E", canonical], timeout: .seconds(60))
        report.commands = [erase]
        let detail = isStartupDisk ? "the startup disk's index" : "the index of \(canonical)"
        if dryRun {
            report.outcome = .wouldRun(detail)
            return report
        }
        return run(report, commands: [erase], detail: detail, cleanupID: nil)
    }

    /// Records the action as started, runs its commands as root, and records how it ended. Nothing
    /// runs without the journal.
    private func run(_ report: ActionReport, commands: [ProcessRunner.Command], detail: String, cleanupID: UUID?,
                     succeeded: (ProcessRunner.Output) -> Bool = { $0.succeeded }) -> ActionReport {
        var report = report
        guard mayAct else {
            report.outcome = .refused("it needs root: run it with sudo")
            return report
        }
        guard let journal else {
            report.outcome = .refused("Raker's history couldn't be opened, so nothing was run")
            report.journalFailed = true
            return report
        }
        var record = RootActionRecord(operation: report.operation, target: report.target, startedAt: now(), detail: detail,
                                      cleanupID: cleanupID)
        do { try journal.beginRootAction(record) } catch {
            report.outcome = .refused("Raker's history couldn't be saved, so nothing was run")
            report.journalFailed = true
            return report
        }
        var problems: [String] = []
        for command in commands {
            do {
                let output = try privileges.asRoot { try runner.run(command) }
                if !succeeded(output) { problems.append(Self.describe(output, of: command)) }
            } catch {
                problems.append("\(Paths.lastComponent(command.executable)) couldn't be run")
            }
        }
        record.finishedAt = now()
        record.outcome = problems.isEmpty ? .done : .failed
        record.detail = problems.isEmpty ? detail : ([detail] + problems).joined(separator: "; ")
        let text = record.detail ?? detail
        do { try journal.finishRootAction(record) } catch {
            report.outcome = .notRecorded(text)
            report.journalFailed = true
            return report
        }
        report.outcome = problems.isEmpty ? .done(text) : .failed(text)
        return report
    }

    static func describe(_ output: ProcessRunner.Output, of command: ProcessRunner.Command) -> String {
        let tool = Paths.lastComponent(command.executable)
        let said = String(decoding: output.standardError.isEmpty ? output.standardOutput : output.standardError, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if output.timedOut { return "\(tool) ran out of time" }
        switch output.termination {
        case .exited(let status): return "\(tool) stopped with status \(status)" + (said.isEmpty ? "" : ": \(said.prefix(300))")
        case .signaled(let signal): return "\(tool) was stopped by signal \(signal)"
        }
    }

    /// A package ID pkgutil can be asked about: letters, digits, dots, hyphens, underscores and plus
    /// signs, with a dot, starting with a letter or digit, never `..`.
    static func isPackageID(_ id: String) -> Bool {
        guard let first = id.unicodeScalars.first, id.utf8.count <= 255, id.contains("."), !id.contains("..") else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-+")
        return CharacterSet.alphanumerics.contains(first) && first.isASCII
            && id.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// A label launchctl can be asked about as one service (`Launchd.isLabel`).
    static func isLabel(_ label: String) -> Bool {
        Launchd.isLabel(label)
    }

    /// The property list `launchctl print` says it loaded a service from: the `path = …` line of the
    /// service's own block, never a socket's or another nested block's.
    static func loadedPath(_ text: String) -> String? {
        Launchd.service(fromPrint: text).path
    }

    /// What a receipt says about its package, from `pkgutil --pkg-info-plist`: version, where it
    /// installed and when.
    static func receiptDetails(_ plist: Data) -> String {
        guard let info = (try? PropertyListSerialization.propertyList(from: plist, format: nil)) as? [String: Any] else {
            return "the receipt"
        }
        var parts: [String] = []
        if let version = info["pkg-version"] as? String { parts.append("version \(version)") }
        if let location = info["install-location"] as? String {
            let volume = (info["volume"] as? String) ?? "/"
            parts.append("installed in \(volume == "/" ? "" : volume)\(location.hasPrefix("/") ? location : "/" + location)")
        }
        if let time = info["install-time"] as? Int {
            let formatter = ISO8601DateFormatter()
            parts.append("on \(formatter.string(from: Date(timeIntervalSince1970: TimeInterval(time))))")
        }
        return parts.isEmpty ? "the receipt" : "the receipt of " + parts.joined(separator: ", ")
    }
}

// MARK: - Putting items back

extension RootOperations {
    /// What putting a cleanup's items back as root did.
    public struct RestoreReport: Sendable {
        public enum Problem: Error, Sendable, Hashable {
            case notRoot
            case journalUnavailable
            case noSuchCleanup
            case cleanupRunning
        }

        public var items: [(item: ExecutedItem, outcome: Result<String, RestoreRefusal>)]
        public var problem: Problem?
    }

    public enum RestoreRefusal: Error, Sendable, Equatable {
        /// It went somewhere no root operation removes from.
        case notFromAllowList
        /// The journal says it's somewhere other than directly in the person's Trash, or doesn't know
        /// which item it is there.
        case notInPersonsTrash
        case put(PutBack.Failure)
    }

    /// Puts back what a root removal moved to the person's Trash: to where each item was, never over
    /// anything, only into the allow-listed folders, and only the item the journal recorded.
    /// - Parameter dryRun: Says what it would put back, and changes nothing.
    public func restore(cleanupID: UUID, dryRun: Bool) -> RestoreReport {
        guard dryRun || mayAct else { return RestoreReport(items: [], problem: .notRoot) }
        guard let journal else { return RestoreReport(items: [], problem: .journalUnavailable) }
        let receipt: CleanupReceipt
        do {
            guard let found = try journal.receipt(id: cleanupID) else { return RestoreReport(items: [], problem: .noSuchCleanup) }
            receipt = found
        } catch {
            return RestoreReport(items: [], problem: .journalUnavailable)
        }
        guard receipt.state != .running else { return RestoreReport(items: [], problem: .cleanupRunning) }
        var report = RestoreReport(items: [], problem: nil)
        for item in receipt.items where item.isRestorable {
            guard case .movedToTrash(let trashPath) = item.outcome else { continue }
            guard let rootPath = fileSystem.rootPath(item.path),
                  case .success(let target) = SafetyPolicy.rootTarget(rootPath, inAny: Scope.removal)
            else {
                report.items.append((item, .failure(.notFromAllowList)))
                continue
            }
            guard let identity = item.trashedIdentity, (trashPath as NSString).deletingLastPathComponent == trashFolder else {
                report.items.append((item, .failure(.notInPersonsTrash)))
                continue
            }
            let destination = fileSystem.diskPath(target.path)
            if dryRun {
                report.items.append((item, .success(destination)))
                continue
            }
            let moved = privileges.asRoot {
                PutBack.move(trashPath, expecting: identity, toFolder: (destination as NSString).deletingLastPathComponent,
                             name: Paths.lastComponent(destination), creatingFolder: true)
            }
            switch moved {
            case .success(let path):
                try? journal.markRestored(itemID: item.id, at: now(), to: path == item.path ? nil : path)
                report.items.append((item, .success(path)))
            case .failure(let failure):
                report.items.append((item, .failure(.put(failure))))
            }
        }
        return report
    }
}

// MARK: - The app's side: handing a job to `raker root` through macOS's administrator prompt

extension RootOperations {
    /// Whether removing the item needs an administrator: it's in a folder a root removal may act on,
    /// and the person can't remove it themselves, because it isn't theirs or its folder doesn't let
    /// them. Reads the item and its folder without following a symlink.
    public static func needsAdministrator(_ diskPath: String, fileSystem: RootFileSystem = .system,
                                          personUID: uid_t = getuid()) -> Bool {
        guard let rootPath = fileSystem.rootPath(diskPath) else { return false }
        switch SafetyPolicy.rootTarget(rootPath, inAny: Scope.removal) {
        case .success, .failure(.notDirectlyInside), .failure(.notPropertyList), .failure(.applesOwn):
            break
        case .failure:
            return false
        }
        var item = stat()
        var folder = stat()
        guard lstat(diskPath, &item) == 0, lstat((diskPath as NSString).deletingLastPathComponent, &folder) == 0 else {
            return false
        }
        let folderLetsPerson = folder.st_uid == personUID || folder.st_mode & S_IWOTH != 0
        return item.st_uid != personUID || !folderLetsPerson
    }

    /// Why root operations will leave an item the app would hand them, from its path and its kind:
    /// nil when they'd take it, as far as can be told without root. They check everything again
    /// themselves, on disk, before anything is done.
    public static func refusalBeforeHandingOver(_ diskPath: String, fileSystem: RootFileSystem = .system) -> Refusal? {
        guard let rootPath = fileSystem.rootPath(diskPath) else { return .path(.outsideAllowList) }
        switch SafetyPolicy.rootTarget(rootPath, inAny: Scope.removal) {
        case .failure(let refusal):
            return .path(refusal)
        case .success(let target):
            var info = stat()
            // An item that can't be looked at is for the checks to name.
            guard lstat(diskPath, &info) == 0 else { return nil }
            let kind = info.st_mode & S_IFMT
            switch target.scope {
            case .systemCaches where logFolders.contains(target.folder): return kind == S_IFDIR ? .logFolder : nil
            case .launchDaemons, .launchAgents: return kind == S_IFREG ? nil : .wrongKind
            case .privilegedHelpers: return kind == S_IFREG || kind == S_IFDIR ? nil : .wrongKind
            case .systemCaches, .measure: return nil
            }
        }
    }
}

/// Root removals the app hands to `raker root remove`: a cleanup's waiting items, each with the
/// device and inode the scan saw, for the person whose journal holds the cleanup.
public struct RootJob: Sendable, Hashable {
    public struct Item: Sendable, Hashable {
        /// The item's path on disk.
        public var path: String
        public var identity: ItemIdentity
        /// For a launch daemon's or agent's property list, the label the person was shown: it must
        /// still give it, and only its job is stopped. Nil when none was shown.
        public var label: String?

        public init(path: String, identity: ItemIdentity, label: String? = nil) {
            self.path = path
            self.identity = identity
            self.label = label
        }
    }

    public var cleanupID: UUID
    public var personUID: uid_t
    public var items: [Item]
    /// Stop the launchd job each launch daemon's or agent's property list among the items names, once
    /// it's in the Trash (`raker root remove --bootout`): removing a job's property list through the
    /// app removes the job, not just what starts it next time.
    public var bootsOutJobs: Bool

    public init(cleanupID: UUID, personUID: uid_t, items: [Item], bootsOutJobs: Bool = true) {
        self.cleanupID = cleanupID
        self.personUID = personUID
        self.items = items
        self.bootsOutJobs = bootsOutJobs
    }

    /// The command's arguments after `raker`: one argument each, never joined into a line.
    public var arguments: [String] {
        Self.arguments(personUID: personUID, cleanup: cleanupID.uuidString, items: items, bootsOutJobs: bootsOutJobs)
    }

    static func arguments(personUID: uid_t, cleanup: String, items: [Item], bootsOutJobs: Bool) -> [String] {
        var arguments = ["root", "remove", "--yes", "--user", String(personUID), "--cleanup", cleanup]
        if bootsOutJobs { arguments.append("--bootout") }
        for item in items {
            arguments += ["--identity", "\(item.identity.device):\(item.identity.inode)"]
        }
        // The labels shown, one per item, "-" where none was: with them, root stops only the jobs
        // shown with a label, never one whose property list came from another list.
        if bootsOutJobs || items.contains(where: { $0.label != nil }) {
            for item in items { arguments += ["--label", item.label ?? "-"] }
        }
        return arguments + ["--"] + items.map(\.path)
    }

    /// The command as Terminal would take it, each argument quoted, for showing the person exactly
    /// what runs. `cleanup` stands in for the cleanup's ID before it has one.
    public func commandLine(executable: String, cleanup: String? = nil) -> String {
        ([executable] + Self.arguments(personUID: personUID, cleanup: cleanup ?? cleanupID.uuidString, items: items,
                                       bootsOutJobs: bootsOutJobs))
            .map(Self.quoted).joined(separator: " ")
    }

    /// One argument for the shell, quoted only when it needs to be.
    static func quoted(_ argument: String) -> String {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:=+@%,")
        if !argument.isEmpty, argument.unicodeScalars.allSatisfy(plain.contains) { return argument }
        return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// How handing a job to an administrator went.
public enum AdministratorRun: Sendable, Hashable {
    /// The command ran as root and exited; what it did with each item is in the journal.
    case ran(succeeded: Bool, message: String)
    /// The person cancelled macOS's password prompt, so nothing ran.
    case cancelled
    /// It couldn't be asked for at all, so nothing ran.
    case unavailable(String)

    /// Whether the command can't have run, so no item was touched.
    public var nothingRan: Bool {
        switch self {
        case .ran: false
        case .cancelled, .unavailable: true
        }
    }
}

/// Runs root jobs for the app. Tests use a fake that runs `RootOperations` in a folder standing in
/// for the disk.
public protocol AdministratorRunning: Sendable {
    func run(_ job: RootJob) -> AdministratorRun
}

/// Runs the app's own `raker` as root through macOS's administrator prompt, the same password
/// dialog Finder uses, with `do shell script … with administrator privileges`. The script is
/// fixed: the command comes in as `osascript`'s arguments, each passed through `quoted form of`,
/// so nothing in a path is ever read as part of the command.
public struct AdministratorPrompt: AdministratorRunning {
    /// The `raker` to run: the one inside the app.
    public let executable: String
    private let runner: any ProcessRunning
    /// How long the prompt and the command may take together.
    static let timeout: Duration = .seconds(15 * 60)
    static let osascript = "/usr/bin/osascript"

    public init(executable: String, runner: any ProcessRunning = ProcessRunner()) {
        self.executable = executable
        self.runner = runner
    }

    /// The prompt for the app's own `raker`, in `Contents/Helpers`; nil when the app doesn't have it,
    /// as when it's run from the build folder.
    public static func forThisApp(bundle: Bundle = .main) -> AdministratorPrompt? {
        let cli = bundle.bundleURL.appendingPathComponent("Contents/Helpers/raker").path
        guard bundle.bundleURL.pathExtension == "app", access(cli, X_OK) == 0 else { return nil }
        return AdministratorPrompt(executable: cli)
    }

    public func run(_ job: RootJob) -> AdministratorRun {
        let count = job.items.count
        let prompt = "Raker needs an administrator’s password to move \(count) item\(count == 1 ? "" : "s") "
            + "from system folders to your Trash."
        return runCommand(job.arguments, prompt: prompt).run
    }

    /// Runs `raker` with these arguments as root, after macOS asks for an administrator's password
    /// with `prompt`, and returns what it printed. For any root operation the app needs, such as
    /// measuring root-only folders with `root measure --json`.
    public func runCommand(_ arguments: [String], prompt: String) -> (run: AdministratorRun, output: String) {
        let command = Self.osascriptCommand(arguments: [executable] + arguments, prompt: prompt, privileged: true)
        let output: ProcessRunner.Output
        do {
            output = try runner.run(command)
        } catch {
            return (.unavailable("osascript couldn't be run"), "")
        }
        let said = String(decoding: output.standardError, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if output.succeeded { return (.ran(succeeded: true, message: said), output.text) }
        // AppleScript's "User canceled." is error -128: the prompt was dismissed, nothing ran.
        if said.contains("(-128)") { return (.cancelled, "") }
        if output.timedOut { return (.ran(succeeded: false, message: "It ran out of time."), output.text) }
        return (.ran(succeeded: false, message: said), output.text)
    }

    /// The `osascript` command: a fixed script, then `--`, the prompt and the command's arguments.
    /// Without `privileged` the script runs the command as the person, which only tests use.
    static func osascriptCommand(arguments: [String], prompt: String, privileged: Bool) -> ProcessRunner.Command {
        let run = privileged
            ? "do shell script theCommand with prompt thePrompt with administrator privileges without altering line endings"
            : "do shell script theCommand without altering line endings"
        let script = [
            "on run argv",
            "set thePrompt to item 1 of argv",
            "set theCommand to \"\"",
            "repeat with i from 2 to count of argv",
            "set theCommand to theCommand & quoted form of (item i of argv) & \" \"",
            "end repeat",
            run,
            "end run",
        ]
        return ProcessRunner.Command(osascript, script.flatMap { ["-e", $0] } + ["--", prompt] + arguments, timeout: timeout)
    }
}
