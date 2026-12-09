import AppKit
import DesignSystem
import RakerFoundation
import RakerModel
import SwiftUI
import UniformTypeIdentifiers

/// The Settings window.
struct SettingsView: View {
    @Bindable var model: AppModel

    var body: some View {
        TabView(selection: $model.settingsTab) {
            AccessSettings(model: model)
                .tabItem { Label("Access", systemImage: "lock.shield") }
                .tag(AppModel.SettingsTab.access)
            ExclusionsSettings(model: model)
                .tabItem { Label("Exclusions", systemImage: "hand.raised") }
                .tag(AppModel.SettingsTab.exclusions)
            CleanupSettings(model: model)
                .tabItem { Label("Cleanup", systemImage: "trash") }
                .tag(AppModel.SettingsTab.cleanup)
            SavedScansSettings(model: model)
                .tabItem { Label("Saved Scans", systemImage: "chart.line.uptrend.xyaxis") }
                .tag(AppModel.SettingsTab.savedScans)
            StorageMonitorSettings(model: model.storageMonitor)
                .tabItem { Label("Storage Monitor", systemImage: "menubar.rectangle") }
                .tag(AppModel.SettingsTab.storageMonitor)
        }
        .scrollContentBackground(.hidden)
        .background(Palette.canvas)
        .frame(width: 640, height: 600)
    }
}

/// Where cleaned items go. Everything goes to the Trash unless the person chooses otherwise
/// here, and only for items that rebuild themselves.
struct CleanupSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.xl) {
                PanelHeading(title: "Cleanup", symbol: "trash",
                             detail: "Everything Raker cleans goes to the Trash, so you can put it back from Receipts until the Trash is emptied.",
                             tint: Palette.moss)
                AccessSection(title: "Caches and Temporary Files",
                              detail: "Items a cleanup rule marks as rebuilding themselves, such as app caches, temporary files and logs.") {
                    VStack(alignment: .leading, spacing: Spacing.s) {
                        Toggle(isOn: $model.permanentlyDeleteRebuildable) {
                            Text("Delete caches and temporary files permanently instead of moving them to the Trash")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text("They free their space at once but can't be put back; everything else, your own files included, still goes to the Trash.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(Spacing.xl)
        }
    }
}

/// Whether each full scan is saved for What Grew.
struct SavedScansSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.xl) {
                PanelHeading(title: "Saved Scans", symbol: "chart.line.uptrend.xyaxis",
                             detail: "What Grew compares saved scans of a folder to show what grew in between. A saved scan is only a record of names and sizes, kept on this Mac: nothing in it can be cleaned.",
                             tint: Palette.lagoon)
                AccessSection(title: "Save Automatically",
                              detail: "Each time a scan in Overview finishes, also one started from the menu bar.") {
                    VStack(alignment: .leading, spacing: Spacing.s) {
                        Toggle(isOn: $model.savesScansAutomatically) {
                            Text("Save each full scan for What Grew")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .disabled(!model.savedScans.isAvailable)
                        Text(model.savedScans.isAvailable
                             ? "Raker saves each finished scan once, keeping the items of at least the size set in What Grew, which starts at 10 MB each time Raker opens. A stopped scan isn't saved. Older saved scans are thinned as set under Keep Saved Scans in What Grew, and turning this off keeps the ones already saved."
                             : "Raker couldn't open its database, so it can't save scans.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(Spacing.xl)
        }
    }
}

/// Locations Raker leaves alone, and originals it always keeps.
struct ExclusionsSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            PanelHeading(title: "Exclusions", symbol: "hand.raised",
                         detail: "Raker leaves excluded locations out of cleanup suggestions. A locked original is always the copy that stays when it has duplicates.",
                         tint: Palette.ochre)
            if model.userRules.isEmpty {
                WorkspaceState(title: "No exclusions", symbol: "hand.raised",
                               detail: "Right-click any item and choose Never Suggest This or Lock as Original.", tint: Palette.ochre)
                .frame(maxHeight: .infinity)
            } else {
                List(model.userRules) { rule in
                    HStack(spacing: Spacing.s) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: rule.path))
                            .resizable()
                            .frame(width: 18, height: 18)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(Paths.lastComponent(rule.path))
                            Text(abbreviated(rule.path))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Badge(text: rule.kind == .exclude ? "Never suggested" : "Locked original",
                              tint: rule.kind == .exclude ? Palette.review : Palette.rebuildsAutomatically)
                        Button {
                            model.removeUserRule(rule)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .help("Remove this rule")
                    }
                }
            }
            HStack {
                Button("Exclude a Folder…") { model.isChoosingExclusion = true }
                    .prominentActionStyle()
                Spacer()
            }
        }
        .padding(Spacing.xl)
        .fileImporter(isPresented: $model.isChoosingExclusion, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result {
                model.addUserRule(.exclude, for: url.path)
            }
        }
    }

    private func abbreviated(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path == home || path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}
