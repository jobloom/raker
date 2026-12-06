import AppKit
import DesignSystem
import DuplicateEngine
import RakerFoundation
import RakerModel
import SwiftUI

/// Identical files, verified byte for byte. One copy of each set always stays.
struct DuplicatesView: View {
    @Bindable var model: AppModel

    var body: some View {
        content
            .navigationTitle("Duplicates")
            .toolbar {
                ToolbarItem {
                    Picker("Copy to keep", selection: $model.duplicateStrategy) {
                        ForEach(SurvivorStrategy.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .help("Which copy Raker suggests keeping in each set")
                    .disabled(model.duplicateSets.isEmpty)
                }
                ToolbarItem {
                    Button {
                        model.isShowingPreferredFolders = true
                    } label: {
                        Label("Preferred Folders", systemImage: "star.square.on.square")
                    }
                    .help("Keep the copies in folders you choose, in every set")
                    .popover(isPresented: $model.isShowingPreferredFolders, arrowEdge: .bottom) {
                        PreferredFoldersView(model: model)
                    }
                }
                ToolbarItem {
                    Button {
                        model.findDuplicates()
                    } label: {
                        Label("Compare Again", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.report == nil || model.duplicatesPhase == .scanning || model.isCleaning)
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        if model.report == nil {
            FolderScanPrompt(section: .duplicates, detail: "Scan a folder first, then Raker compares the files in it.", model: model)
        } else {
            switch model.duplicatesPhase {
            case .idle:
                WorkspaceState(title: "Find duplicates in \(model.scope.title)", symbol: "square.on.square",
                               detail: "Raker compares file contents byte for byte, on this Mac. Files in iCloud that aren't downloaded are left alone.", tint: Palette.iris) {
                    Button("Find Duplicates") { model.findDuplicates() }
                        .prominentActionStyle()
                }
            case .scanning:
                VStack(spacing: Spacing.m) {
                    if let progress = model.duplicateProgress, progress.filesToHash > 0 {
                        ProgressView(value: progress.fraction)
                            .frame(width: 320)
                        Text("Comparing \(progress.filesHashed.formatted()) of \(progress.filesToHash.formatted()) files…")
                            .monospacedDigit()
                            .contentTransition(.numericText())
                    } else {
                        ProgressView("Looking for files of the same size…")
                    }
                    Button("Cancel") { model.cancelDuplicates() }
                }
            case .failed(let message):
                WorkspaceState(title: "Couldn't compare files", symbol: "exclamationmark.triangle",
                               detail: message, tint: Palette.ochre)
            case .finished:
                if model.duplicateSets.isEmpty {
                    WorkspaceState(title: "No duplicates", symbol: "checkmark.circle",
                                   detail: "Every file in \(model.scope.title) is unique.", tint: Palette.iris)
                } else {
                    results
                }
            }
        }
    }

    private var results: some View {
        let frees = model.duplicateSets.reduce(UInt64(0)) { $0 &+ $1.reclaimable(keeping: model.keeper(of: $1).path) }
        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: Spacing.m) {
                PanelHeading(title: "Up to \(ByteCount(frees).formatted) to free", symbol: "square.on.square",
                             detail: "\(model.duplicateSets.count.formatted()) duplicate set\(model.duplicateSets.count == 1 ? "" : "s"). The star marks the copy that stays\(model.preferredFolders.isEmpty ? "" : ", in your preferred folders first"), and a copy an app manages always does.",
                             tint: Palette.iris)
                HStack {
                    Button("Select All Duplicates") { model.selectAllDuplicates() }
                    if !model.duplicatesSelection.isEmpty {
                        Button("Remove from Tray") { model.duplicatesSelection = [] }
                    }
                }
            }
            .padding(Spacing.l)
            .background(Palette.paper)
            Divider()
            List(selection: $model.inspectedIDs[.duplicates]) {
                ForEach(model.duplicateSets) { set in
                    DuplicateSetSection(set: set, model: model)
                }
            }
            .reviewKeyboard(model)
        }
    }
}

struct DuplicateSetSection: View {
    let set: DuplicateSet
    @Bindable var model: AppModel

    var body: some View {
        let keeper = model.keeper(of: set)
        Section {
            ForEach(set.files) { file in
                HStack(spacing: Spacing.s) {
                    if file.path == keeper.path {
                        Image(systemName: "star.fill")
                            .foregroundStyle(.yellow)
                            .frame(width: 16)
                            .help("This copy stays")
                    } else if file.isProtected {
                        Image(systemName: "lock.fill")
                            .foregroundStyle(Palette.ochre)
                            .frame(width: 16)
                            .help("An app manages this copy, so it stays")
                    } else {
                        Toggle(isOn: Binding(
                            get: { model.duplicatesSelection.contains(file.path) },
                            set: { isOn in
                                if isOn { model.duplicatesSelection.insert(file.path) } else { model.duplicatesSelection.remove(file.path) }
                            }
                        )) {
                            EmptyView()
                        }
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                        .frame(width: 16)
                    }
                    Image(nsImage: NSWorkspace.shared.icon(forFile: file.path))
                        .resizable()
                        .frame(width: 18, height: 18)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(abbreviated((file.path as NSString).deletingLastPathComponent))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("Modified \(file.modified.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let managed = file.managedBy {
                        Badge(text: "Stays: managed by \(model.managingAppName(managed.app, bundleIDs: managed.bundleIDs))",
                              tint: Palette.ochre)
                            .help(managed.explanation)
                    } else if file.path == keeper.path {
                        Badge(text: "Stays", tint: Palette.rebuildsAutomatically)
                    } else if !set.files.contains(where: \.isProtected) {
                        Button("Keep This One") { model.keep(file, in: set) }
                            .buttonStyle(.borderless)
                            .font(.caption)
                    }
                }
                .contextMenu {
                    Button("Quick Look") { model.previewURL = URL(fileURLWithPath: file.path) }
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)])
                    }
                    Divider()
                    Button("Lock as Original") { model.addUserRule(.lockOriginal, for: file.path) }
                    Button("Never Suggest This") { model.addUserRule(.exclude, for: file.path) }
                }
                .tag(file.path)
            }
        } header: {
            HStack(spacing: Spacing.s) {
                Text((keeper.path as NSString).lastPathComponent)
                    .font(.headline)
                Text("\(set.files.count) copies × \(ByteCount(set.size).formatted)")
                    .foregroundStyle(.secondary)
                Spacer()
                if set.sharesAllData {
                    Text("Copies share their data: removing them frees nothing")
                        .font(.caption)
                        .foregroundStyle(Palette.expert)
                } else {
                    Text("Frees \(ByteCount(set.reclaimable(keeping: keeper.path)).formatted)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func abbreviated(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path == home || path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}

/// Folders whose copies stay, highest-ranked first: in each set, the copy in the highest folder
/// that holds one is kept. A locked original still wins, and a copy an app manages always stays.
struct PreferredFoldersView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Text("Preferred Folders")
                .font(.headline)
            Text("In each set, the copy in the highest folder on this list stays. A locked original still wins, and a copy an app manages always stays.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.preferredFolders.isEmpty {
                Text("No preferred folders yet.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else {
                VStack(spacing: Spacing.xs) {
                    ForEach(Array(model.preferredFolders.enumerated()), id: \.element.id) { position, rule in
                        row(rule, position: position)
                    }
                }
            }
            HStack {
                Button("Add Folder…") { model.isChoosingPreferredFolder = true }
                Spacer()
            }
        }
        .padding(Spacing.l)
        .frame(width: 420)
        .fileImporter(isPresented: $model.isChoosingPreferredFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result {
                model.addPreferredFolder(url.path)
            }
        }
    }

    private func row(_ rule: UserRule, position: Int) -> some View {
        HStack(spacing: Spacing.s) {
            Text((position + 1).formatted())
                .font(.callout.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Image(nsImage: NSWorkspace.shared.icon(forFile: rule.path))
                .resizable()
                .frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 0) {
                Text(Paths.lastComponent(rule.path))
                    .lineLimit(1)
                Text(abbreviated(rule.path))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button {
                model.movePreferredFolder(rule, by: -1)
            } label: {
                Image(systemName: "chevron.up")
            }
            .disabled(position == 0)
            .accessibilityLabel("Move \(Paths.lastComponent(rule.path)) up")
            Button {
                model.movePreferredFolder(rule, by: 1)
            } label: {
                Image(systemName: "chevron.down")
            }
            .disabled(position == model.preferredFolders.count - 1)
            .accessibilityLabel("Move \(Paths.lastComponent(rule.path)) down")
            Button {
                model.removePreferredFolder(rule)
            } label: {
                Image(systemName: "minus.circle")
            }
            .help("Remove this folder")
            .accessibilityLabel("Remove \(Paths.lastComponent(rule.path))")
        }
        .buttonStyle(.borderless)
    }

    private func abbreviated(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path == home || path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}
