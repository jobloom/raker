#if DEBUG
import DesignSystem
import RakerModel
import SwiftUI
import VisualizationKit

/// A development-only surface for the M0 component and accessibility checks.
struct DesignGalleryView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.xl) {
                Text("Design Gallery").font(.largeTitle.bold())
                Text("Sample data in light, dark and right-to-left layouts. Use System Settings to check Increase Contrast, Reduce Transparency, Reduce Motion and VoiceOver.")
                    .foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 380), spacing: Spacing.l)], spacing: Spacing.l) {
                    column(title: "Light", scheme: .light, direction: .leftToRight)
                    column(title: "Dark", scheme: .dark, direction: .leftToRight)
                    column(title: "Right to left", scheme: .light, direction: .rightToLeft)
                }
            }
            .padding(Spacing.xl)
        }
        .frame(minWidth: 880, minHeight: 640)
        .background(Palette.canvas)
    }

    private func column(title: String, scheme: ColorScheme, direction: LayoutDirection) -> some View {
        VStack(alignment: .leading, spacing: Spacing.l) {
            Text(title).font(.title2.bold())
            PanelHeading(title: "Storage overview", symbol: "internaldrive", detail: "Recognizable items, explained.")
            HStack {
                ForEach(Array([Palette.moss, Palette.lagoon, Palette.ochre, Palette.iris].enumerated()), id: \.offset) { _, color in
                    RoundedRectangle(cornerRadius: Radius.control).fill(color).frame(height: 28)
                }
            }
            DiskRingView(segments: [
                .init(id: "documents", value: 40, color: Palette.lagoon, label: "Documents, 40 percent"),
                .init(id: "media", value: 60, color: Palette.ochre, label: "Media, 60 percent"),
            ]) {
                VStack { SizeText(4_096_000_000).font(.rakerMetric); Text("Sample folder").font(.caption) }
            }
            .frame(width: 180, height: 180)
            SizeBar(fraction: 0.65)
            HStack {
                Badge(text: "Rebuilds automatically", tint: Palette.moss)
                Badge(text: "Needs review", tint: Palette.lagoon)
            }
            ReceiptSummary(receipt: sampleReceipt, appName: { $0 })
                .padding(Spacing.l).surfaceCard()
            WorkspaceState(title: "Ready to scan", symbol: "viewfinder",
                           detail: "Start with a folder you recognize.") {
                Button("Sample action") {}.prominentActionStyle()
            }
            .frame(height: 300)
        }
        .padding(Spacing.l)
        .background(Palette.canvas, in: RoundedRectangle(cornerRadius: Radius.panel))
        .environment(\.colorScheme, scheme)
        .environment(\.layoutDirection, direction)
        .tint(Palette.accent)
    }

    private var sampleReceipt: CleanupReceipt {
        CleanupReceipt(id: UUID(), startedAt: Date(timeIntervalSince1970: 1_800_000_000),
                       finishedAt: Date(timeIntervalSince1970: 1_800_000_001), items: [
                        ExecutedItem(findingID: "sample", path: "/Sample/report.pdf", destination: .trash,
                                     size: .init(logical: 1_024_000, allocated: 1_024_000, reclaimable: 1_024_000),
                                     outcome: .movedToTrash(trashPath: "/Sample/Trash/report.pdf")),
                       ], spaceBefore: nil, spaceAfter: nil)
    }
}

struct DesignGalleryCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        CommandGroup(after: .help) {
            Button("Design Gallery") { openWindow(id: "design-gallery") }
                .keyboardShortcut("g", modifiers: [.command, .option])
        }
    }
}
#endif
