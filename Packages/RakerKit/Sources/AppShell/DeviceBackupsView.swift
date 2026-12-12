import AppKit
import DesignSystem
import RakerFoundation
import RakerModel
import ScanEngine
import SwiftUI

/// Clean › Device Backups: each iPhone, iPad and iPod backup Finder made on this Mac, by device,
/// with its model, system version and date, and the software Finder downloaded for them. Nothing
/// is chosen for the person; a backup goes in the Tray only after a question that names it, and
/// cleaning moves it to the Trash.
struct DeviceBackupsView: View {
    @Bindable var app: AppModel
    @Bindable var model: DeviceBackupsModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.xl) {
                PanelHeading(
                    title: model.listing.map { "Device Backups: \(ByteCount($0.total).formatted)" } ?? "Device Backups",
                    symbol: "iphone",
                    detail: "Backups of iPhones, iPads and iPods that Finder made on this Mac, and the software it downloaded "
                        + "to update or restore them. A backup may be the only copy of what was on a device, so Raker never "
                        + "chooses one for you, asks before one goes in the Tray, and moves it to the Trash, where you can "
                        + "put it back.",
                    tint: Palette.lagoon)
                if model.listing == nil {
                    HStack(spacing: Spacing.s) {
                        ProgressView().controlSize(.small)
                        Text("Reading the backups…").foregroundStyle(.secondary)
                    }
                }
                if let notice = model.notice {
                    Label(notice, systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let listing = model.listing {
                    folderState(listing)
                    ForEach(listing.devices) { device in
                        DeviceCard(app: app, model: model, device: device, listing: listing)
                    }
                    if !listing.firmware.isEmpty {
                        FirmwareCard(app: app, firmware: listing.firmware)
                    }
                    footer(listing)
                }
            }
            .padding(Spacing.xl)
            .frame(maxWidth: 860, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Device Backups")
        .toolbar {
            ToolbarItem {
                Button {
                    let folder = Paths.join(model.home, DeviceBackups.backupFolder)
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder)])
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
                .disabled(model.listing?.backupFolder != .readable)
                .help("Show the folder Finder keeps backups in")
            }
            ToolbarItem {
                Button {
                    Task { await app.refreshDeviceBackups() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(model.isListing)
                .help("Read the backups and firmware again")
            }
        }
        .confirmationDialog(model.question?.title ?? "", isPresented: $model.isAsking, titleVisibility: .visible,
                            presenting: model.question) { question in
            // The question shown, not the model's: closing the dialog may clear that first.
            Button("Add to Tray") { app.stageAskedBackup(question) }
            Button("Cancel", role: .cancel) { model.cancelQuestion() }
        } message: { question in
            Text(question.message)
        }
        .task { await app.refreshDeviceBackups() }
    }

    /// Why backups can't be listed, or that there are none.
    @ViewBuilder
    private func folderState(_ listing: DeviceBackupListing) -> some View {
        switch listing.backupFolder {
        case .refused:
            HStack(alignment: .firstTextBaseline) {
                Label("Raker needs Full Disk Access to read device backups.", systemImage: "lock.shield")
                    .foregroundStyle(Palette.ochre)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                AccessSettingsButton(model: app)
            }
            .padding(Spacing.l)
            .surfaceCard()
        case .link:
            Label("Finder's backup folder is a link to another place, as when backups were moved to another disk. "
                + "Raker doesn't follow it, and System Settings doesn't count what's there as iOS Files.",
                  systemImage: "arrow.turn.up.right")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .absent, .readable:
            if listing.backups.isEmpty {
                Label(listing.firmware.isEmpty ? "No iPhone, iPad or iPod backups or software updates on this Mac."
                    : "No iPhone, iPad or iPod backups on this Mac.", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func footer(_ listing: DeviceBackupListing) -> some View {
        var lines = ["System Settings › General › Storage counts these folders as iOS Files: "
            + "\(ByteCount(listing.total).formatted), as System Data does here."]
        if listing.otherBytes > 0 {
            lines.append("\(ByteCount(listing.otherBytes).formatted) of it is other files Finder keeps beside them, "
                + "such as a download it didn't finish.")
        }
        if listing.isPartial, listing.backupFolder != .refused {
            lines.append("Part of it couldn't be read, so it may be larger.")
        }
        return Text(lines.joined(separator: " "))
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// One device's backups, the newest first.
private struct DeviceCard: View {
    let app: AppModel
    let model: DeviceBackupsModel
    let device: DeviceBackupGroup
    let listing: DeviceBackupListing

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(alignment: .top, spacing: Spacing.m) {
                Image(systemName: Self.symbol(device.kind))
                    .font(.title2)
                    .foregroundStyle(Palette.lagoon)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text(device.title).font(.headline)
                    if let model = device.backups.first?.model {
                        Text(model).font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: Spacing.xxs) {
                    SizeText(device.bytes).font(.rakerMetric)
                    Text("\(device.backups.count.formatted()) backup\(device.backups.count == 1 ? "" : "s")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(device.backups) { backup in
                Divider()
                BackupRow(app: app, backup: backup, isNewest: listing.isNewest(backup), isOnly: listing.isOnlyBackup(backup))
            }
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .surfaceCard()
        .accessibilityElement(children: .contain)
    }

    static func symbol(_ kind: DeviceBackup.DeviceKind) -> String {
        switch kind {
        case .iPhone, .unknown: "iphone"
        case .iPad: "ipad"
        case .iPod: "ipodtouch"
        }
    }
}

/// One backup: when it was made, on which system, its size, and adding it to the Tray, which asks.
private struct BackupRow: View {
    let app: AppModel
    let backup: DeviceBackup
    let isNewest: Bool
    let isOnly: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(backup.details.lastBackupDate.map { "Backed up \($0.formatted(date: .abbreviated, time: .shortened))" }
                    ?? "Date unknown")
                HStack(spacing: Spacing.xs) {
                    if let system = backup.system { Badge(text: system, tint: .secondary) }
                    if isOnly {
                        Badge(text: "Only backup of this device", tint: Palette.ochre)
                    } else if isNewest {
                        Badge(text: "Newest", tint: Palette.lagoon)
                    }
                    if backup.isArchived { Badge(text: "Archived", tint: .secondary) }
                    if backup.isEncrypted == true {
                        Badge(text: "Encrypted", tint: .secondary)
                            .help("It also holds the device's saved passwords, Wi-Fi settings and Health data.")
                    }
                    if backup.isFinished == false {
                        Badge(text: "Backing up", tint: Palette.ochre)
                            .help("Finder is still writing this backup, so it can't go in the Tray now.")
                    } else if let problem = backup.detailsProblem {
                        Badge(text: problem == .missing ? "Unfinished" : "Details unreadable", tint: Palette.ochre)
                    }
                }
            }
            Spacer()
            SizeText(backup.size.allocated)
                .foregroundStyle(.secondary)
            staging
        }
        .contextMenu {
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: backup.path)])
            }
            Divider()
            Button("Never Suggest This") { app.addUserRule(.exclude, for: backup.path) }
            Button("Lock as Original") { app.addUserRule(.lockOriginal, for: backup.path) }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var staging: some View {
        if app.isInTray(path: backup.path) {
            Button("In the Tray") { app.unstageItems(at: backup.path) }
                .help("Take it out of the Tray")
        } else if let refusal = app.stagingRefusal(for: backup) {
            Label(refusal, systemImage: "lock")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if backup.isFinished == false {
            Label("Being written", systemImage: "hourglass")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            Button("Add to Tray…") { app.askToStage(backup) }
                .help("Raker asks first, naming the device and the date; cleaning moves it to the Trash")
        }
    }
}

/// The software Finder downloaded to update or restore a device.
private struct FirmwareCard: View {
    let app: AppModel
    let firmware: [DeviceFirmware]

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(alignment: .top, spacing: Spacing.m) {
                Image(systemName: "arrow.down.circle")
                    .font(.title2)
                    .foregroundStyle(Palette.lagoon)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text("Software updates").font(.headline)
                    Text("What Finder downloaded to update or restore a device. Finder downloads it again when it needs it.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                SizeText(firmware.reduce(0) { $0 &+ $1.size.allocated }).font(.rakerMetric)
            }
            ForEach(firmware) { file in
                Divider()
                HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
                    VStack(alignment: .leading, spacing: Spacing.xxs) {
                        Text(file.name).lineLimit(1).truncationMode(.middle)
                        Text(about(file)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    SizeText(file.size.allocated).foregroundStyle(.secondary)
                    if app.isInTray(path: file.path) {
                        Button("In the Tray") { app.toggleFirmware(file) }
                            .help("Take it out of the Tray")
                    } else if let refusal = app.stagingRefusal(for: file) {
                        Label(refusal, systemImage: "lock").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Button("Add to Tray") { app.toggleFirmware(file) }
                            .help("Cleaning moves it to the Trash")
                    }
                }
                .contextMenu {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)])
                    }
                    Divider()
                    Button("Never Suggest This") { app.addUserRule(.exclude, for: file.path) }
                }
            }
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .surfaceCard()
    }

    private func about(_ file: DeviceFirmware) -> String {
        var parts: [String] = []
        if !file.models.isEmpty { parts.append("For " + file.models.formatted(.list(type: .and))) }
        if let version = file.version { parts.append("version \(version)" + (file.build.map { " (\($0))" } ?? "")) }
        parts.append("downloaded \(file.modified.formatted(date: .abbreviated, time: .omitted))")
        return parts.joined(separator: ", ")
    }
}
