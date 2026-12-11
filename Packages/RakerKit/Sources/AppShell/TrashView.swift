import AppKit
import DesignSystem
import FileSystemKit
import RakerFoundation
import RakerModel
import SwiftUI

/// Clean › Trash: every Trash on this Mac, one per disk, with its size and what's in it, and
/// emptying each one after asking. Mail's Trash is shown for information only: Mail empties it.
struct TrashView: View {
    @Bindable var app: AppModel
    @Bindable var model: TrashModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.xl) {
                PanelHeading(
                    title: model.listedAt == nil ? "Trash" : "Trash: \(ByteCount(model.totalBytes).formatted)",
                    symbol: "trash",
                    detail: "What you move to the Trash stays on its disk, still taking space, until the Trash is emptied. "
                        + "Each disk has a Trash of its own. Emptying one deletes what it holds permanently, so Raker always asks first.",
                    tint: Palette.ochre)
                if model.listedAt == nil {
                    HStack(spacing: Spacing.s) {
                        ProgressView().controlSize(.small)
                        Text("Measuring the Trash…").foregroundStyle(.secondary)
                    }
                }
                if let notice = model.notice, notice.origin == .trashScreen {
                    Label(notice.text, systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let outcome = model.lastOutcome, outcome.origin == .trashScreen {
                    EmptyingOutcomeView(outcome: outcome)
                        .padding(Spacing.l)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .surfaceCard()
                }
                ForEach(model.rows) { row in
                    TrashLocationCard(app: app, model: model, row: row)
                }
                MailTrashCard(app: app, state: model.mail)
            }
            .padding(Spacing.xl)
            .frame(maxWidth: 860, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Trash")
        .toolbar {
            ToolbarItem {
                Button {
                    NSWorkspace.shared.open(URL(fileURLWithPath: Paths.join(NSHomeDirectory(), ".Trash"), isDirectory: true))
                } label: {
                    Label("Open in Finder", systemImage: "folder")
                }
                .help("Open the Trash in Finder, which shows every disk's Trash together")
            }
            ToolbarItem {
                Button {
                    Task { await app.refreshTrash() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(model.isListing || model.isEmptying)
                .help("Measure every Trash again")
            }
        }
        .confirmationDialog(
            model.request?.title ?? "", isPresented: model.isAsking(from: .trashScreen), titleVisibility: .visible,
            presenting: model.request
        ) { request in
            Button(request.confirmTitle, role: .destructive) { Task { await app.emptyConfirmedTrash() } }
            Button("Cancel", role: .cancel) { model.cancel() }
        } message: { request in
            Text(request.message)
        }
        .task { await app.refreshTrash() }
    }
}

/// One disk's Trash: its size, what's in it, and Empty.
private struct TrashLocationCard: View {
    @Bindable var app: AppModel
    @Bindable var model: TrashModel
    let row: TrashModel.Row

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(alignment: .top, spacing: Spacing.m) {
                Image(systemName: row.location.kind == .home ? "internaldrive" : "externaldrive")
                    .font(.title2)
                    .foregroundStyle(Palette.ochre)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text(row.location.volumeName).font(.headline)
                    Text(row.location.kind == .home ? "The Trash in your home folder" : "This disk's own Trash")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let listing = row.listing {
                    VStack(alignment: .trailing, spacing: Spacing.xxs) {
                        SizeText(listing.size.allocated).font(.rakerMetric)
                        Text(count(listing)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
            if let problem = row.problem {
                HStack(alignment: .firstTextBaseline) {
                    Label(TrashText.describe(problem, volumeName: row.location.volumeName), systemImage: "lock.shield")
                        .foregroundStyle(Palette.ochre)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if problem == .accessDenied {
                        AccessSettingsButton(model: app)
                    }
                }
                .font(.callout)
            }
            if let listing = row.listing, !listing.isComplete {
                Label("Part of it couldn't be read, so it may hold more than this.", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(Palette.ochre)
            }
            if model.isEmptying, model.progress?.trashPath == row.location.path {
                EmptyingProgressView(progress: model.progress)
            } else if let listing = row.listing, !listing.items.isEmpty {
                DisclosureGroup("What's in it") {
                    TrashContents(listing: listing)
                }
                HStack {
                    Spacer()
                    Button("Empty…", role: .destructive) {
                        Task { await app.askToEmptyTrash([row.location], from: .trashScreen) }
                    }
                    .disabled(app.isCleaning || app.isRestoring || model.isEmptying)
                    .help("Deletes everything in this Trash permanently, after asking")
                }
            } else if row.listing != nil {
                Label("Empty", systemImage: "checkmark.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .surfaceCard()
        .accessibilityElement(children: .contain)
    }

    private func count(_ listing: TrashListing) -> String {
        let all = listing.totalItemCount
        let top = listing.items.count
        return TrashText.items(top) + (all > top ? ", \(all.formatted()) in all" : "")
    }
}

/// The largest items at the top of a Trash, read-only: what emptying it would delete.
private struct TrashContents: View {
    let listing: TrashListing
    private static let shown = 50

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            ForEach(listing.items.prefix(Self.shown)) { item in
                HStack(spacing: Spacing.s) {
                    Image(systemName: symbol(for: item.kind))
                        .foregroundStyle(.secondary)
                        .frame(width: 18)
                    Text(item.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if item.contentCount > 0 {
                        Text("\(item.contentCount.formatted()) inside")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    SizeText(item.size.allocated)
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
                .accessibilityElement(children: .combine)
            }
            if listing.items.count > Self.shown {
                Text("and \(TrashText.items(listing.items.count - Self.shown)) more")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.top, Spacing.xs)
    }

    private func symbol(for kind: EntryKind) -> String {
        switch kind {
        case .directory: "folder"
        case .symlink: "arrow.turn.up.right"
        case .file, .other: "doc"
        }
    }
}

/// Mail's Trash, for information: Raker never removes mail, Mail does.
private struct MailTrashCard: View {
    let app: AppModel
    let state: TrashModel.MailState

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(alignment: .top, spacing: Spacing.m) {
                Image(systemName: "envelope")
                    .font(.title2)
                    .foregroundStyle(Palette.lagoon)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text("Mail's Trash").font(.headline)
                    Text("For information only. Mail keeps the messages you delete in its own Trash and its own index, so "
                        + "Raker never removes mail: to empty it, open Mail and choose Mailbox › Erase Deleted Items.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if case .measured(let summary) = state {
                    SizeText(summary.allocatedBytes).font(.rakerMetric)
                }
            }
            switch state {
            case .unknown:
                HStack(spacing: Spacing.s) {
                    ProgressView().controlSize(.small)
                    Text("Measuring…").foregroundStyle(.secondary)
                }
            case .notSetUp:
                Text("Mail isn't set up on this Mac, so it keeps no Trash.").font(.callout).foregroundStyle(.secondary)
            case .accessDenied:
                HStack(alignment: .firstTextBaseline) {
                    Label("Raker needs Full Disk Access to measure Mail's Trash.", systemImage: "lock.shield")
                        .foregroundStyle(Palette.ochre)
                    Spacer()
                    AccessSettingsButton(model: app)
                }
                .font(.callout)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(Palette.ochre)
            case .measured(let summary):
                if summary.mailboxes.isEmpty {
                    Text("Mail's Trash is empty.").font(.callout).foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        ForEach(summary.mailboxes) { mailbox in
                            HStack {
                                Text(name(of: mailbox, in: summary))
                                Spacer()
                                SizeText(mailbox.size.allocated).foregroundStyle(.secondary)
                            }
                            .font(.callout)
                            .accessibilityElement(children: .combine)
                        }
                    }
                    if !summary.isComplete {
                        Label("Part of it couldn't be read, so it may hold more than this.", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(Palette.ochre)
                    }
                }
                HStack {
                    Spacer()
                    Button("Open Mail") { openMail() }
                }
            }
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .surfaceCard()
    }

    /// The mailbox's name, and which account it's in when more than one account has a Trash.
    private func name(of mailbox: MailTrash.Mailbox, in summary: MailTrash.Summary) -> String {
        if mailbox.isOnMyMac { return "\(mailbox.name), On My Mac" }
        guard summary.accountCount > 1 else { return mailbox.name }
        let accounts = summary.mailboxes.filter { !$0.isOnMyMac }.map(\.account).reduce(into: [String]()) {
            if !$0.contains($1) { $0.append($1) }
        }
        let number = (accounts.firstIndex(of: mailbox.account) ?? 0) + 1
        return "\(mailbox.name), account \(number)"
    }

    private func openMail() {
        if let mail = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.mail") {
            NSWorkspace.shared.openApplication(at: mail, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}
