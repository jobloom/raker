import FileSystemKit
import Foundation
import Persistence
import RakerFoundation
import RakerModel
import SafetyPolicy

/// Runs cleanup plans: the only code in Raker that removes anything.
///
/// Every item is checked again just before acting: the safety policy, that it's still the
/// same item the scan saw (device, inode, and for files size and modification time), that it
/// isn't now a symlink, and that apps that use it have quit. Data an app manages, such as its
/// library, goes only when the person confirmed that, and never while the app runs. Items that
/// fail a check are skipped with a reason and the rest of the plan continues. The journal is the
/// exception: nothing is removed unless it can be recorded, and a journal error stops the plan.
public struct CleanupExecutor: Sendable {
    public struct Progress: Sendable, Hashable {
        public var completed: Int
        public var total: Int
        public var currentPath: String?
    }

    private let policy: SafetyPolicy
    private let trash: any TrashService
    private let apps: any AppDirectory
    private let journal: (any CleanupJournaling)?
    private let volumePath: String
    private let now: @Sendable () -> Date
    private let cloudFiles: any CloudFileChecking

    /// - Parameter managedData: The rule pack's list of data apps manage, expanded for this Mac.
    ///   Sandbox containers count whether or not it's given.
    public init(
        homeDirectory: String = NSHomeDirectory(),
        exclusions: [String] = [],
        lockedOriginals: [String] = [],
        managedData: [ManagedLocation] = [],
        trash: any TrashService = SystemTrash(),
        apps: any AppDirectory,
        journal: (any CleanupJournaling)?,
        volumePath: String? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        cloudFiles: any CloudFileChecking = CloudFileProbe()
    ) {
        self.policy = SafetyPolicy(homeDirectory: homeDirectory, exclusions: exclusions, lockedOriginals: lockedOriginals,
                                   managedData: managedData)
        self.trash = trash
        self.apps = apps
        self.journal = journal
        self.volumePath = volumePath ?? homeDirectory
        self.now = now
        self.cloudFiles = cloudFiles
    }

    /// What would happen to each item if the plan ran now. Changes nothing.
    public func preview(_ plan: CleanupPlan) -> [SkipReason?] {
        let removing = RemovedPaths(plan)
        return plan.items.map { check($0, removing: removing) }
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

        // Items 0..<committed have their result in the journal.
        var committed = 0
        for (index, item) in plan.items.enumerated() {
            let path = Self.path(of: item.finding)
            onProgress(Progress(completed: index, total: plan.items.count, currentPath: path))
            if let reason = check(item, removing: removing) {
                executed[index].outcome = .skipped(reason)
            } else {
                (executed[index].outcome, executed[index].trashedIdentity) = perform(item.destination, on: item.finding)
            }
            do {
                try journal?.record(executed[index], cleanupID: plan.id, position: index)
                committed = index + 1
            } catch {
                // This result remains known in the live receipt. The saved intent remains
                // interrupted until it can be committed; don't touch any more files.
                for remaining in (index + 1)..<executed.count {
                    executed[remaining].outcome = .failed(.journalUnavailable)
                }
                Log.clean.error("Cleanup stopped because history could not be updated")
                break
            }
        }

        // After a journal error, try once more to record what's known, so History says which
        // items were never touched. `finish` doesn't rewrite items.
        for index in committed ..< executed.count {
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

    // MARK: - Checks

    /// Nil when the item may be acted on now; otherwise why it must be skipped.
    /// - Parameter removing: Every path the plan removes, so a duplicate's kept copy is never one of them.
    func check(_ item: PlanItem, removing: RemovedPaths) -> SkipReason? {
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

        // Rule findings must be rule targets; anything else needs to be selectable by the user.
        let fromRule = finding.evidence.contains { if case .rule = $0 { true } else { false } }
        guard fromRule ? verdict.permitsRules : verdict.permitsUserSelection else { return .protected }

        // A missing or changed item is reported as such before anything else is asked of it.
        if let change = Self.change(since: ref) { return change }
        // Data an app manages goes only with the person's say-so, and never while the app runs.
        // A folder someone chose may hold a library package, such as a moved Photos library.
        if let managed = policy.managedLocation(of: ref.path) ?? (fromRule ? nil : libraryPackage(inside: ref.path)) {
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
        // The checks above take time and ask other services. Last of all, make sure the item is
        // still the one the scan saw; acting on it checks its device and inode once more.
        return Self.change(since: ref)
    }

    /// The app data inside a folder: the first library package it holds, found by name without
    /// looking inside any package. Nil for a file.
    private func libraryPackage(inside path: String) -> ManagedLocation? {
        guard (try? FileStatus.of(path))?.isDirectory == true,
              let items = FileManager.default.enumerator(
                  at: URL(fileURLWithPath: path), includingPropertiesForKeys: [.isPackageKey], options: [],
                  errorHandler: { _, _ in true })
        else { return nil }
        for case let url as URL in items {
            if policy.isLibraryPackage(named: url.lastPathComponent) { return policy.managedLocation(of: url.path) }
            if (try? url.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true { items.skipDescendants() }
        }
        return nil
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
