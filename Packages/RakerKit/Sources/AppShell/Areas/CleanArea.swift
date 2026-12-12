import CleanEngine
import DesignSystem
import FileSystemKit
import Foundation
import RakerFoundation
import RakerModel
import RuleEngine
import ScanEngine
import SwiftUI

extension AppModel.Section {
    /// Caches, temporary files and logs, found by the rule pack.
    public static let cleanup = Self(rawValue: "cleanup")
    /// Every Trash on this Mac with its size, emptying one, and Mail's Trash as information.
    public static let trash = Self(rawValue: "trash")
    /// iPhone, iPad and iPod backups and the software Finder downloaded for them: iOS Files.
    public static let deviceBackups = Self(rawValue: "deviceBackups")
}

extension TrayItem.Source {
    /// Device backups and .ipsw files, from Device Backups.
    static let deviceBackups = Self("deviceBackups")
}

extension SidebarArea {
    /// Clean: what Raker's rules find to remove, the Trash, and what Finder keeps for devices.
    static let clean = SidebarArea(
        heading: "Clean",
        screens: [
            SectionScreen(
                section: .cleanup, title: "Caches & Temporary Files", symbol: "sparkles", tint: Palette.moss,
                stagesItems: true,
                content: { AnyView(CleanupView(model: $0)) },
                hasInspector: { $0.hasResults($0.cleanupPhase) && $0.cleanupReport?.groups.isEmpty == false },
                inspectedFinding: { app in
                    app.inspectedIDs[.cleanup].flatMap { id in app.cleanupReport?.findings.first { $0.id == id } }
                },
                toggleStaged: { app, finding in app.cleanupSelection.formSymmetricDifference([finding.id]) }),
            SectionScreen(
                section: .trash, title: "Trash", symbol: "trash", tint: Palette.ochre,
                content: { AnyView(TrashView(app: $0, model: $0.trash)) }),
            // No inspector and no item in focus: a backup goes in the Tray only through the
            // question its own button asks, never by a key or the Item menu.
            SectionScreen(
                section: .deviceBackups, title: "Device Backups", symbol: "iphone", tint: Palette.lagoon,
                stagesItems: true,
                content: { AnyView(DeviceBackupsView(app: $0, model: $0.deviceBackups)) }),
        ],
        traySources: [.cleanup: "Caches & Temporary Files", .deviceBackups: "Device Backups"],
        // A staged backup goes only while Finder hasn't backed up into it since it was listed.
        witnesses: [DeviceBackups.witness],
        // Backups left in the Tray from before are checked again, and watched while they're there.
        launched: { app in app.watchStagedBackups() },
        cleaned: { app, cleaned in
            app.cleanupCleaned(cleaned)
            app.trashCleaned()
            app.deviceBackupsCleaned(cleaned)
        },
        userRulesChanged: { app in app.cleanupRulesChanged() },
        stageDropped: { app, id in app.cleanupStageDropped(id) })
}

// MARK: - Clean's feature models

extension AppModel {
    /// Finds caches, temporary files and logs with the baseline rule pack.
    /// - Parameter preselect: Stage the items that rebuild automatically. Off when scanning
    ///   again right after a cleanup, so the Tray doesn't refill on its own.
    public func scanCleanup(preselect: Bool = true) {
        cleanupScanTask?.cancel()
        let pack: RulePack
        switch rulePack {
        case .success(let loaded): pack = loaded
        case .failure(let error):
            cleanupPhase = .failed(error.description)
            return
        }
        cleanupPhase = .scanning
        let scanner = RuleScanner(pack: pack, apps: apps, exclusions: userRules.exclusions, lockedOriginals: userRules.lockedOriginals)
        cleanupScanTask = Task {
            guard !Task.isCancelled else { return }
            let report = await scanner.scan()
            guard !Task.isCancelled, report.completed else { return }
            learnAccess { $0.learn(refused: report.unreadable) }
            cleanupReport = report
            // What another list already staged, such as an .ipsw file from Device Backups,
            // stays as that list staged it, and isn't added twice.
            let stagedElsewhere = Set(tray.items.filter { $0.source != .cleanup }.map(\.finding.path))
            updateTray { tray in
                tray.unstage { $0.source == .cleanup }
                for finding in report.findings where preselect && finding.preselected && mayStage(finding)
                    && !stagedElsewhere.contains(finding.path) {
                    tray.stage(TrayItem(finding: finding, source: .cleanup))
                }
            }
            cleanupPhase = .finished
        }
    }

    public func cancelCleanupScan() {
        cleanupScanTask?.cancel()
        cleanupPhase = cleanupReport == nil ? .idle : .finished
    }

    /// Finding IDs staged from Caches & Temporary Files. Setting it stages and unstages
    /// listed items to match.
    public var cleanupSelection: Set<String> {
        get { tray.ids(from: .cleanup) }
        set { stage(newValue, from: .cleanup, among: cleanupStageable) }
    }

    /// What Caches & Temporary Files lists that checking a row may stage: not what another list
    /// staged already, such as an .ipsw file from Device Backups, which would be in the Tray twice.
    private var cleanupStageable: [Finding] {
        let elsewhere = Set(tray.items.filter { $0.source != .cleanup }.map(\.finding.path))
        return (cleanupReport?.findings ?? []).filter { !elsewhere.contains($0.path) }
    }
}

// MARK: - The Trash

extension AppModel {
    /// Every Trash on this Mac with its size, emptying one once the person confirms, and Mail's
    /// Trash as information: for Clean › Trash, the receipt and the menu bar.
    public var trash: TrashModel {
        featureModel { TrashModel(journal: journal) }
    }

    /// Lists every Trash again, as Clean › Trash does when it appears and the menu bar when it
    /// opens. The menu bar leaves Mail's Trash out.
    public func refreshTrash(includingMail: Bool = true) async {
        await trash.refresh(includingMail: includingMail)
    }

    /// Asks before emptying these Trashes, or every Trash on this Mac when nil, as Finder's
    /// Empty Trash does. Nothing is deleted until the person says yes (`emptyTrash(_:)`).
    public func askToEmptyTrash(_ locations: [TrashLocation]? = nil, from origin: TrashModel.Origin) async {
        let paths = locations.map { Set($0.map(\.path)) }
        await trash.ask(from: origin, selecting: { paths?.contains($0.path) ?? true })
    }

    /// Asks before emptying the Trash that holds what this cleanup moved there: the receipt's
    /// Empty Trash. The question says how much of the Trash came from the cleanup, since
    /// emptying it deletes everything in it.
    public func askToEmptyTrash(holding receipt: CleanupReceipt) async {
        let inTrash = trashPaths(stillHeldBy: receipt)
        let names = Set(inTrash)
        await trash.ask(toEmptyHolding: inTrash, from: .receipt(receipt.id), context: { listings in
            let total = listings.reduce(0) { $0 + $1.items.count }
            let fromCleanup = listings.reduce(0) { count, listing in
                count + listing.items.filter { names.contains(Paths.join(listing.location.path, $0.name)) }.count
            }
            guard total > fromCleanup else { return "All of them are from this cleanup." }
            return "\(TrashText.items(fromCleanup)) \(fromCleanup == 1 ? "is" : "are") from this cleanup; the other "
                + "\(TrashText.items(total - fromCleanup)) went to the Trash some other way."
        })
    }

    /// Where this cleanup's items are in the Trash, for those that can still be put back.
    func trashPaths(stillHeldBy receipt: CleanupReceipt) -> [String] {
        receipt.items.compactMap { item in
            guard item.isRestorable, !missingTrashItems.contains(item.id), case .movedToTrash(let path) = item.outcome else { return nil }
            return path
        }
    }

    /// Empties what the person said yes to, starting at once, in their click's action. Then it
    /// brings everything that shows it up to date: History and the receipt, whose items expire
    /// and which gets the free space after emptying as its second reading, and the free space in
    /// the window and the menu bar. Refused while a cleanup runs.
    /// - Returns: The work, to wait for; nil when nothing starts.
    @discardableResult
    public func emptyTrash(_ request: TrashModel.Request) -> Task<Void, Never>? {
        guard let emptying = trash.start(request, whileCleaning: isCleaning) else { return nil }
        return Task {
            let reports = await emptying.value
            guard !reports.isEmpty else { return }
            refreshHistory()
            if let shown = lastReceipt, let saved = try? journal?.receipt(id: shown.id) {
                lastReceipt = saved
            }
            refreshVolume()
            await storageMonitor.refresh()
        }
    }

    /// Putting back a cleanup's items, asking where one goes when its place is taken.
    public var putBack: PutBackModel {
        featureModel {
            let model = PutBackModel(journal: journal)
            model.onFinish = { [weak self] summary in self?.putBackFinished(summary) }
            return model
        }
    }

    /// Puts back everything a cleanup moved to the Trash: each item to where it was, and for one
    /// whose place is taken, the receipt or History asks for another name or folder.
    public func restore(_ receipt: CleanupReceipt) {
        guard !isRestoring else { return }
        isRestoring = true
        Task { await putBack.start(receipt) }
    }

    private func putBackFinished(_ summary: PutBackModel.Summary) {
        restoreMessage = summary.message
        isRestoring = false
        refreshHistory()
        if let shown = lastReceipt, let saved = try? journal?.receipt(id: shown.id) {
            lastReceipt = saved
        }
        refreshVolume()
        if trash.listedAt != nil {
            Task { await trash.refresh(includingMail: false) }
        }
    }
}

/// Empty Trash… in Raker's menu, as Finder has it, with Finder's shortcut: it opens Clean ›
/// Trash and asks about every Trash first.
struct TrashCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(after: .appSettings) {
            Button("Empty Trash…") {
                model.selection = .trash
                model.showMainWindow()
                Task { await model.askToEmptyTrash(from: .trashScreen) }
            }
            .keyboardShortcut(.delete, modifiers: [.command, .shift])
            .disabled(model.isShowingFirstRun || model.isCleaning || model.trash.isEmptying)
        }
    }
}

// MARK: - Device backups

extension AppModel {
    /// The device backups and firmware Finder keeps, for Clean › Device Backups.
    public var deviceBackups: DeviceBackupsModel { featureModel { DeviceBackupsModel() } }

    /// Lists and measures the backups and firmware again, and tells the Access Center whether
    /// macOS let Raker into the backups, when they're the person's own.
    public func refreshDeviceBackups() async {
        let model = deviceBackups
        await model.refresh()
        reconcileStagedBackups()
        guard model.home == NSHomeDirectory(), let state = model.listing?.backupFolder else { return }
        switch state {
        case .readable: learnAccess { $0[.deviceBackups] = .granted }
        case .refused: learnAccess { $0[.deviceBackups] = .denied }
        case .absent, .link: break
        }
    }

    /// The finding staging the backup makes: for review, never chosen, to the Trash.
    func deviceBackupFinding(_ backup: DeviceBackup) -> Finding {
        DeviceBackups.finding(for: backup, isOnlyBackupOfDevice: deviceBackups.listing?.isOnlyBackup(backup) ?? true,
                              policy: userRulePolicy, cloudFiles: cloudFiles)
    }

    /// The finding staging the .ipsw file makes: for review, never chosen, to the Trash.
    func firmwareFinding(_ firmware: DeviceFirmware) -> Finding {
        DeviceBackups.finding(for: firmware, policy: userRulePolicy, cloudFiles: cloudFiles)
    }

    /// Whether the Tray holds the item at `path`, from this list or another, such as an .ipsw
    /// file Caches & Temporary Files staged.
    public func isInTray(path: String) -> Bool {
        tray.items.contains { $0.finding.path == path }
    }

    /// Why the backup can't go in the Tray, as the list says it; nil when it can.
    public func stagingRefusal(for backup: DeviceBackup) -> String? {
        stagingRefusal(for: deviceBackupFinding(backup))
    }

    /// Why the .ipsw file can't go in the Tray, as the list says it; nil when it can.
    public func stagingRefusal(for firmware: DeviceFirmware) -> String? {
        stagingRefusal(for: firmwareFinding(firmware))
    }

    /// Asks before the backup goes in the Tray: nothing is staged until the person says yes. A
    /// backup Finder is still writing isn't asked about.
    public func askToStage(_ backup: DeviceBackup) {
        guard !isInTray(path: backup.path), mayStage(deviceBackupFinding(backup)) else { return }
        guard backup.isFinished != false else {
            deviceBackups.notice = "Finder is still backing up “\(backup.title)”, so it can't go in the Tray now. "
                + "Refresh once the backup is done."
            return
        }
        deviceBackups.ask(toStage: backup)
    }

    /// Stages the backup the person said yes to, once it's checked again: still the folder that
    /// was listed, and not backed up into since. Otherwise nothing is staged, and the list is
    /// read again for the person to look at. Each question is answered once; a question answered
    /// no stages nothing.
    public func stageAskedBackup(_ question: DeviceBackupsModel.StagingQuestion) {
        guard deviceBackups.answerYes(question) else { return }
        let backup = question.backup
        guard DeviceBackups.isUnchanged(backup) else {
            deviceBackups.notice = "The backup of “\(backup.title)” changed since Raker listed it, so it wasn't added to the "
                + "Tray. Here it is as it is now."
            Task { await refreshDeviceBackups() }
            return
        }
        guard !isInTray(path: backup.path) else { return }
        stageAsking([TrayItem(finding: deviceBackupFinding(backup), source: .deviceBackups)])
        watchStagedBackups()
    }

    /// Takes out of the Tray each backup Finder backed up into, or that went away, since it was
    /// staged, and says so on Device Backups: the question the person answered was about the
    /// backup as it was. Uses `lstat` alone.
    /// - Returns: How the Tray named the backups taken out.
    @discardableResult
    func reconcileStagedBackups() -> [String] {
        let changed = tray.items(from: .deviceBackups).filter { item in
            switch DeviceBackups.change(of: item.finding) {
            case .changed?, .gone?: true
            case .unchanged?, nil: false
            }
        }
        guard !changed.isEmpty else { return [] }
        let ids = Set(changed.map(\.id))
        updateTray { $0.unstage { ids.contains($0.id) } }
        let names = changed.map(\.finding.displayName)
        deviceBackups.notice = names.formatted(.list(type: .and))
            + " changed since you added \(names.count == 1 ? "it" : "them") to the Tray, as when Finder backs a device up again, so "
            + "\(names.count == 1 ? "it isn't" : "they aren't") in the Tray any more. Look again before adding "
            + "\(names.count == 1 ? "it" : "them")."
        return names
    }

    /// While backups are in the Tray, checks them every few seconds, so one Finder backs up into
    /// meanwhile leaves the Tray rather than go as it is now. Stops once none is left.
    func watchStagedBackups() {
        reconcileStagedBackups()
        let model = deviceBackups
        guard model.watch == nil, hasStagedBackups else { return }
        model.watch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: DeviceBackupsModel.watchInterval)
                guard let self else { return }
                self.reconcileStagedBackups()
                guard self.hasStagedBackups else {
                    self.deviceBackups.watch = nil
                    return
                }
            }
        }
    }

    private var hasStagedBackups: Bool {
        tray.items(from: .deviceBackups).contains { $0.finding.category == DeviceBackups.backupCategory }
    }

    /// Stages the .ipsw file, or takes it out of the Tray. Finder downloads it again when it needs
    /// it, so staging it doesn't ask first.
    public func toggleFirmware(_ firmware: DeviceFirmware) {
        if isInTray(path: firmware.path) {
            unstageItems(at: firmware.path)
        } else {
            stageAsking([TrayItem(finding: firmwareFinding(firmware), source: .deviceBackups)])
        }
    }

    /// Takes what the Tray holds at `path` out, whichever list staged it.
    public func unstageItems(at path: String) {
        updateTray { $0.unstage { $0.finding.path == path } }
    }
}

// MARK: - Clean's part in what happens across the app

extension AppModel {
    /// A cleanup moved items to the Trash: once Clean › Trash or the menu bar has listed it,
    /// it lists it again.
    fileprivate func trashCleaned() {
        guard trash.listedAt != nil else { return }
        Task { await trash.refresh(includingMail: false) }
    }

    /// A cleanup removed a backup or an .ipsw file: once Device Backups has listed them, it
    /// lists them again.
    fileprivate func deviceBackupsCleaned(_ cleaned: CleanedItems) {
        let model = deviceBackups
        guard model.listing != nil else { return }
        let folders = DeviceBackups.folders(home: model.home)
        guard cleaned.paths.contains(where: { path in folders.contains { path.hasPrefix($0 + "/") } }) else { return }
        Task { await refreshDeviceBackups() }
    }

    /// After a cleanup of items staged from Caches & Temporary Files, it looks again, without
    /// staging anything, so the Tray doesn't refill on its own.
    fileprivate func cleanupCleaned(_ cleaned: CleanedItems) {
        if cleaned.sources.contains(.cleanup) {
            scanCleanup(preselect: false)
        }
    }

    /// The person's rules changed: their excluded and locked items leave the list.
    fileprivate func cleanupRulesChanged() {
        let policy = userRulePolicy
        cleanupReport = cleanupReport?.filtered { !Self.isBlocked($0.path, by: policy) }
    }

    /// A row of Caches & Temporary Files dropped on the Tray stages as checking it would. A
    /// synced item never does.
    fileprivate func cleanupStageDropped(_ id: String) -> Bool {
        guard let finding = cleanupReport?.findings.first(where: { $0.id == id }), !finding.isSynced else { return false }
        cleanupSelection.insert(id)
        return true
    }
}
