import AppKit
import CleanEngine
import DesignSystem
import RakerFoundation
import RakerModel
import SafetyPolicy
import SwiftUI

/// The floating capsule at the bottom of the window: what's staged from every section, and
/// the way to review it.
struct TrayCapsule: View {
    @Bindable var model: AppModel

    var body: some View {
        let tray = model.tray
        HStack(spacing: Spacing.m) {
            SymbolTile(tray.isEmpty ? "tray" : "tray.full.fill",
                       tint: tray.isEmpty ? Palette.accent : Palette.moss, size: 36)
            if model.isTrayDropTarget {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Drop to add to the Tray")
                        .font(.headline)
                    Text("Nothing is removed until you review and clean.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            } else if tray.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    Text("The Tray is empty")
                        .font(.headline)
                    Text("Check items in any list, or drag them here, to stage them.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text("\(tray.count.formatted()) item\(tray.count == 1 ? "" : "s") in the Tray")
                        .font(.headline)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    HStack(spacing: Spacing.xxs) {
                        SizeText(tray.allocatedBytes)
                        if tray.reclaimableBytes < tray.allocatedBytes / 10 * 9 {
                            Text("· frees about")
                            SizeText(tray.reclaimableBytes)
                        }
                        // Permanent deletion is the exception; say so wherever the Tray shows.
                        let permanent = tray.items.filter { model.destination(of: $0.finding) == .delete }.count
                        if permanent > 0 {
                            Text("· \(permanent.formatted()) deleted permanently")
                                .foregroundStyle(Palette.expert)
                        }
                        let administered = AdministratorItems.of(tray.items.filter { model.destination(of: $0.finding) != .delete }).count
                        if administered > 0 {
                            Text("· \(administered.formatted()) need\(administered == 1 ? "s" : "") an administrator")
                                .foregroundStyle(Palette.ochre)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: Spacing.l)
                Button {
                    model.isReviewingTray = true
                } label: {
                    Label("Review…", systemImage: "sparkles")
                        .padding(.horizontal, Spacing.s)
                }
                .prominentActionStyle()
                .controlSize(.large)
                .disabled(model.isCleaning)
                .keyboardShortcut(.delete, modifiers: .command)
            }
        }
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.m)
        .frame(maxWidth: tray.isEmpty ? 330 : 500)
        .glassPanel(cornerRadius: Radius.panel)
        .overlay {
            if model.isTrayDropTarget {
                RoundedRectangle(cornerRadius: Radius.panel)
                    .strokeBorder(Palette.accent, lineWidth: 2)
            }
        }
        .scaleEffect(model.isTrayDropTarget ? 1.03 : 1)
        // Rows dragged from Downloads, Large & Old or Caches stage as checking them would.
        .dropDestination(for: String.self) { payloads, _ in
            guard model.stageDropped(payloads) else { return false }
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            return true
        } isTargeted: { model.isTrayDropTarget = $0 }
        .animation(Motion.snappy, value: tray.count)
        .animation(Motion.snappy, value: model.isTrayDropTarget)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tray")
    }
}

/// Everything staged, grouped by where it goes, before anything is removed. Items deleted
/// permanently, which only happens with the setting on, get a section of their own with their
/// count and the space they free at once, and cleaning them asks once more.
struct TrayReviewView: View {
    @Bindable var model: AppModel
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let items = model.tray.items
        let deleted = items.filter { model.destination(of: $0.finding) == .delete }
        let administered = AdministratorItems.of(items.filter { model.destination(of: $0.finding) != .delete })
        let administeredIDs = Set(administered.map(\.id))
        let trashed = items.filter { model.destination(of: $0.finding) != .delete && !administeredIDs.contains($0.id) }
        let notice = model.permanentDeletionNotice
        VStack(alignment: .leading, spacing: Spacing.l) {
            HStack(alignment: .center, spacing: Spacing.m) {
                PanelHeading(title: "Review the Tray", symbol: "tray.full.fill",
                             detail: "\(items.count.formatted()) item\(items.count == 1 ? "" : "s") · \(ByteCount(model.tray.allocatedBytes).formatted) · frees about \(ByteCount(model.tray.reclaimableBytes).formatted)")
                Button("Clear Tray") { model.clearTray() }
                    .disabled(items.isEmpty)
            }
            List {
                if !deleted.isEmpty {
                    Section {
                        ForEach(deleted) { TrayItemRow(item: $0, model: model, isDeletedPermanently: true) }
                    } header: {
                        let freed = deleted.reduce(UInt64(0)) { $0 &+ ($1.finding.size.reclaimable ?? 0) }
                        DestinationRow(symbol: "trash.slash", tint: Palette.expert,
                                       title: "Deleted permanently, can't be restored",
                                       detail: "They rebuild themselves. Deleting them frees about \(ByteCount(freed).formatted) at once, but they can't be put back.",
                                       findings: deleted.map(\.finding))
                    }
                }
                if !trashed.isEmpty {
                    Section {
                        ForEach(trashed) { TrayItemRow(item: $0, model: model) }
                    } header: {
                        DestinationRow(symbol: "trash", tint: Palette.review,
                                       title: "Moved to the Trash, can be put back",
                                       detail: "Put them back from Receipts until the Trash is emptied. Their space is freed when it is.",
                                       findings: trashed.map(\.finding))
                    }
                }
                if !administered.isEmpty {
                    Section {
                        ForEach(administered) { item in
                            TrayItemRow(item: item, model: model,
                                        administrator: .some(AdministratorItems.refusal(for: item.finding.path)))
                        }
                        AdministratorCommandRow(items: administered)
                    } header: {
                        DestinationRow(symbol: "lock.shield", tint: Palette.ochre,
                                       title: "Needs an administrator’s password",
                                       detail: "They’re in system folders that aren’t yours. After the rest, macOS asks for an administrator’s password, then Raker’s command-line tool moves them to your Trash\(AdministratorItems.stopsJobs(administered) ? " and stops the launch daemons and agents among them" : ""). In Terminal, sudo raker root restore puts them back.",
                                       findings: administered.map(\.finding))
                    }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .surfaceCard()
            .frame(minHeight: 260)
            permanentDeletionSetting(items: items)
            if !model.appsBlockingTray.isEmpty {
                Label("Quit \(model.appsBlockingTray.joined(separator: " and ")) first, or their items are skipped.",
                      systemImage: "app.badge.checkmark")
                    .foregroundStyle(Palette.expert)
                    .font(.callout)
            }
            HStack {
                Text("Every item is checked again just before it's removed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { model.isReviewingTray = false }
                    .keyboardShortcut(.cancelAction)
                // An ellipsis when another question follows: deleting permanently, or macOS's password prompt.
                Button("Clean \(items.count.formatted()) Item\(items.count == 1 ? "" : "s")\(notice == nil && administered.isEmpty ? "" : "…")") {
                    if notice == nil {
                        model.cleanTray()
                    } else {
                        model.isConfirmingPermanentDeletion = true
                    }
                }
                .prominentActionStyle()
                .keyboardShortcut(.defaultAction)
                .disabled(items.isEmpty || model.isCleaning)
            }
        }
        .padding(Spacing.xl)
        .frame(width: 640, height: 600)
        .background(Palette.canvas)
        .confirmationDialog(
            notice?.title ?? "", isPresented: $model.isConfirmingPermanentDeletion, titleVisibility: .visible,
            presenting: notice
        ) { notice in
            // The safe choice comes first and answers Return, so pressing Return twice never deletes
            // anything for good.
            Button("Move Everything to the Trash and Clean") { model.cleanTray() }
                .keyboardShortcut(.defaultAction)
            Button(notice.confirmTitle, role: .destructive) { model.cleanTray(permanentDeletionConfirmed: true) }
            Button("Cancel", role: .cancel) {}
        } message: { notice in
            Text(notice.message)
        }
    }

    /// Whether caches and temporary files skip the Trash, and where that's changed. Shown only
    /// when the Tray holds some.
    @ViewBuilder
    private func permanentDeletionSetting(items: [TrayItem]) -> some View {
        if items.contains(where: { $0.finding.isRuleMarkedRebuildable }) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                Group {
                    if model.permanentlyDeleteRebuildable {
                        Label("Caches and temporary files are deleted permanently, as set in Settings › Cleanup.",
                              systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Palette.expert)
                    } else {
                        Label("Caches and temporary files go to the Trash too, so you can put them back.",
                              systemImage: "arrow.uturn.backward")
                            .foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Cleanup Settings…") {
                    model.settingsTab = .cleanup
                    openSettings()
                }
            }
            .font(.callout)
        }
    }
}

struct TrayItemRow: View {
    let item: TrayItem
    let model: AppModel
    /// Marks the row, so an item that can't be put back stands out wherever the list scrolls.
    var isDeletedPermanently = false
    /// For an item that needs an administrator: nil when the root operations take it, otherwise
    /// why they leave it where it is.
    var administrator: String?? = nil

    var body: some View {
        HStack(spacing: Spacing.s) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: item.finding.path))
                .resizable()
                .frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 0) {
                Text(item.finding.displayName)
                    .lineLimit(1)
                Text(abbreviated(item.finding.path))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if isDeletedPermanently {
                Badge(text: "Deleted permanently", tint: Palette.expert)
            } else if let administrator {
                if let refusal = administrator {
                    Badge(text: "Stays: \(refusal)", tint: .secondary)
                        .help("Root operations never take this, so it stays where it is.")
                } else {
                    Badge(text: "Needs administrator", tint: Palette.ochre)
                        .help("macOS asks for an administrator’s password before it goes to your Trash.")
                }
            } else if let app = item.finding.managingApp {
                Badge(text: "Managed by \(model.managingAppName(app.name, bundleIDs: app.bundleIDs))", tint: Palette.ochre)
                    .help("You chose to remove it here, though the app keeps its own record of it.")
            } else {
                Badge(text: item.source.title, tint: .secondary)
            }
            SizeText(item.finding.size.allocated)
                .foregroundStyle(.secondary)
                .frame(minWidth: 64, alignment: .trailing)
            Button {
                model.unstage(item.id)
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help("Take out of the Tray")
            .accessibilityLabel("Take \(item.finding.displayName) out of the Tray")
        }
        .contextMenu {
            Button("Quick Look") { model.previewURL = URL(fileURLWithPath: item.finding.path) }
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.finding.path)])
            }
            Divider()
            Button("Take Out of the Tray") { model.unstage(item.id) }
        }
    }

    private func abbreviated(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}

/// The Tray's items that need an administrator: in a system folder a root operation may act on, such
/// as /Library/Caches, and not the person's to remove. Cleaning hands them, after the rest, to
/// `raker root remove` through macOS's administrator prompt (`AdministratorPrompt`).
enum AdministratorItems {
    static func of(_ items: [TrayItem]) -> [TrayItem] {
        items.filter { RootOperations.needsAdministrator($0.finding.path) }
    }

    /// Whether any of the items is a launch daemon's or agent's property list shown with its label,
    /// whose job cleaning stops once the file is in the Trash (`raker root remove --bootout`).
    static func stopsJobs(_ items: [TrayItem]) -> Bool {
        items.contains { item in
            guard item.finding.shownLaunchLabel != nil,
                  case .success(let target) = SafetyPolicy.rootTarget(item.finding.path, inAny: SafetyPolicy.RootScope.removal)
            else { return false }
            return target.scope.holdsLaunchJobs
        }
    }

    /// Why the root operations will leave the item where it is, from its path and kind, as cleaning
    /// will find it before handing the rest over; nil when they take it, as far as can be told before
    /// macOS's prompt. Everything is checked again then.
    static func refusal(for path: String) -> String? {
        switch RootOperations.refusalBeforeHandingOver(path) {
        case nil: nil
        case .path(.applesOwn): "Apple’s own"
        case .path(.notDirectlyInside): "not directly in its folder"
        case .path(.notPropertyList): "not a launchd .plist"
        case .path(.allowListFolder): "the folder itself stays"
        case .logFolder: "a log folder"
        case .wrongKind: "not a file"
        case .some: "outside what root operations take"
        }
    }
}

/// The exact command cleaning runs for the items that need an administrator, or why it can't.
struct AdministratorCommandRow: View {
    let items: [TrayItem]

    var body: some View {
        if let prompt = AdministratorPrompt.forThisApp() {
            // Only what's handed over: an item that stays never reaches the command.
            let job = RootJob(cleanupID: UUID(), personUID: getuid(), items: items.compactMap { item in
                guard case .file(let ref) = item.finding.subject, AdministratorItems.refusal(for: ref.path) == nil else { return nil }
                return RootJob.Item(path: ref.path, identity: ItemIdentity(device: ref.identity.device, inode: ref.identity.inode),
                                    label: item.finding.shownLaunchLabel)
            })
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text("The command macOS runs as root, once you give the password:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(job.commandLine(executable: prompt.executable, cleanup: "<this cleanup>"))
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .lineLimit(4)
                    .truncationMode(.middle)
            }
            .padding(.vertical, Spacing.xxs)
        } else {
            Label("Only Raker installed with make install can ask for the password, so these stay where they are.",
                  systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(Palette.expert)
        }
    }
}

extension TrayItem.Source {
    /// The name Tray rows show, as the area the source belongs to declares it; the stored name
    /// for a source no area declares.
    var title: String {
        Sidebar.traySourceNames[self] ?? rawValue
    }
}

extension Finding {
    /// The owning app's name for app data, otherwise the file's name.
    var displayName: String {
        for item in evidence {
            if case .owner(let name, _) = item { return name }
        }
        return Paths.lastComponent(path)
    }
}
