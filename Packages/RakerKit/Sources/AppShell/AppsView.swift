import AppCatalog
import AppKit
import DesignSystem
import RakerFoundation
import ScanEngine
import SwiftUI

/// The apps on the Mac with their size, source and architecture: every app that can be
/// removed, wherever it is, and under its own filter the ones that are part of macOS. For the
/// selected app, every file Raker found for it, ready to uninstall or reset through the Tray.
struct AppsView: View {
    @Bindable var model: AppModel

    /// Where Raker looks for apps.
    nonisolated static let whereRakerLooks = "Raker looks in /Applications and ~/Applications and the folders inside them, at macOS's "
        + "own apps, and asks Spotlight for apps anywhere else, such as in Downloads or on another drive."

    var body: some View {
        content
            .navigationTitle("Applications")
            .toolbar {
                ToolbarItem {
                    Picker("Show", selection: $model.appFilter) {
                        ForEach(AppFilter.allCases, id: \.self) { filter in
                            Text("\(filter.title) (\(model.appCount(filter).formatted()))").tag(filter)
                        }
                    }
                    .help("Every app you can remove, the ones outside the Applications folders, or macOS's own")
                }
                ToolbarItem {
                    Picker("Sort by", selection: $model.appSort) {
                        Text("Largest First").tag(AppModel.AppSort.size)
                        Text("Name").tag(AppModel.AppSort.name)
                        Text("Least Recently Opened").tag(AppModel.AppSort.lastOpened)
                    }
                    .help("How to sort the apps")
                }
                ToolbarItem {
                    Button {
                        model.loadApps()
                    } label: {
                        Label("Look Again", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.appsPhase == .scanning)
                }
            }
            .onAppear {
                if model.appsPhase == .idle { model.loadApps() }
            }
            // An app dropped here opens, wherever it is.
            .dropDestination(for: URL.self) { urls, _ in
                model.openDroppedApps(urls)
            }
            .alert(model.appRemoval.quitQuestion?.title ?? "",
                   isPresented: Binding(get: { model.appRemoval.quitQuestion != nil }, set: { if !$0 { model.cancelQuit() } }),
                   presenting: model.appRemoval.quitQuestion) { question in
                Button(question.confirmTitle, role: question.isForcing ? .destructive : nil) { model.confirmQuit() }
                Button("Cancel", role: .cancel) { model.cancelQuit() }
            } message: { question in
                Text(question.message)
            }
            .confirmationDialog(model.appRemoval.receiptQuestion?.title ?? "",
                                isPresented: Binding(get: { model.appRemoval.isAskingAboutReceipts },
                                                     set: { model.appRemoval.isAskingAboutReceipts = $0 }),
                                titleVisibility: .visible, presenting: model.appRemoval.receiptQuestion) { question in
                // The question shown, not the model's: closing the dialog may clear that first.
                Button("Forget", role: .destructive) { model.forgetReceipts(question) }
                Button("Cancel", role: .cancel) { model.appRemoval.cancelForgettingReceipts() }
            } message: { question in
                Text(question.message)
            }
    }

    @ViewBuilder
    private var content: some View {
        VStack(spacing: 0) {
            AppRemovalNotices(model: model)
            apps
        }
    }

    @ViewBuilder
    private var apps: some View {
        if model.installedApps.isEmpty {
            if model.appsPhase == .scanning {
                ProgressView("Finding your apps…")
                    .controlSize(.large)
            } else {
                WorkspaceState(title: "No apps found", symbol: "square.grid.2x2",
                               detail: Self.whereRakerLooks + " Drop an app here to open it.", tint: Palette.iris)
            }
        } else {
            HStack(spacing: 0) {
                appList
                    .frame(minWidth: 240, idealWidth: 290, maxWidth: 320)
                Divider()
                AppDetailView(model: model)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private var appList: some View {
        // Filtered and sorted on every read, so worked out once per update.
        let apps = model.visibleApps
        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(model.appsHeadline)
                    .font(.headline)
                Text(model.appsDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding([.horizontal, .top], Spacing.m)
            SearchField(prompt: "Search apps", text: $model.appSearch)
                .padding(Spacing.m)
            List(selection: $model.selectedAppPath) {
                ForEach(apps) { app in
                    AppRow(app: app, size: model.appSizes[app.path], lastOpened: model.appLastOpened[app.path],
                           isRunning: model.isRunning(app))
                        .tag(app.path)
                }
            }
            .listStyle(.inset)
            .overlay {
                if apps.isEmpty {
                    if model.appSearch.isEmpty {
                        ContentUnavailableView(model.appFilter.emptyTitle, systemImage: "square.grid.2x2",
                                               description: Text(model.appFilter.emptyDetail))
                    } else {
                        ContentUnavailableView.search(text: model.appSearch)
                    }
                }
            }
            Divider()
            let intel = apps.filter { $0.architecture == .intel }.count
            Text("\(model.appFilter.title): \(apps.count.formatted()) shown" + (intel > 0 ? " · \(intel.formatted()) for Intel only" : ""))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(Spacing.s)
        }
    }
}

/// The system search field: it shows a focus ring, clears with Escape or its clear button,
/// and VoiceOver reads it as a search field.
struct SearchField: NSViewRepresentable {
    let prompt: String
    @Binding var text: String
    /// Large on its own above a list; smaller beside other controls.
    var controlSize: NSControl.ControlSize = .large

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = prompt
        field.controlSize = controlSize
        field.font = .systemFont(ofSize: NSFont.systemFontSize(for: controlSize))
        // Report every keystroke, and clearing, as it happens.
        field.sendsSearchStringImmediately = true
        field.target = context.coordinator
        field.action = #selector(Coordinator.searchChanged(_:))
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.text = $text
        if field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    @MainActor
    final class Coordinator: NSObject {
        var text: Binding<String>

        init(text: Binding<String>) {
            self.text = text
        }

        @objc func searchChanged(_ field: NSSearchField) {
            text.wrappedValue = field.stringValue
        }
    }
}

struct AppRow: View {
    let app: AppBundleInfo
    let size: UInt64?
    let lastOpened: Date?
    let isRunning: Bool

    var body: some View {
        HStack(spacing: Spacing.m) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: app.path))
                .resizable()
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                HStack(spacing: Spacing.xs) {
                    Text(app.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    if app.architecture == .intel {
                        Badge(text: "Intel", tint: Palette.expert)
                    }
                    if isRunning {
                        Image(systemName: "circle.fill")
                            .font(.system(size: 6))
                            .foregroundStyle(Palette.rebuildsAutomatically)
                            .help("Running")
                    }
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !app.kindBadges.isEmpty {
                    // One badge on one line, so a narrow list never wraps it.
                    Badge(text: app.kindBadges.joined(separator: " · "), tint: Palette.expert)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: Spacing.s)
            if let size {
                SizeText(size)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
                    .controlSize(.mini)
            }
        }
        .padding(.vertical, Spacing.xs)
    }

    private var subtitle: String {
        var parts: [String] = []
        if let version = app.version { parts.append(version) }
        if let lastOpened {
            parts.append("opened " + lastOpened.formatted(.relative(presentation: .named)))
        } else {
            parts.append("never opened")
        }
        return parts.joined(separator: " · ")
    }
}

/// The selected app and everything Raker found for it.
struct AppDetailView: View {
    @Bindable var model: AppModel

    var body: some View {
        if let app = model.selectedApp {
            List {
                Section {
                    header(app)
                    actions(app)
                    notes(app)
                }
                if model.appFilesPhase == .scanning {
                    Section {
                        ProgressView("Looking for its files…")
                            .frame(maxWidth: .infinity)
                    }
                }
                ForEach(AppFile.Kind.allCases, id: \.self) { kind in
                    let files = model.appFiles.filter { $0.kind == kind && $0.managedBy == nil }
                    if !files.isEmpty {
                        Section(kind.title) {
                            ForEach(files) { file in
                                AppFileRow(file: file, id: "apps:\(file.path)", selection: $model.appsSelection,
                                           measurement: model.appFileMeasurements[file.path], isEnabled: app.isRemovable,
                                           model: model)
                            }
                        }
                    }
                }
                managedData(app)
                receipts(app)
            }
            .listStyle(.inset)
            .id(app.path)
        } else {
            WorkspaceState(title: "Select an app", symbol: "square.grid.2x2",
                           detail: "See everything an app keeps on your Mac, then uninstall it or reset it.", tint: Palette.iris)
        }
    }

    private func header(_ app: AppBundleInfo) -> some View {
        let appSize = model.appFileMeasurements[app.path]?.size.allocated ?? model.appSizes[app.path] ?? 0
        let dataSize = model.appFiles.filter { $0.kind != .application }
            .reduce(UInt64(0)) { $0 &+ (model.appFileMeasurements[$1.path]?.size.allocated ?? 0) }
        return HStack(alignment: .center, spacing: Spacing.l) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: app.path))
                .resizable()
                .frame(width: 72, height: 72)
                .shadow(color: .black.opacity(0.12), radius: 6, y: 3)
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(app.name)
                    .font(.title2.weight(.semibold))
                Text([app.version, app.bundleID].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                HStack(spacing: Spacing.xs) {
                    Badge(text: app.source.title, tint: app.isPartOfMacOS ? .secondary : Palette.review)
                    ForEach(app.kindBadges, id: \.self) { badge in
                        Badge(text: badge, tint: Palette.expert)
                    }
                    Badge(text: app.architecture.title, tint: app.architecture == .intel ? Palette.expert : .secondary)
                    if model.isRunning(app) {
                        Badge(text: "Running", tint: Palette.rebuildsAutomatically)
                    }
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: Spacing.xxs) {
                SizeText(appSize &+ dataSize)
                    .font(.rakerMetric)
                Text("app \(ByteCount(appSize).formatted) · data \(ByteCount(dataSize).formatted)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(Spacing.m)
        .surfaceCard()
    }

    private func actions(_ app: AppBundleInfo) -> some View {
        let resettable = model.appFiles.contains { $0.isPreselected && AppModel.resettableKinds.contains($0.kind) }
        let quitting = model.appRemoval.isQuitting
        return HStack(spacing: Spacing.m) {
            Button {
                model.uninstallSelectedApp()
            } label: {
                Label("Uninstall…", systemImage: "trash")
                    .padding(.horizontal, Spacing.xs)
            }
            .prominentActionStyle()
            .disabled(!app.isRemovable || model.appFilesPhase != .finished || quitting)
            .help("Quit the app, then put it and the files that are certainly its own in the Tray to review")
            Button {
                model.resetSelectedApp()
            } label: {
                Label("Reset…", systemImage: "arrow.counterclockwise")
            }
            .disabled(!app.isRemovable || !resettable || quitting)
            .help("Quit the app, then remove its settings, caches and saved windows, keeping the app and its data")
            Spacer()
            if quitting {
                ProgressView("Quitting \(app.name)…")
                    .controlSize(.small)
            } else {
                Text(app.isRemovable ? "Only certain matches are chosen for you." : "Listed so you can see what it keeps.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// What the app manages, such as its library: listed apart with its size, and kept unless
    /// the person checks it, which asks first.
    @ViewBuilder
    private func managedData(_ app: AppBundleInfo) -> some View {
        let files = model.appFiles.filter { $0.managedBy != nil }
        if !files.isEmpty {
            Section {
                ForEach(files) { file in
                    VStack(alignment: .leading, spacing: Spacing.xxs) {
                        if let managed = file.managedBy {
                            let size = model.appFileMeasurements[file.path].map { " (\(ByteCount($0.size.allocated).formatted))" } ?? ""
                            Text("Keep \(managed.title)\(size)")
                                .font(.callout.weight(.medium))
                            Text(managed.explanation)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        AppFileRow(file: file, id: "apps:\(file.path)", selection: $model.appsSelection,
                                   measurement: model.appFileMeasurements[file.path], isEnabled: app.isRemovable,
                                   model: model)
                    }
                    .padding(.vertical, Spacing.xxs)
                }
            } header: {
                Text("Kept: Data \(app.name) Manages")
            } footer: {
                // Nothing of an app that's part of macOS can be staged, so there's nothing to check.
                if app.isRemovable {
                    Text("Uninstalling leaves these where they are. Check one to remove it too; Raker asks first, because \(app.name) keeps its own record of it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// The app's package receipts: listed for the person to check, never chosen, and forgotten only
    /// after they confirm, through an administrator's password.
    @ViewBuilder
    private func receipts(_ app: AppBundleInfo) -> some View {
        let removal = model.appRemoval
        if app.isRemovable, !removal.receipts.isEmpty || removal.receiptNotice != nil {
            Section {
                ForEach(removal.receipts) { receipt in
                    HStack(spacing: Spacing.s) {
                        Toggle(isOn: Binding(
                            get: { removal.chosenReceipts.contains(receipt.id) },
                            set: { isOn in
                                if isOn { removal.chosenReceipts.insert(receipt.id) } else { removal.chosenReceipts.remove(receipt.id) }
                            }
                        )) {
                            EmptyView()
                        }
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                        .disabled(removal.isForgettingReceipts)
                        Image(systemName: "doc.text")
                            .foregroundStyle(.secondary)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(receipt.id)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                            Text([receipt.version.map { "Version \($0)" },
                                  receipt.installedAt.map { "installed \($0.formatted(date: .abbreviated, time: .omitted))" }]
                                .compactMap { $0 }.joined(separator: ", "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: Spacing.s)
                        Badge(text: "Needs administrator", tint: Palette.ochre)
                        ConfidenceChip(confidence: receipt.isCertain ? .high : .medium)
                            .help(receipt.evidenceText)
                    }
                }
                HStack {
                    if let notice = removal.receiptNotice {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if removal.isForgettingReceipts {
                        ProgressView().controlSize(.small)
                    }
                    Button("Forget Checked Receipts…") { removal.askToForgetReceipts(of: app.name) }
                        .disabled(removal.chosenReceipts.isEmpty || removal.isForgettingReceipts)
                        .help("Ask before macOS forgets the checked receipts, after an administrator's password")
                }
            } header: {
                Text("Package Receipts")
            } footer: {
                Text("What macOS records about the installers that put \(app.name) on this Mac. Forgetting one drops only that "
                     + "record, after an administrator’s password; the files stay unless you remove them too. None is chosen for you.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func notes(_ app: AppBundleInfo) -> some View {
        if app.isRemovable, let vendor = model.vendorUninstaller(for: app) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Label("\(vendor.app) has an uninstaller of its own", systemImage: "wrench.and.screwdriver")
                    .font(.callout.weight(.medium))
                Text(vendor.instructions)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if model.canOpen(vendor) {
                    Button("Open \(vendor.app)'s Uninstaller") { model.open(vendor) }
                        .controlSize(.small)
                }
            }
            .foregroundStyle(Palette.review)
        }
        if let cask = model.cask(of: app) {
            Label("Installed with Homebrew as \(cask.token). The files its cask lists are this app's; the ones it names exactly are chosen for you.",
                  systemImage: "shippingbox")
                .font(.callout)
                .foregroundStyle(.secondary)
            let outside = model.appRemoval.outsideHome
            if !outside.isEmpty {
                Label("Its cask also names \(outside.count == 1 ? "1 item" : "\(outside.count.formatted()) items") outside your home folder "
                      + "that \(outside.count == 1 ? "isn't" : "aren't") listed here, such as files in /Library/Application Support. Raker leaves them.",
                      systemImage: "lock.shield")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .help(outside.joined(separator: "\n"))
            }
        }
        let forAllUsers = model.appFiles.filter(\.isForAllUsers)
        if app.isRemovable, !forAllUsers.isEmpty {
            Label("\(forAllUsers.count == 1 ? "1 item" : "\(forAllUsers.count.formatted()) items") installed for every user, such as launch "
                  + "daemons and helper tools, \(forAllUsers.count == 1 ? "isn't" : "aren't") chosen for you. Check them to remove them too: "
                  + "cleaning moves them to your Trash and stops their jobs, after an administrator’s password.",
                  systemImage: "lock.shield")
                .font(.callout)
                .foregroundStyle(Palette.ochre)
        }
        if !app.isRemovable {
            Label("Part of macOS, so Raker never removes or resets it. Its files are listed so you can see what it keeps.",
                  systemImage: "lock")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        if app.isOutsideApplications {
            Label("It's in \(Self.abbreviatedFolder(of: app.path)), outside the Applications folders. Move it to Applications "
                  + "to keep it, or uninstall it if you don't use it.", systemImage: "folder.badge.questionmark")
                .font(.callout)
                .foregroundStyle(Palette.expert)
        }
        if app.architecture == .intel {
            Label("Built for Intel processors. It runs through Rosetta 2, which macOS 27 is the last version to fully support.",
                  systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(Palette.expert)
        }
    }

    /// The folder holding the app, with the home folder as "~".
    static func abbreviatedFolder(of path: String) -> String {
        let folder = (path as NSString).deletingLastPathComponent
        let home = NSHomeDirectory()
        return folder.hasPrefix(home + "/") ? "~" + folder.dropFirst(home.count) : folder
    }
}

/// One of an app's files, with a checkbox that stages it.
struct AppFileRow: View {
    let file: AppFile
    /// The ID of the file's finding, which the checkbox adds to the selection.
    let id: String
    @Binding var selection: Set<String>
    let measurement: PathMeasurement?
    var isEnabled = true
    @Bindable var model: AppModel

    var body: some View {
        HStack(spacing: Spacing.s) {
            Toggle(isOn: Binding(
                get: { selection.contains(id) },
                set: { isOn in
                    if isOn { selection.insert(id) } else { selection.remove(id) }
                }
            )) {
                EmptyView()
            }
            .toggleStyle(.checkbox)
            .labelsHidden()
            // What the person keeps, and a folder holding some, never goes in the Tray.
            .disabled(!isEnabled || file.kept != nil)
            Image(nsImage: NSWorkspace.shared.icon(forFile: file.path))
                .resizable()
                .frame(width: 18, height: 18)
            Text(abbreviated(file.path))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(file.path)
            Spacer(minLength: Spacing.s)
            if file.isShared {
                Badge(text: "May be shared", tint: Palette.expert)
            }
            if let cask = file.cask {
                Badge(text: "Homebrew", tint: Palette.review)
                    .help("The \(cask) cask lists it as this app's")
            }
            if file.isForAllUsers {
                Badge(text: "Needs administrator", tint: Palette.ochre)
                    .help("Installed for every user: never chosen for you, and removed after an administrator's password")
            }
            if let kept = file.kept {
                Badge(text: file.isKeptItself ? (kept.isLockedOriginal ? "Locked original" : "Excluded") : "Holds what you keep",
                      tint: Palette.system)
                    .help(file.isKeptItself
                          ? "You \(kept.isLockedOriginal ? "locked it as an original" : "excluded it"), so Raker keeps it"
                          : "It holds \(kept.path), which you \(kept.isLockedOriginal ? "locked as an original" : "excluded"); removing it would remove that too")
            }
            ConfidenceChip(confidence: file.confidence)
            Group {
                if measurement?.isRefused == true {
                    Text("Not readable")
                        .help("Full Disk Access lets Raker measure it")
                } else if let measurement {
                    SizeText(measurement.size.allocated)
                } else {
                    ProgressView().controlSize(.mini)
                }
            }
            .foregroundStyle(.secondary)
            .frame(minWidth: 72, alignment: .trailing)
        }
        .contextMenu {
            Button("Quick Look") { model.previewURL = URL(fileURLWithPath: file.path) }
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)])
            }
        }
    }

    private func abbreviated(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}

extension PackageReceipt {
    /// Why Raker thinks the receipt is the app's.
    var evidenceText: String {
        switch evidence {
        case .installedApp: "The receipt lists the app among the files it installed"
        case .homebrew(let cask): "The \(cask) cask forgets it when it uninstalls the app"
        case .bundleIDPrefix: "Its ID starts with the app's; likely, not certain"
        }
    }
}

/// How sure Raker is that a file belongs to the app, with an icon and a word.
struct ConfidenceChip: View {
    let confidence: AppFile.Confidence

    var body: some View {
        let (title, symbol, tint): (String, String, Color) = switch confidence {
        case .high: ("Certain", "checkmark.seal", Palette.rebuildsAutomatically)
        case .medium: ("Likely", "circle.lefthalf.filled", Palette.review)
        case .low: ("Possible", "questionmark.circle", .secondary)
        }
        Label(title, systemImage: symbol)
            .font(.caption2.weight(.medium))
            .foregroundStyle(tint)
            .help(confidence == .high ? "Named after the app or declared by it" : "Matched by name or vendor; never chosen for you")
    }
}

extension AppBundleInfo.Source {
    var title: String {
        switch self {
        case .appStore: "App Store"
        case .setapp: "Setapp"
        case .apple: "Part of macOS"
        case .direct: "Downloaded"
        case .homebrew: "Homebrew"
        }
    }
}

extension AppBundleInfo {
    /// Badges for what sets the app apart: an iPhone or iPad app, one outside the
    /// Applications folders, one on another volume.
    var kindBadges: [String] {
        var badges: [String] = []
        if platform == .iPhoneOrIPad { badges.append("iPhone/iPad app") }
        if isOutsideApplications { badges.append("Outside Applications") }
        if let volume { badges.append("On \(volume)") }
        return badges
    }
}

extension AppFilter {
    var title: String {
        switch self {
        case .removable: "Removable"
        case .outsideApplications: "Outside Applications"
        case .partOfMacOS: "Part of macOS"
        }
    }

    var emptyTitle: String {
        switch self {
        case .removable: "No apps you can remove"
        case .outsideApplications: "Every app is in Applications"
        case .partOfMacOS: "No apps from macOS"
        }
    }

    var emptyDetail: String {
        switch self {
        case .removable: AppsView.whereRakerLooks
        case .outsideApplications: "Apps left in Downloads, on the Desktop or on another drive show up here."
        case .partOfMacOS: "Raker looks for them in /System/Applications and in CoreServices."
        }
    }
}

extension AppBundleInfo.Architecture {
    var title: String {
        switch self {
        case .universal: "Universal"
        case .appleSilicon: "Apple silicon"
        case .intel: "Intel only"
        case .unknown: "Unknown processor"
        }
    }
}

extension AppFile.Kind {
    var title: String {
        switch self {
        case .application: "Application"
        case .supportFiles: "Support Files"
        case .caches: "Caches"
        case .preferences: "Preferences"
        case .container: "Container"
        case .groupContainer: "Shared Containers"
        case .savedState: "Saved Windows"
        case .webData: "Website Data"
        case .logs: "Logs"
        case .launchAgent: "Launch Agents"
        case .launchDaemon: "Launch Daemons"
        case .privilegedHelper: "Privileged Helpers"
        case .scripts: "Scripts"
        case .temporary: "Temporary Files"
        }
    }
}

/// Notes about the last uninstall: an app macOS kept Raker from removing, with the way to allow
/// it, and the background agents Raker stopped.
struct AppRemovalNotices: View {
    @Bindable var model: AppModel

    var body: some View {
        if let refusal = model.appRemoval.refusal {
            HStack(alignment: .top, spacing: Spacing.m) {
                Image(systemName: "hand.raised")
                    .font(.title3)
                    .foregroundStyle(Palette.expert)
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(refusal.title)
                        .font(.callout.weight(.semibold))
                    Text(refusal.message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        if let url = refusal.settingsURL {
                            Button("Open App Management Settings") { NSWorkspace.shared.open(url) }
                        }
                        Button("Dismiss") { model.appRemoval.dismissRefusal() }
                    }
                    .controlSize(.small)
                }
                Spacer(minLength: 0)
            }
            .padding(Spacing.m)
            .surfaceCard()
            .padding([.horizontal, .top], Spacing.m)
        }
    }
}
