import AppCatalog
import AppKit
import DesignSystem
import RakerFoundation
import SwiftUI

/// What removed apps left in the Library, by app, ready to remove through the Tray.
struct LeftoversView: View {
    @Bindable var model: AppModel

    var body: some View {
        content
            .navigationTitle("Leftovers")
            .toolbar {
                ToolbarItem {
                    Button {
                        model.loadLeftovers()
                    } label: {
                        Label("Look Again", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.leftoversPhase == .scanning)
                }
            }
            .onAppear {
                if model.leftoversPhase == .idle { model.loadLeftovers() }
            }
    }

    @ViewBuilder
    private var content: some View {
        if model.leftovers.isEmpty {
            if model.leftoversPhase == .scanning {
                ProgressView("Looking for leftovers…")
                    .controlSize(.large)
            } else {
                WorkspaceState(title: "No leftovers", symbol: "checkmark.seal",
                               detail: "No removed app left anything in your Library.", tint: Palette.ochre)
            }
        } else {
            List {
                Section {
                    header
                }
                ForEach(model.leftovers) { leftovers in
                    Section {
                        ForEach(leftovers.files) { file in
                            if let data = file.removedAppData {
                                // What the app managed: listed with its size, never chosen, and checking it asks.
                                VStack(alignment: .leading, spacing: Spacing.xxs) {
                                    let size = model.leftoverMeasurements[file.path].map { " (\(ByteCount($0.size.allocated).formatted))" } ?? ""
                                    Text(data.title + size)
                                        .font(.callout.weight(.medium))
                                    Text(data.note)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                    AppFileRow(file: file, id: "leftovers:\(file.path)", selection: $model.leftoversSelection,
                                               measurement: model.leftoverMeasurements[file.path], model: model)
                                }
                                .padding(.vertical, Spacing.xxs)
                            } else {
                                AppFileRow(file: file, id: "leftovers:\(file.path)", selection: $model.leftoversSelection,
                                           measurement: model.leftoverMeasurements[file.path], model: model)
                            }
                        }
                    } header: {
                        HStack {
                            Text(leftovers.appName.map { "\($0), moved to the Trash" } ?? leftovers.bundleID)
                                .textSelection(.enabled)
                                .help(leftovers.bundleID)
                            Spacer()
                            if isMeasured {
                                SizeText(model.size(of: leftovers))
                            }
                        }
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    private var isMeasured: Bool {
        !model.leftoverMeasurements.isEmpty
    }

    private var header: some View {
        let total = model.leftovers.reduce(UInt64(0)) { $0 &+ model.size(of: $1) }
        let hasCertain = model.leftovers.contains { $0.files.contains(where: \.isPreselected) }
        return VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(alignment: .firstTextBaseline) {
                Label("Left behind by removed apps", systemImage: "app.dashed")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Palette.ochre)
                Spacer()
                if isMeasured {
                    SizeText(total)
                        .font(.rakerMetric)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            Text("""
            Only what macOS knew as an app counts: one that had a sandbox or saved windows, or a background \
            agent whose program is gone. Files no installed app could use are chosen for you, and everything \
            goes to the Trash. A removed app's library and settings are listed but never chosen: keep them if \
            you might install it again.
            """)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                model.stageCertainLeftovers()
            } label: {
                Label("Remove Leftovers…", systemImage: "trash")
                    .padding(.horizontal, Spacing.xs)
            }
            .prominentActionStyle()
            .disabled(!hasCertain)
            .help("Put the leftovers Raker is certain of in the Tray, then review")
            Toggle("When an app is moved to the Trash, offer to review what it left", isOn: Binding(
                get: { model.appRemoval.watchesTrash },
                set: { isOn in
                    model.appRemoval.watchesTrash = isOn
                    if isOn { model.appRemoval.requestNotificationPermission() }
                }
            ))
            .font(.callout)
            .help("Raker watches the Trash while it runs, in its window or the menu bar, and shows a notification that opens the app's leftovers here")
        }
        .padding(Spacing.l)
        .surfaceCard(cornerRadius: Radius.panel)
    }
}
