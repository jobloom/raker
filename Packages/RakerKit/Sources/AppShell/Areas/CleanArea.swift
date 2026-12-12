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
}

extension SidebarArea {
    /// Clean: what Raker's rules find to remove.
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
        ],
        traySources: [.cleanup: "Caches & Temporary Files"],
        cleaned: { app, cleaned in
            app.cleanupCleaned(cleaned)
            app.trashCleaned()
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
            updateTray { tray in
                tray.unstage { $0.source == .cleanup }
                for finding in report.findings where preselect && finding.preselected && mayStage(finding) {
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
        set { stage(newValue, from: .cleanup, among: cleanupReport?.findings ?? []) }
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

// MARK: - Clean's part in what happens across the app

extension AppModel {
    /// A cleanup moved items to the Trash: once Clean › Trash or the menu bar has listed it,
    /// it lists it again.
    fileprivate func trashCleaned() {
        guard trash.listedAt != nil else { return }
        Task { await trash.refresh(includingMail: false) }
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
