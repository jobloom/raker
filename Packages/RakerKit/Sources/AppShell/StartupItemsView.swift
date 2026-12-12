import AppCatalog
import AppKit
import DesignSystem
import RakerFoundation
import SwiftUI
import UniformTypeIdentifiers

/// Apps › Startup Items: what launchd starts, grouped by where it comes from, each with whether
/// it's running, the app it belongs to, its program and who signed it. Nothing is chosen for the
/// person: checking one puts its property list in the Tray, and Stop… asks first.
struct StartupItemsView: View {
    @Bindable var app: AppModel
    @Bindable var model: StartupItemsModel

    var body: some View {
        content
            .navigationTitle("Startup Items")
            .toolbar {
                ToolbarItem {
                    Button {
                        model.openLoginItemsSettings()
                    } label: {
                        Label("Login Items Settings", systemImage: "gearshape")
                    }
                    .help("Open System Settings › General › Login Items, where what apps registered is turned on and off")
                }
                ToolbarItem {
                    Button {
                        Task { await app.refreshStartupItems() }
                    } label: {
                        Label("Look Again", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.isListing || model.isStopping)
                    .help("Read the startup items and what launchd has loaded again")
                }
            }
            .task {
                if model.report == nil { await app.refreshStartupItems() }
            }
            .confirmationDialog(model.stopQuestion?.title ?? "", isPresented: $model.isAskingToStop, titleVisibility: .visible,
                                presenting: model.stopQuestion) { question in
                // The question shown, not the model's: closing the dialog may clear that first.
                Button("Stop", role: .destructive) { Task { await model.confirmStop(question) } }
                Button("Cancel", role: .cancel) { model.cancelStop() }
            } message: { question in
                Text(question.message)
            }
    }

    @ViewBuilder
    private var content: some View {
        if let report = model.report {
            List {
                Section {
                    header(report)
                }
                ForEach(LaunchItem.Place.allCases, id: \.self) { place in
                    let items = report.items(in: place)
                    if !items.isEmpty {
                        Section {
                            ForEach(items) { item in
                                StartupItemRow(app: app, model: model, item: item)
                            }
                        } header: {
                            Text(place.title)
                        } footer: {
                            Text(place.footer)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .listStyle(.inset)
        } else {
            WorkspaceState(title: "Reading startup items…", symbol: "power", detail: "Asking launchd what it starts.",
                           tint: Palette.iris) {
                ProgressView().controlSize(.small)
            }
        }
    }

    private func header(_ report: LaunchItemsReport) -> some View {
        let count = report.items.count
        let loaded = report.items.filter(\.state.isLoaded).count
        return VStack(alignment: .leading, spacing: Spacing.s) {
            PanelHeading(
                title: count == 1 ? "1 startup item" : "\(count.formatted()) startup items",
                symbol: "power",
                detail: "What launchd starts at login, at startup or when something asks for it, besides macOS's own. "
                    + "\(loaded.formatted()) \(loaded == 1 ? "is" : "are") loaded now. Raker never chooses one for you: check "
                    + "one to put its property list in the Tray, and cleaning moves it to the Trash and stops it.",
                tint: Palette.iris)
            if let notice = model.notice {
                Label(notice, systemImage: "info.circle")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !report.sessionAnswered || !report.systemAnswered {
                Label("launchctl didn't answer for \(report.sessionAnswered ? "the system" : report.systemAnswered ? "your session" : "your session or the system"), so whether those items are loaded is unknown.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Palette.expert)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(report.unreadableFolders, id: \.self) { folder in
                Label("\(folder) couldn't be read.", systemImage: "lock")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, Spacing.s)
    }
}

/// One startup item: a checkbox that stages its property list, what it is, and its state.
private struct StartupItemRow: View {
    let app: AppModel
    let model: StartupItemsModel
    let item: LaunchItem

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.s) {
            Toggle(isOn: Binding(
                get: { app.startupItemsSelection.contains(LaunchItem.findingID(item.path ?? "")) },
                set: { isOn in
                    let id = LaunchItem.findingID(item.path ?? "")
                    if isOn { app.startupItemsSelection.insert(id) } else { app.startupItemsSelection.remove(id) }
                }
            )) {
                EmptyView()
            }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(!item.canStage)
            .help(item.canStage ? "Put its property list in the Tray" : "Raker doesn't remove this one")
            Image(nsImage: icon)
                .resizable()
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                HStack(spacing: Spacing.xs) {
                    Text(item.title)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    if let owner = item.owner {
                        Text(owner.name + (owner.isInstalled ? "" : " (not installed)"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help(owner.help)
                    }
                }
                if let program = item.program {
                    Text((item.programState == .missing ? "Runs a missing program: " : "Runs ") + abbreviated(program))
                        .font(.caption)
                        .foregroundStyle(item.programState == .missing ? Palette.expert : .secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(program)
                }
                badges
            }
            Spacer(minLength: Spacing.s)
            actions
        }
        .padding(.vertical, Spacing.xxs)
        .contextMenu {
            if let path = item.path, item.problem != .propertyListGone {
                Button("Quick Look") { app.previewURL = URL(fileURLWithPath: path) }
                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
            }
            if let label = item.label {
                Button("Copy Label") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(label, forType: .string)
                }
            }
        }
    }

    private var icon: NSImage {
        if let appPath = item.owner?.appPath { return NSWorkspace.shared.icon(forFile: appPath) }
        return NSWorkspace.shared.icon(for: .propertyList)
    }

    private var badges: some View {
        HStack(spacing: Spacing.xs) {
            Badge(text: item.stateTitle, tint: item.state.isLoaded ? Palette.rebuildsAutomatically : .secondary)
                .help(item.stateHelp)
            if item.isDisabled { Badge(text: "Switched off", tint: .secondary) }
            if item.runsAtLoad { Badge(text: item.place == .daemons ? "At startup" : "At login", tint: .secondary) }
            if item.keepsAlive { Badge(text: "Kept running", tint: .secondary) }
            if let signature = item.signatureTitle {
                Badge(text: signature.title, tint: signature.isWarning ? Palette.expert : .secondary)
                    .help(signature.help)
            }
            if item.isApple { Badge(text: "Apple's", tint: .secondary) }
            if item.needsAdministrator, item.canStage { Badge(text: "Needs administrator", tint: Palette.ochre) }
            if let problem = item.problemTitle { Badge(text: problem, tint: Palette.expert) }
        }
        .lineLimit(1)
    }

    @ViewBuilder
    private var actions: some View {
        if item.place == .registeredByApps {
            Button("Login Items…") { model.openLoginItemsSettings() }
                .controlSize(.small)
                .help("Turn it off in System Settings › General › Login Items")
        } else if item.canStop {
            Button("Stop…") { model.askToStop(item) }
                .controlSize(.small)
                .disabled(model.isStopping)
                .help(item.needsAdministrator ? "Stop it now, after an administrator's password; it starts again unless you remove it"
                      : "Stop it now; it starts again at your next login unless you remove it")
        }
    }

    private func abbreviated(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}

extension LaunchItem.Place {
    var title: String {
        switch self {
        case .userAgents: "Your Launch Agents"
        case .allUsersAgents: "Launch Agents for Every User"
        case .daemons: "Launch Daemons"
        case .registeredByApps: "Registered by Apps"
        case .elsewhere: "Loaded from Elsewhere"
        }
    }

    var footer: String {
        switch self {
        case .userAgents:
            "In ~/Library/LaunchAgents, started in your session. Cleaning moves a checked one's property list to the Trash and stops it; Put Back brings the file back."
        case .allUsersAgents:
            "In /Library/LaunchAgents, started in everyone's session. Removing or stopping one needs an administrator's password."
        case .daemons:
            "In /Library/LaunchDaemons, run for the whole Mac. Removing or stopping one needs an administrator's password."
        case .registeredByApps:
            "Apps registered these with macOS. Turn them off in System Settings › General › Login Items; they go when the app does."
        case .elsewhere:
            "Loaded from property lists outside the usual folders. Raker leaves them as they are."
        }
    }
}

extension LaunchItem {
    var stateTitle: String {
        switch state {
        case .running: "Running"
        case .loaded: "Loaded"
        case .notLoaded: "Not loaded"
        case .loadedFromElsewhere: "Its label is loaded from elsewhere"
        case .unknown: "State unknown"
        }
    }

    var stateHelp: String {
        switch state {
        case .running(let pid): "Running now, as process \(pid)"
        case .loaded: "launchd has it loaded from this property list and starts it when it's needed"
        case .notLoaded: isDisabled ? "Switched off, so launchd doesn't load it" : "launchd loads it at the next login or restart"
        case .loadedFromElsewhere(let other): "A job with its label is loaded from \(other), not from this property list"
        case .unknown: "launchctl didn't say"
        }
    }

    var signatureTitle: (title: String, help: String, isWarning: Bool)? {
        switch signature {
        case .apple: ("Signed by Apple", "Its program is part of macOS", false)
        case .developer(let team): ("Signed: \(team)", "Its program is signed with a certificate Apple issued to the developer with team ID \(team)", false)
        case .otherCertificate: ("Local signature", "Its program is signed with a certificate Apple didn't issue, such as one made on this Mac", true)
        case .adHoc: ("Ad hoc signature", "Its program is signed without a certificate, so nothing says who made it", true)
        case .unsigned: ("Not signed", "Its program isn't signed, so nothing says who made it", true)
        case .invalid: ("Signature doesn't match", "Its program was changed after it was signed", true)
        case .notChecked: nil
        }
    }

    var problemTitle: String? {
        switch problem {
        case .unreadable: "Can't be read"
        case .link: "A link"
        case .noLabel: "No label: never loads"
        case .propertyListGone: "Property list gone"
        case nil: programState == .missing ? "Program missing" : nil
        }
    }
}

extension LaunchItem.Owner {
    var help: String {
        switch evidence {
        case .declared: "Its property list names \(name)"
        case .programInsideApp: "What it runs is inside \(name)"
        case .registered: "\(name) registered it with macOS"
        case .label: "Its label starts with \(name)'s bundle ID, so it's likely \(name)'s"
        }
    }
}
