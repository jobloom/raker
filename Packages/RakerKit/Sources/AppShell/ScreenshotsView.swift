import AppKit
import DesignSystem
import RakerFoundation
import RakerModel
import ScanEngine
import SwiftUI

/// Explore › Screenshots & Media: screenshots and screen recordings by month, each checked one
/// by one or a month at a time and moved to the Trash, and what Music, TV and Podcasts keep
/// downloaded, with a way to each app, which removes its own downloads.
struct ScreenshotsView: View {
    @Bindable var app: AppModel
    @Bindable var model: ScreenshotsModel

    var body: some View {
        content
            .navigationTitle("Screenshots & Media")
            .toolbar {
                ToolbarItem {
                    Button {
                        app.findScreenshots()
                    } label: {
                        Label("Look Again", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.phase == .scanning || app.isCleaning)
                    .help("Look for screenshots and measure downloaded media again")
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .idle:
            WorkspaceState(
                title: "Screenshots & Media", symbol: "camera.viewfinder",
                detail: "Find the screenshots and screen recordings piling up where macOS saves them, and wherever "
                    + "Spotlight knows of them, by month, and see how much Music, TV and Podcasts keep downloaded. "
                    + "Nothing is chosen for you.",
                tint: Palette.iris
            ) {
                Button("Find Screenshots") { app.findScreenshots() }
                    .prominentActionStyle()
            }
        case .scanning where model.summary == nil:
            WorkspaceState(title: "Finding screenshots", symbol: "camera.viewfinder",
                           detail: "Looking where screenshots are saved, asking Spotlight, and measuring downloaded media.") {
                ProgressView().controlSize(.small)
                Button("Stop") { model.cancel() }
            }
        case .failed(let message):
            WorkspaceState(title: "Couldn't look", symbol: "exclamationmark.triangle", detail: message, tint: Palette.ochre)
        case .scanning, .finished:
            VStack(spacing: 0) {
                header
                Divider()
                if model.findings.isEmpty {
                    WorkspaceState(title: "No screenshots", symbol: "checkmark.circle",
                                   detail: "None where macOS saves them, and none Spotlight knows of in your home folder.",
                                   tint: Palette.iris) {}
                } else {
                    FindingsTable(
                        groups: model.months, selection: $app.screenshotsSelection,
                        inspected: $app.inspectedIDs[.screenshots],
                        sortOrder: $model.sortOrder,
                        isExpanded: { month in expansion(of: month) },
                        isBulkSelectable: app.isBulkSelectable,
                        onGroup: { month, selected in app.setScreenshotMonth(month, selected: selected) },
                        onPreview: { app.previewURL = $0 },
                        onRule: { kind, path in app.addUserRule(kind, for: path) },
                        managingApp: { finding in
                            finding.managingApp.map { app.managingAppName($0.name, bundleIDs: $0.bundleIDs) }
                        },
                        onOpenApp: { path in app.canOpenManagingApp(for: path) ? { app.openManagingApp(for: path) } : nil }
                    )
                    .environment(\.defaultMinListRowHeight, 32)
                    .reviewKeyboard(app)
                }
            }
        }
    }

    private func expansion(of month: FindingGroup) -> Binding<Bool> {
        Binding(get: { !model.collapsedMonths.contains(month.id) },
                set: { open in
                    if open { model.collapsedMonths.remove(month.id) } else { model.collapsedMonths.insert(month.id) }
                })
    }

    private var header: some View {
        let count = model.findings.count
        return VStack(alignment: .leading, spacing: Spacing.m) {
            PanelHeading(
                title: count == 0 ? "Screenshots & Media"
                    : "\(ByteCount(model.bytes).formatted) in \(count.formatted()) screenshot\(count == 1 ? "" : "s")",
                symbol: AppModel.Section.screenshots.symbol,
                detail: "From \(folderName) and wherever else Spotlight knows of them in your home folder, by the month "
                    + "they were taken. Check the ones to stage, or drag them to the Tray. Each goes to the Trash.",
                tint: AppModel.Section.screenshots.tint)
            .fixedSize(horizontal: false, vertical: true)
            ForEach(notices, id: \.self) { notice in
                Label(notice, systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.summary?.folderRefused == true {
                AccessSettingsButton(model: app)
            }
            if count > 0 {
                HStack {
                    Button("Invert Selection") { app.invertScreenshotSelection() }
                        .help("Check what isn't checked and uncheck what is. Synced items keep their state.")
                    Button("Remove from Tray") { app.screenshotsSelection = [] }
                        .disabled(app.screenshotsSelection.isEmpty)
                }
            }
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack(alignment: .top, spacing: Spacing.m) {
                    ForEach(model.media) { media in
                        MediaCard(media: media)
                    }
                }
                Text("Downloaded media: each app removes its own downloads. Control-click a downloaded item there and "
                    + "choose Remove Download.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(Spacing.l)
        .background(Palette.paper)
    }

    /// The screenshot folder as people know it: "Desktop", or the path of the one they chose.
    private var folderName: String {
        guard let location = model.summary?.location else { return "the screenshot folder" }
        let home = model.home
        if location.folder == Paths.join(home, "Desktop") { return "the Desktop" }
        return location.folder.hasPrefix(home + "/") ? "~" + location.folder.dropFirst(home.count) : location.folder
    }

    /// What the last search couldn't do.
    private var notices: [String] {
        guard let summary = model.summary else { return [] }
        var notices: [String] = []
        if summary.folderRefused {
            notices.append("macOS kept Raker out of \(folderName), so screenshots there aren't listed. "
                + "Allow Raker in Access Settings, then look again.")
        }
        if !summary.spotlightAnswered {
            notices.append("Spotlight didn't answer, so only \(folderName) was looked in.")
        }
        if summary.notRead > 0 {
            notices.append("\(summary.notRead.formatted()) more Spotlight knows of are in folders macOS hasn't let Raker read yet, "
                + "such as Documents. Allow them in Access Settings to list them.")
        }
        return notices
    }

}

/// What one media app keeps downloaded, and the way to it: the app removes its own downloads,
/// and its button's help says how.
private struct MediaCard: View {
    let media: MediaDownloads

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: Spacing.s) {
                if let url = appURL {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                        .resizable()
                        .frame(width: 20, height: 20)
                }
                Text(media.app.name).font(.headline)
                Spacer(minLength: Spacing.s)
                if !media.notRead, !media.folders.isEmpty, media.bytes > 0 {
                    SizeText(media.bytes).foregroundStyle(.secondary)
                }
            }
            Text(summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.tail)
                .help(summary)
            if let url = appURL {
                Button("Open \(media.app.name)") {
                    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                }
                .controlSize(.small)
                .help(media.app.howToRemove)
            }
        }
        .padding(Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .surfaceCard()
        .accessibilityElement(children: .contain)
    }

    private var appURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: media.app.bundleID)
    }

    /// What's there, in a line or two.
    private var summary: String {
        if media.notRead { return "Not measured: macOS hasn't let Raker read other apps' data yet." }
        if media.isRefused, media.bytes == 0 { return "macOS kept Raker out of its folder." }
        if media.folders.isEmpty || media.bytes == 0 { return "Nothing downloaded." }
        let parts = media.parts.prefix(3).map { "\($0.name) \(ByteCount($0.bytes).formatted)" }
        return (parts.isEmpty ? media.app.whatsKept : parts.joined(separator: " · "))
            + (media.isPartial ? " Part of it couldn't be read." : "")
    }
}
