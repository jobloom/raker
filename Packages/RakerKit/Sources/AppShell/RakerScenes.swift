import AppKit
import DesignSystem
import QuickLook
import RakerFoundation
import SwiftUI

/// The app's scenes. The Xcode app target and the development runner both use this.
public struct RakerScenes: Scene {
    private let model: AppModel
    private let onMainWindowAppear: @MainActor () -> Void

    /// - Parameter model: Created once by the app and kept for its lifetime.
    public init(model: AppModel, onMainWindowAppear: @escaping @MainActor () -> Void = {}) {
        self.model = model
        self.onMainWindowAppear = onMainWindowAppear
    }

    public var body: some Scene {
        WindowGroup("Raker", id: "main") {
            RakerRootView(model: model)
                .onAppear {
                    onMainWindowAppear()
                    NSApp.setActivationPolicy(.regular)
                    model.storageMonitor.start()
                }
        }
        .defaultSize(width: 1120, height: 740)
        .windowToolbarStyle(.unified)
        .commands {
            SidebarCommands()
            CommandGroup(after: .sidebar) {
                Button(model.largestMode == .lens ? "Show as List" : "Show Space Lens") {
                    model.selection = .largest
                    model.largestMode = model.largestMode == .lens ? .list : .lens
                }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(model.report == nil)
            }
            CommandGroup(after: .help) {
                Button("Welcome to Raker") { model.showFirstRun() }
            }
            ItemCommands(model: model)
        }

        MenuBarExtra(isInserted: Binding(
            get: { model.storageMonitor.state.enabled },
            set: { model.storageMonitor.setEnabled($0) }
        )) {
            StorageMenuView(app: model, model: model.storageMonitor)
        } label: {
            Label {
                if model.storageMonitor.problem != nil {
                    Text("Storage unavailable")
                } else if let sample = model.storageMonitor.latest {
                    Text(ByteCount(sample.space.availableIncludingPurgeable).formatted)
                } else {
                    Text("Storage…")
                }
            } icon: { Image(systemName: "internaldrive") }
            .labelStyle(.titleAndIcon)
            .accessibilityLabel("Raker available storage")
            .accessibilityValue(
                model.storageMonitor.latest.map { ByteCount($0.space.availableIncludingPurgeable).formatted }
                    ?? "Unavailable")
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(model: model)
                .tint(Palette.accent)
        }
    }
}

/// The main window: sidebar, content and (later) inspector.
public struct RakerRootView: View {
    @Bindable private var model: AppModel

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        Group {
            if model.isShowingFirstRun {
                FirstRunView(model: model)
                    .transition(.opacity)
            } else {
                mainWindow
                    .transition(.opacity)
            }
        }
        .tint(Palette.accent)
        .frame(minWidth: 960, minHeight: 640)
        .animation(Motion.smooth, value: model.isShowingFirstRun)
    }

    private var mainWindow: some View {
        NavigationSplitView {
            SidebarView(model: model)
        } detail: {
            detail(for: model.selection ?? .overview)
                .scrollContentBackground(.hidden)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.canvas)
                .safeAreaInset(edge: .bottom) {
                    if showsTray {
                        TrayCapsule(model: model)
                            .padding(.horizontal, Spacing.m)
                            .padding(.bottom, Spacing.m)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                // Give native split views a flexible minimum even when a results header wraps.
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                .animation(Motion.smooth, value: showsTray)
                .sheet(isPresented: $model.isReviewingTray) {
                    TrayReviewView(model: model)
                }
                .inspector(isPresented: Binding(
                    get: { model.isShowingInspector && model.hasInspector },
                    set: { if model.hasInspector { model.isShowingInspector = $0 } }
                )) {
                    Group {
                        if model.selection == .largest {
                            LocationInspectorView(model: model)
                        } else {
                            InspectorView(model: model)
                        }
                    }
                    .inspectorColumnWidth(min: 260, ideal: 300, max: 420)
                }
                .toolbar {
                    if model.hasInspector {
                        ToolbarItem {
                            Button {
                                model.isShowingInspector.toggle()
                            } label: {
                                Label("Inspector", systemImage: "sidebar.right")
                            }
                            .help(model.isShowingInspector ? "Hide the inspector" : "Show the inspector")
                        }
                    }
                }
        }
        .overlay {
            if model.isCleaning {
                CleaningProgressView(progress: model.cleanupProgress)
            }
        }
        .sheet(isPresented: $model.isShowingReceipt) {
            if let receipt = model.lastReceipt {
                ReceiptView(receipt: receipt, appName: model.appName(for:)) {
                    model.restore(receipt)
                } onDone: {
                    model.isShowingReceipt = false
                }
            }
        }
        .quickLookPreview($model.previewURL)
    }

    /// The Tray shows wherever items can be staged, and everywhere once it holds something.
    private var showsTray: Bool {
        guard model.tray.isEmpty else { return true }
        switch model.selection ?? .overview {
        case .cleanup, .downloads, .largeAndOld, .duplicates, .applications, .leftovers: return true
        case .overview, .largest, .history, .growth: return false
        }
    }

    @ViewBuilder
    private func detail(for section: AppModel.Section) -> some View {
        switch section {
        case .overview:
            OverviewView(model: model)
        case .largest:
            LargestItemsView(model: model)
        case .downloads:
            PersonalFilesView(model: model, list: .downloads)
        case .largeAndOld:
            PersonalFilesView(model: model, list: .largeAndOld)
        case .duplicates:
            DuplicatesView(model: model)
        case .cleanup:
            CleanupView(model: model)
        case .applications:
            AppsView(model: model)
        case .leftovers:
            LeftoversView(model: model)
        case .history:
            HistoryView(model: model)
        case .growth:
            GrowthView(app: model, model: model.scanHistory)
        }
    }
}

struct SidebarView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Spacing.s) {
                RakerIcon().frame(width: 38, height: 38)
                Text("Raker")
                    .font(.system(size: 25, weight: .bold, design: .rounded))
            }
            .padding(.horizontal, Spacing.l)
            .padding(.vertical, Spacing.m)
            List(selection: $model.selection) {
                row(.overview)
                Section("Explore") {
                    ForEach([AppModel.Section.largest, .downloads, .largeAndOld, .duplicates]) { row($0) }
                }
                Section("Clean") { row(.cleanup) }
                Section("Apps") {
                    row(.applications)
                    row(.leftovers)
                }
                Section("History") { row(.growth); row(.history) }
            }
            .listStyle(.sidebar)
            .environment(\.defaultMinListRowHeight, 32)
            Divider()
            SettingsLink {
                Label("Settings", systemImage: "gearshape")
                    .font(.body.weight(.medium))
                    .padding(.vertical, Spacing.s)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(Spacing.m)
        }
        .navigationSplitViewColumnWidth(min: 210, ideal: 236, max: 280)
    }

    private func row(_ section: AppModel.Section) -> some View {
        Label {
            Text(section.title)
        } icon: {
            SidebarIcon(section: section)
        }
        .tag(section)
    }
}

/// A section's symbol in its color, except on a selected row highlighted with the accent,
/// where it takes the selection's high-contrast foreground like the title beside it.
private struct SidebarIcon: View {
    let section: AppModel.Section
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Image(systemName: section.symbol)
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(prominence == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(section.tint))
    }
}

/// The Item menu: actions on the item in focus, with the same effect as the inspector's buttons.
struct ItemCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandMenu("Item") {
            let finding = model.inspectedFinding
            Button("Quick Look") {
                if let finding { model.previewURL = URL(fileURLWithPath: finding.path) }
            }
            .keyboardShortcut("y", modifiers: .command)
            .disabled(finding == nil)
            Button("Reveal in Finder") {
                if let finding { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: finding.path)]) }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(finding == nil)
            Divider()
            Button(finding.map { model.tray.contains($0.id) } == true ? "Take Out of the Tray" : "Add to Tray") {
                if let finding { model.toggleStaged(finding) }
            }
            .disabled(finding == nil || finding.map { model.isKeptCopy($0) || $0.isSynced } == true)
            Button("Never Suggest This") {
                if let finding { model.addUserRule(.exclude, for: finding.path) }
            }
            .disabled(finding == nil)
            Button("Lock as Original") {
                if let finding { model.addUserRule(.lockOriginal, for: finding.path) }
            }
            .disabled(finding == nil)
            Divider()
            Button(model.isShowingInspector && model.hasInspector ? "Hide Inspector" : "Show Inspector") {
                model.isShowingInspector.toggle()
            }
            .keyboardShortcut("i", modifiers: [.command, .option])
            .disabled(!model.hasInspector)
        }
    }
}
