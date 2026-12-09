import DesignSystem
import Foundation
import RakerModel
import RuleEngine
import ScanEngine
import SwiftUI

extension AppModel.Section {
    /// Caches, temporary files and logs, found by the rule pack.
    public static let cleanup = Self(rawValue: "cleanup")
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
        ],
        traySources: [.cleanup: "Caches & Temporary Files"],
        cleaned: { app, cleaned in app.cleanupCleaned(cleaned) },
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
                for finding in report.findings where preselect && finding.preselected {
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

// MARK: - Clean's part in what happens across the app

extension AppModel {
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
