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
