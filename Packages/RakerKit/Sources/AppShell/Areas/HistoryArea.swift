import CleanEngine
import DesignSystem
import Foundation
import RakerModel
import ScanEngine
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
        scanFinished: { app, report in app.saveScanAutomatically(report) },
        windowsClosed: { app in app.savedScans.releaseComparison() })
}

// MARK: - History's feature models

extension AppModel {
    /// Saved scans and What Grew. Kept apart from the live scan, so nothing in them can be staged.
    public var savedScans: SavedScansModel {
        featureModel { SavedScansModel(database: database, directory: snapshotDirectory) }
    }

    /// Saves a full scan from the Overview for What Grew, once, when Settings › Saved Scans
    /// says so, with the items of at least the size chosen in What Grew. A stopped scan never
    /// gets here. What Grew compares it at once while it's the section shown, and otherwise
    /// when it next appears, so a scan doesn't read saved scans for a screen nobody's looking at.
    func saveScanAutomatically(_ report: ScanReport) {
        guard savesScansAutomatically, report.completed, savedScans.isAvailable else { return }
        savedScans.queueSave(report, comparing: selection == .growth)
    }

    // Putting a cleanup's items back from the Trash (`restore(_:)`) is with the Trash, in
    // CleanArea.swift: it asks for another name or folder when an item's place is taken.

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
