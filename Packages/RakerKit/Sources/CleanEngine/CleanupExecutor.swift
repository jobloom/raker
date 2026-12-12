import FileSystemKit
import Foundation
import Persistence
import RakerFoundation
import RakerModel
import SafetyPolicy

/// Runs cleanup plans: the only code in Raker that removes anything.
///
/// Every item is checked again just before acting: the safety policy with the person's
/// exclusions and locked originals as they are at that moment, that it's still the same item the
/// scan saw (device, inode, and for files size and modification time), that what its list noted
/// about it still holds (`ItemWitness`, such as a backup's Status.plist or a launch job's program),
/// that it isn't now a symlink, and that apps that use it have quit. Nothing the person excluded or locked goes, and
/// no folder holding some does either, however the rule names it. Data an app manages, such as
/// its library, and a folder holding some, goes only when the person confirmed that, and never
/// while the app runs. Items that fail a check are skipped with a reason and the rest of the plan
/// continues. The journal is the exception: nothing is removed unless it can be recorded, and a
/// journal error stops the plan.
///
/// An item in a system folder a root operation may act on, such as /Library/Caches, that the person
/// can't remove themselves needs an administrator. Those wait until the person's own items are done,
/// pass the same checks, and then go to `raker root remove` in one job, after one password prompt
/// (`AdministratorRunning`); it checks each one again itself and commits each result to the journal,
/// which is where the receipt reads them from.
public struct CleanupExecutor: Sendable {
    public struct Progress: Sendable, Hashable {
        public var completed: Int
        public var total: Int
        public var currentPath: String?
    }

    private let homeDirectory: String
    private let exclusions: [String]
    private let lockedOriginals: [String]
    private let managedData: [ManagedLocation]
    /// The library packages and catalog files apps manage, by extension, to find in a folder.
    private let libraryNames: ExtensionMatcher
    private let currentRules: (@Sendable () throws -> [UserRule])?
    private let trash: any TrashService
    private let apps: any AppDirectory
    private let journal: (any CleanupJournaling)?
    private let volumePath: String
    private let now: @Sendable () -> Date
    private let cloudFiles: any CloudFileChecking
    private let administrator: (any AdministratorRunning)?
    private let rootFileSystem: RootFileSystem
    private let personUID: uid_t
    /// The checks of what lists noted about their items, by kind of witness (`ItemWitness`).
    private let witnesses: [String: ItemWitness]

    /// - Parameters:
    ///   - exclusions, lockedOriginals: The person's rules when the plan was made.
    ///   - managedData: The rule pack's list of data apps manage, expanded for this Mac.
    ///     Sandbox containers count whether or not it's given.
    ///   - currentRules: Reads the person's rules as they are now, such as from the database the
    ///     app and `raker exclude` write to. They're read again for each item, right before it's
    ///     checked, and count together with `exclusions` and `lockedOriginals`: a rule added after
    ///     the item was chosen, even while the cleanup runs, still keeps what it names. When they
    ///     can't be read, the rules given count alone.
    ///   - administrator: Runs `raker root` through macOS's administrator prompt for the items that
    ///     need it. Without one, they aren't removed and the receipt says there was no permission.
    ///   - rootFileSystem, personUID: Where the root operations' folders are and whose items count
    ///     as the person's own; tests give a folder standing in for the disk and another user ID.
    ///   - witnesses: The checks of what lists noted about their items beyond their identity, such as
    ///     a device backup's Status.plist or a launch job's program, by kind. An item whose finding
    ///     carries a witness that no longer holds, or one there's no check for here, stays.
    public init(
        homeDirectory: String = NSHomeDirectory(),
        exclusions: [String] = [],
        lockedOriginals: [String] = [],
        managedData: [ManagedLocation] = [],
        currentRules: (@Sendable () throws -> [UserRule])? = nil,
        trash: any TrashService = SystemTrash(),
        apps: any AppDirectory,
        journal: (any CleanupJournaling)?,
        volumePath: String? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        cloudFiles: any CloudFileChecking = CloudFileProbe(),
        administrator: (any AdministratorRunning)? = nil,
        rootFileSystem: RootFileSystem = .system,
        personUID: uid_t = getuid(),
        witnesses: [ItemWitness] = []
    ) {
        self.homeDirectory = homeDirectory
        self.exclusions = exclusions
        self.lockedOriginals = lockedOriginals
        self.managedData = managedData
        libraryNames = ExtensionMatcher(managedData.flatMap(\.extensions))
        self.currentRules = currentRules
        self.trash = trash
        self.apps = apps
        self.journal = journal
        self.volumePath = volumePath ?? homeDirectory
        self.now = now
        self.cloudFiles = cloudFiles
        self.administrator = administrator
        self.rootFileSystem = rootFileSystem
        self.personUID = personUID
        self.witnesses = Dictionary(witnesses.map { ($0.kind, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// What would happen to each item if the plan ran now. Changes nothing.
    public func preview(_ plan: CleanupPlan) -> [SkipReason?] {
        let removing = RemovedPaths(plan)
        let rules = rules(updating: nil)
        return plan.items.map { item in
            if administrator == nil, needsAdministrator(item) { return .unsupported }
            return check(item, removing: removing, rules: rules)
        }
    }

    /// Runs the plan, saves the receipt to the journal, and returns it.
    public func execute(
        _ plan: CleanupPlan,
        onProgress: @escaping @Sendable (Progress) -> Void = { _ in }
    ) async -> CleanupReceipt {
        await withCheckedContinuation { continuation in
            // Removal blocks on file system calls, so it gets its own thread.
            let thread = Thread {
                continuation.resume(returning: executeBlocking(plan, onProgress: onProgress))
            }
            thread.name = "Raker cleanup"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    func executeBlocking(_ plan: CleanupPlan, onProgress: @Sendable (Progress) -> Void) -> CleanupReceipt {
        let startedAt = now()
        let spaceBefore = plan.spaceBefore ?? (try? VolumeInfo.space(containing: volumePath))
        let removing = RemovedPaths(plan)
        var executed = plan.items.map { item in
            ExecutedItem(findingID: item.finding.id, path: Self.path(of: item.finding) ?? "",
                         destination: item.destination, size: item.finding.size, outcome: .interrupted)
        }
        var receipt = CleanupReceipt(id: plan.id, startedAt: startedAt, finishedAt: startedAt,
                                     items: executed, spaceBefore: spaceBefore, spaceAfter: nil)
        do {
            guard let journal else { throw JournalMissing() }
            // Save every original path and intended destination before any file is changed.
            try journal.save(receipt)
        } catch {
            receipt.items = executed.map { item in
                var failed = item
                failed.outcome = .failed(.journalUnavailable)
                return failed
            }
            receipt.finishedAt = now()
            onProgress(Progress(completed: plan.items.count, total: plan.items.count, currentPath: nil))
            return receipt
        }

        // Items whose result is in the journal, or is the journal's to keep: what `raker root` did.
        var recorded = Set<Int>()
        var stopped = false
        var rules: Rules?
        // The items an administrator removes wait for the person's own, then go in one job (§8.3).
        let administered = plan.items.indices.filter { needsAdministrator(plan.items[$0]) }
        for (index, item) in plan.items.enumerated() where !administered.contains(index) {
            let path = Self.path(of: item.finding)
            onProgress(Progress(completed: index, total: plan.items.count, currentPath: path))
            // The person's rules as they are now: one added since the item was chosen counts.
            let current = self.rules(updating: rules)
            rules = current
            if let reason = check(item, removing: removing, rules: current) {
                executed[index].outcome = .skipped(reason)
            } else {
                (executed[index].outcome, executed[index].trashedIdentity) = perform(item.destination, on: item.finding)
            }
            do {
                try journal?.record(executed[index], cleanupID: plan.id, position: index)
                recorded.insert(index)
            } catch {
                // This result remains known in the live receipt. The saved intent remains
                // interrupted until it can be committed; don't touch any more files.
                stopped = true
                for remaining in executed.indices where remaining != index && !recorded.contains(remaining) {
                    executed[remaining].outcome = .failed(.journalUnavailable)
                }
                Log.clean.error("Cleanup stopped because history could not be updated")
                break
            }
        }
        if !stopped, !administered.isEmpty {
            removeAsAdministrator(administered, of: plan, removing: removing, rules: self.rules(updating: rules),
                                  executed: &executed, recorded: &recorded, onProgress: onProgress)
        }

        // After a journal error, try once more to record what's known, so History says which
        // items were never touched. `finish` doesn't rewrite items.
        for index in executed.indices where !recorded.contains(index) {
            try? journal?.record(executed[index], cleanupID: plan.id, position: index)
        }

        receipt = CleanupReceipt(
            id: plan.id,
            startedAt: startedAt,
            finishedAt: now(),
            items: executed,
            spaceBefore: spaceBefore,
            spaceAfter: try? VolumeInfo.space(containing: volumePath)
        )
        do {
            try journal?.finish(receipt)
        } catch {
            Log.clean.error("Couldn't save the cleanup receipt: \(error.localizedDescription, privacy: .public)")
        }
        onProgress(Progress(completed: plan.items.count, total: plan.items.count, currentPath: nil))
        return receipt
    }

    private struct JournalMissing: Error {}

    // MARK: - Items that need an administrator

    /// Whether the item goes to the Trash from a folder a root operation may act on, and isn't the
    /// person's to remove (`RootOperations.needsAdministrator`).
    func needsAdministrator(_ item: PlanItem) -> Bool {
        guard item.destination == .trash, case .file(let ref) = item.finding.subject else { return false }
        return RootOperations.needsAdministrator(ref.path, fileSystem: rootFileSystem, personUID: personUID)
    }

    /// Checks the items as any item is checked, with the root operations' allow-lists besides, then
    /// hands the ones that pass to `raker root` in one job. It commits each item's result to the
    /// journal itself; those results are read back from there. When nothing ran, because the
    /// person cancelled the password prompt or there's no way to ask, the items stay where they are
    /// and are recorded as failed for want of permission. When it ran but an item's result never
    /// reached the journal, that outcome stays unknown, and nothing tries it again.
    private func removeAsAdministrator(
        _ indices: [Int], of plan: CleanupPlan, removing: RemovedPaths, rules: Rules,
        executed: inout [ExecutedItem], recorded: inout Set<Int>, onProgress: @Sendable (Progress) -> Void
    ) {
        func commit(_ index: Int) -> Bool {
            do {
                try journal?.record(executed[index], cleanupID: plan.id, position: index)
                recorded.insert(index)
                return true
            } catch {
                Log.clean.error("Cleanup stopped because history could not be updated")
                return false
            }
        }
        var job: [(index: Int, item: RootJob.Item)] = []
        for index in indices {
            let item = plan.items[index]
            guard case .file(let ref) = item.finding.subject else { continue }
            if let reason = check(item, removing: removing, rules: rules) {
                executed[index].outcome = .skipped(reason)
            } else if let refusal = RootOperations.refusalBeforeHandingOver(ref.path, fileSystem: rootFileSystem) {
                // In a folder root operations act on, but not something they take, such as Apple's own
                // daemon or a folder services write their logs into: it never reaches the prompt.
                executed[index].outcome = RootOperations.outcome(for: refusal)
            } else {
                // A launch job's property list goes only while it gives the label the person was shown,
                // and only that job is stopped.
                job.append((index, RootJob.Item(path: ref.path,
                                                identity: ItemIdentity(device: ref.identity.device, inode: ref.identity.inode),
                                                label: item.finding.shownLaunchLabel)))
                continue
            }
            guard commit(index) else {
                // Nothing went to `raker root`: none of the others was touched.
                for other in indices where other != index && !recorded.contains(other) {
                    executed[other].outcome = .failed(.journalUnavailable)
                }
                return
            }
        }
        guard !job.isEmpty else { return }

        let run: AdministratorRun
        if let administrator {
            onProgress(Progress(completed: plan.items.count - job.count, total: plan.items.count, currentPath: nil))
            run = administrator.run(RootJob(cleanupID: plan.id, personUID: personUID, items: job.map(\.item)))
        } else {
            run = .unavailable("Raker can't ask for an administrator's password here.")
        }
        let saved = try? journal?.savedItems(of: plan.id)
        for (index, _) in job {
            if let saved, index < saved.count, saved[index].id == executed[index].id, saved[index].outcome != .interrupted {
                executed[index] = saved[index]
                recorded.insert(index)
            } else if run.nothingRan {
                executed[index].outcome = .failed(.permissionDenied)
                guard commit(index) else { return }
            } else {
                // It ran: whatever `raker root` committed for this item is the journal's to keep.
                recorded.insert(index)
            }
        }
    }

    // MARK: - The person's rules

    /// The person's exclusions and locked originals at one moment, and the policy that applies them.
    struct Rules: Sendable {
        let exclusions: [String]
        let lockedOriginals: [String]
        let policy: SafetyPolicy
        /// Where each rule's item is, with the folders on the way resolved as removing an item
        /// resolves them, so a rule spelled through a symlink still names its item.
        let resolvedKeys: [(key: String, item: SafetyPolicy.KeptItem)]
    }

    /// The rules given and the ones `currentRules` reads now, with `current` kept when they're the same.
    func rules(updating current: Rules?) -> Rules {
        let read = (try? currentRules?()) ?? []
        let exclusions = Self.unique(self.exclusions + read.exclusions)
        let lockedOriginals = Self.unique(self.lockedOriginals + read.lockedOriginals)
        if let current, current.exclusions == exclusions, current.lockedOriginals == lockedOriginals { return current }
        let policy = SafetyPolicy(homeDirectory: homeDirectory, exclusions: exclusions, lockedOriginals: lockedOriginals,
                                  managedData: managedData)
        let resolved = policy.keptItems.compactMap { item in Self.removalKey(for: item.path).map { ($0, item) } }
        return Rules(exclusions: exclusions, lockedOriginals: lockedOriginals, policy: policy, resolvedKeys: resolved)
    }

    private static func unique(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }

    // MARK: - Checks

    /// Nil when the item may be acted on now; otherwise why it must be skipped.
    /// - Parameters:
    ///   - removing: Every path the plan removes, so a duplicate's kept copy is never one of them.
    ///   - rules: The person's rules right now.
    func check(_ item: PlanItem, removing: RemovedPaths, rules: Rules) -> SkipReason? {
        let policy = rules.policy
        let finding = item.finding
        guard case .file(let ref) = finding.subject else { return .unsupported }

        switch item.destination {
        case .trash:
            break
        case .delete:
            // Permanent deletion is only ever for data a rule marks as rebuilding itself. A
            // plan that asks for anything else is a bug: leave the item where it is.
            guard finding.isRuleMarkedRebuildable else { return .unsupported }
        case .move, .removeDownload, .action:
            return .unsupported
        }

        // Removing a synced file here would remove it on every device.
        let verdict = policy.evaluate(ref.path)
        let synced = finding.constraints.contains { if case .synced = $0 { true } else { false } }
        if synced || verdict == .selectionOnly(.syncedFolder) { return .synced }
        // What the person excluded or locked stays, and so does a folder holding some of it,
        // however their rule spells the path.
        if let kept = Self.kept(verdict, path: ref.path, policy: policy) ?? Self.keptOnDisk(ref.path, rules: rules) {
            return kept
        }

        // Rule findings must be rule targets; anything else needs to be selectable by the user.
        let fromRule = finding.evidence.contains { if case .rule = $0 { true } else { false } }
        guard fromRule ? verdict.permitsRules : verdict.permitsUserSelection else { return .protected }

        // A missing or changed item is reported as such before anything else is asked of it.
        if let change = Self.change(since: ref) { return change }
        // Data an app manages goes only with the person's say-so, and never while the app runs.
        // A folder may hold a library package, such as a Photos library moved into it.
        if let managed = policy.managedLocation(of: ref.path) ?? libraryPackage(inside: ref.path, policy: policy) {
            guard finding.isAppDataRemovalConfirmed else { return .managedByApp(name: managed.app) }
            if let running = managed.bundleIDs.first(where: apps.isRunning(bundleID:)) { return .appRunning(bundleID: running) }
        }
        // Sync may have been enabled since the scan. Check the live item as well as the
        // finding's saved constraints and known cloud folder paths; a status that can't be
        // read counts as synced.
        if cloudFiles.mayBeSynced(ref.path) { return .synced }

        for constraint in finding.constraints {
            if case .requiresQuit(let bundleID) = constraint, apps.isRunning(bundleID: bundleID) {
                return .appRunning(bundleID: bundleID)
            }
        }

        // A duplicate goes only while the copy that stays is still there, unchanged, and kept.
        for evidence in finding.evidence {
            guard case .duplicateOf(let keeperPath, let keeperIdentity) = evidence else { continue }
            guard !removing.contains(keeperPath),
                  let keeper = try? FileStatus.of(keeperPath), !keeper.isSymlink,
                  keeper.identity == keeperIdentity
            else { return .lastCopy }
        }
        // What the list noted about the item beyond its identity must still hold: a folder keeps its
        // device and inode while what's in it changes, as a backup does when Finder backs up into it.
        // A witness there's no check for here can't be told to hold, so the item stays.
        for kind in finding.witnessKinds {
            guard let witness = witnesses[kind] else { return .changedSinceScan }
            switch witness.check(finding) {
            case .holds: continue
            case .changed: return .changedSinceScan
            case .gone: return .missing
            }
        }
        // The checks above take time and ask other services. Last of all, make sure the item is
        // still the one the scan saw; acting on it checks its device and inode once more.
        return Self.change(since: ref)
    }

    /// Why the policy keeps the item for the person: they excluded or locked it, or it's a folder
    /// holding something they did. Nil for anything else.
    private static func kept(_ verdict: SafetyPolicy.Verdict, path: String, policy: SafetyPolicy) -> SkipReason? {
        switch verdict {
        case .denied(.userExcluded): return .excluded
        case .denied(.lockedOriginal): return .lockedOriginal
        case .denied(.holdsExcludedItem), .denied(.holdsLockedOriginal):
            guard let held = policy.keptItem(inside: path) else { return .protected }
            return held.isLockedOriginal ? .holdsLockedOriginal(path: held.path) : .holdsExcluded(path: held.path)
        default: return nil
        }
    }

    /// What the person keeps that removing `path` would take along, comparing where things are
    /// on disk: a rule that names its item through a symlink, or the item through another
    /// spelling, still counts. Nil when the item isn't kept, inside something kept, or holding
    /// something kept.
    private static func keptOnDisk(_ path: String, rules: Rules) -> SkipReason? {
        guard !rules.resolvedKeys.isEmpty, let key = removalKey(for: path) else { return nil }
        for (kept, item) in rules.resolvedKeys {
            if key == kept || key.hasPrefix(kept == "/" ? "/" : kept + "/") {
                return item.isLockedOriginal ? .lockedOriginal : .excluded
            }
            if kept.hasPrefix(key == "/" ? "/" : key + "/") {
                return item.isLockedOriginal ? .holdsLockedOriginal(path: item.path) : .holdsExcluded(path: item.path)
            }
        }
        return nil
    }

    /// The app data inside a folder that its path doesn't tell: the first library package an app
    /// manages that it holds, such as a Photos library moved into it, found by name. Nil for a file.
    private func libraryPackage(inside path: String, policy: SafetyPolicy) -> ManagedLocation? {
        guard !libraryNames.isEmpty, (try? FileStatus.of(path))?.isDirectory == true else { return nil }
        return BulkWalker.firstItem(inside: path, named: libraryNames).flatMap(policy.managedLocation(of:))
    }

    /// Why the item at `ref.path` is no longer the one the scan saw, or nil when it still is.
    private static func change(since ref: FileRef) -> SkipReason? {
        let status: FileStatus
        do {
            status = try FileStatus.of(ref.path)
        } catch {
            return error.code == .ENOENT ? .missing : .changedSinceScan
        }
        guard !status.isSymlink,
              status.device == ref.identity.device,
              status.inode == ref.identity.inode
        else { return .changedSinceScan }
        if status.isDataless { return .synced }
        // A folder's own dates change whenever its contents do, so only files are compared further.
        if !status.isDirectory,
           status.size != ref.identity.size || status.modificationTime != ref.identity.modificationTime {
            return .changedSinceScan
        }
        return nil
    }

    /// The comparison key of what removing `path` acts on. Folders on the way are resolved,
    /// the item itself isn't: removing a symlink removes the link, never what it points to.
    static func removalKey(for path: String) -> String? {
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        guard path.hasPrefix("/"), !parent.isEmpty, !name.isEmpty, name != "/" else {
            return PathCanonicalizer.comparisonKey(for: path)
        }
        let resolvedParent = (try? FileStatus.resolvedPath(parent)) ?? parent
        return PathCanonicalizer.comparisonKey(for: resolvedParent + "/" + name)
    }

    // MARK: - Actions

    /// What happened, and for a Trash move which item ended up in the Trash.
    private func perform(_ destination: Destination, on finding: Finding) -> (ItemOutcome, ItemIdentity?) {
        guard case .file(let ref) = finding.subject else { return (.skipped(.unsupported), nil) }
        switch destination {
        case .trash:
            // Moving to the Trash takes a path. Right before handing it over, check through
            // folders opened without following symlinks that it still names the scanned item.
            if let error = SafeRemover.verify(ref.path, is: ref.identity) { return (Self.outcome(for: error), nil) }
            do {
                let trashPath = try trash.moveToTrash(ref.path)
                // A move within the volume keeps the inode. Read it back when the Trash allows.
                let moved = (try? FileStatus.of(trashPath)).map { ItemIdentity(device: $0.device, inode: $0.inode) }
                return (.movedToTrash(trashPath: trashPath), moved ?? ItemIdentity(device: ref.identity.device, inode: ref.identity.inode))
            } catch let error as CocoaError {
                switch error.code {
                case .fileNoSuchFile, .fileReadNoSuchFile: return (.skipped(.missing), nil)
                case .fileWriteNoPermission, .fileReadNoPermission: return (.failed(.permissionDenied), nil)
                default: return (.failed(.trashUnavailable), nil)
                }
            } catch {
                return (.failed(.trashUnavailable), nil)
            }
        case .delete:
            guard let error = SafeRemover.remove(ref.path, expecting: ref.identity).error else { return (.deleted, nil) }
            return (Self.outcome(for: error), nil)
        case .move, .removeDownload, .action:
            return (.skipped(.unsupported), nil)
        }
    }

    private static func outcome(for error: RemovalError) -> ItemOutcome {
        switch error {
        case .notFound: .skipped(.missing)
        case .symlinkInPath, .changedDuringRemoval: .skipped(.changedSinceScan)
        case .invalidPath: .skipped(.unsupported)
        case .permissionDenied: .failed(.permissionDenied)
        case .locked: .failed(.locked)
        case .crossesVolume: .failed(.crossesVolume)
        case .ioError(_, let code): .failed(.ioError(code: code))
        }
    }

    static func path(of finding: Finding) -> String? {
        if case .file(let ref) = finding.subject { return ref.path }
        return nil
    }
}

/// Everything a plan removes, as canonical comparison keys. A kept copy inside a staged
/// folder would go with it, so `contains` also answers for anything inside a planned item.
/// It walks up the path's own folders, which takes time in proportion to the path's depth
/// rather than the size of the plan.
struct RemovedPaths: Sendable {
    private let keys: Set<String>

    init(_ plan: CleanupPlan) {
        keys = Set(plan.items.compactMap { item in
            CleanupExecutor.path(of: item.finding).flatMap(CleanupExecutor.removalKey(for:))
        })
    }

    /// Whether `path` is planned for removal or is inside something that is. A path that
    /// can't be compared counts as removed.
    func contains(_ path: String) -> Bool {
        guard var key = CleanupExecutor.removalKey(for: path) else { return true }
        while true {
            if keys.contains(key) { return true }
            guard let slash = key.lastIndex(of: "/"), slash != key.startIndex else { return keys.contains("/") }
            key = String(key[..<slash])
        }
    }
}
