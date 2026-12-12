import AppKit
import DesignSystem
import RakerFoundation
import RakerModel
import SwiftUI

/// Every cleanup: what moved where, how free space changed, how much of it has grown back since,
/// putting items back (asking where one goes when its place is taken), and saving a receipt as
/// text or PDF.
struct HistoryView: View {
    @Bindable var model: AppModel

    var body: some View {
        Group {
            if model.receipts.isEmpty {
                WorkspaceState(title: "No cleanups yet", symbol: "clock.arrow.circlepath",
                               detail: "Every cleanup is recorded here: what went to the Trash and can be put back, anything deleted permanently, and how free space changed.", tint: Palette.lagoon)
            } else {
                List {
                    ForEach(model.receipts) { receipt in
                        Section {
                            ReceiptSummary(receipt: receipt, appName: model.appName(for:))
                                .padding(Spacing.l)
                                .surfaceCard()
                            if let growBack = model.savedScans.growBack[receipt.id] {
                                GrowBackRow(growBack: growBack)
                            }
                            DisclosureGroup("Items") {
                                ForEach(receipt.items) { item in
                                    ExecutedItemRow(item: item, isMissingFromTrash: model.missingTrashItems.contains(item.id))
                                }
                            }
                            let restorable = receipt.items.filter { $0.isRestorable && !model.missingTrashItems.contains($0.id) }.count
                            HStack {
                                if receipt.state == .running {
                                    Text("This cleanup is still running. Items can be put back once it finishes.")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                } else if restorable > 0 {
                                    Button("Put Back \(restorable.formatted()) Item\(restorable == 1 ? "" : "s") from the Trash") {
                                        model.restore(receipt)
                                    }
                                    .disabled(model.isRestoring || model.trash.isEmptying)
                                }
                                Spacer()
                                ReceiptExportMenu(receipt: receipt, appName: model.appName(for:), missing: model.missingTrashItems)
                            }
                        } header: {
                            Label(receipt.startedAt.formatted(date: .complete, time: .shortened), systemImage: "clock")
                                .font(.headline)
                                .padding(.vertical, Spacing.xs)
                        }
                    }
                }
            }
        }
        .navigationTitle("Receipts")
        .toolbar {
            ToolbarItem {
                Button {
                    model.refreshHistory()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
        }
        .onAppear { model.refreshHistory() }
        // What came back of what each cleanup removed, from the saved scans made since.
        .task(id: model.receipts.map(\.id)) { await model.savedScans.refreshGrowBack(for: model.receipts) }
    }
}

struct ExecutedItemRow: View {
    let item: ExecutedItem
    var isMissingFromTrash = false

    var body: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 0) {
                Text(Paths.lastComponent(item.path))
                Text(abbreviated(item.path))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                // Put back under another name or in another folder: where it is now.
                if item.restoredAt != nil, let now = item.restoredPath {
                    Text("Now at \(abbreviated(now))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer()
            Text(status)
                .font(.caption)
                .foregroundStyle(.secondary)
            SizeText(item.size.allocated)
                .foregroundStyle(.secondary)
                .frame(minWidth: 70, alignment: .trailing)
        }
    }

    private var symbol: String {
        if item.restoredAt != nil { return "arrow.uturn.backward" }
        if item.wasEmptiedFromTrash { return "trash.slash" }
        switch item.outcome {
        case .interrupted: return "exclamationmark.arrow.triangle.2.circlepath"
        case .deleted: return "trash.slash"
        case .movedToTrash: return "trash"
        case .skipped: return "forward"
        case .failed: return "exclamationmark.triangle"
        }
    }

    private var tint: Color {
        if item.restoredAt != nil || item.wasEmptiedFromTrash { return .secondary }
        return switch item.outcome {
        case .interrupted: Palette.ochre
        case .deleted: Palette.expert
        case .movedToTrash: Palette.review
        case .skipped: .secondary
        case .failed: Palette.expert
        }
    }

    /// The receipt's own words, except for an item the Trash no longer holds.
    private var status: String {
        if item.restoredAt == nil, isMissingFromTrash { return "No longer in the Trash, can't be put back" }
        return item.outcomeDescription
    }

    private func abbreviated(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}
