import CleanEngine
import DesignSystem
import Foundation
import RakerModel
import SwiftUI

extension AppModel.Section {
    /// Saved scans compared, to see what grew.
    public static let growth = Self(rawValue: "growth")
    /// Past cleanups, with their receipts.
    public static let history = Self(rawValue: "history")
}

extension SidebarArea {
    /// History: what changed on the disk over time, and what Raker cleaned.
    static let history = SidebarArea(
        heading: "History",
        screens: [
            SectionScreen(
                section: .growth, title: "What Grew", symbol: "chart.line.uptrend.xyaxis", tint: Palette.lagoon,
                content: { AnyView(WhatGrewView(app: $0, model: $0.savedScans)) }),
            SectionScreen(
                section: .history, title: "Receipts", symbol: "clock.arrow.circlepath", tint: Palette.lagoon,
                content: { AnyView(HistoryView(model: $0)) }),
        ],
        windowsClosed: { app in app.savedScans.releaseComparison() })
}

// MARK: - History's feature models

extension AppModel {
    /// Saved scans and What Grew. Kept apart from the live scan, so nothing in them can be staged.
    public var savedScans: SavedScansModel {
        featureModel { SavedScansModel(database: database, directory: snapshotDirectory) }
    }

    /// Puts back everything a cleanup moved to the Trash.
    public func restore(_ receipt: CleanupReceipt) {
        guard !isRestoring else { return }
        isRestoring = true
        let restorer = Restorer(journal: journal)
        Task {
            let outcomes = await Task.detached(priority: .userInitiated) { restorer.restoreAll(in: receipt) }.value
            let restored = outcomes.values.filter { $0 == .restored }.count
            let missing = outcomes.values.filter { $0 == .notInTrash }.count
            let occupied = outcomes.values.filter { $0 == .originalLocationTaken }.count
            let failed = outcomes.values.filter { if case .failed = $0 { true } else { false } }.count
            let running = outcomes.values.filter { $0 == .cleanupRunning }.count
            var messages = ["\(restored) item\(restored == 1 ? "" : "s") put back."]
            if running > 0 { messages.append("\(running) left in the Trash because the cleanup is still running.") }
            if missing > 0 { messages.append("\(missing) no longer in the Trash.") }
            if occupied > 0 { messages.append("\(occupied) left in the Trash because the original location is occupied.") }
            if failed > 0 { messages.append("\(failed) couldn’t be restored. Check access in Settings.") }
            restoreMessage = messages.joined(separator: " ")
            isRestoring = false
            refreshHistory()
            if lastReceipt?.id == receipt.id {
                lastReceipt = receipts.first { $0.id == receipt.id }
            }
            refreshVolume()
        }
    }

    public func refreshHistory() {
        receipts = (try? journal?.receipts()) ?? []
        historyGeneration += 1
        let current = historyGeneration
        let saved = receipts
        Task {
            let missing = await Task.detached(priority: .utility) { Restorer.missingTrashItems(in: saved) }.value
            guard historyGeneration == current else { return }
            missingTrashItems = missing
        }
    }
}
