import AppKit
import DesignSystem
import RakerFoundation
import RakerModel
import ScanEngine
import SwiftUI

/// System › System Data: how much System Settings counts as System Data, what it's made of, and
/// what's counted apart. Reads only; nothing here removes anything.
struct SystemDataView: View {
    @Bindable var app: AppModel
    @Bindable var model: SystemDataModel

    var body: some View {
        ScrollView {
            content
                .padding(Spacing.xl)
                .frame(maxWidth: 860, alignment: .leading)
                .frame(maxWidth: .infinity)
        }
        .navigationTitle("System Data")
        .toolbar {
            ToolbarItem {
                Button {
                    model.measure()
                } label: {
                    Label("Measure Again", systemImage: "arrow.clockwise")
                }
                .disabled(model.isMeasuring || model.isMeasuringAsRoot)
                .help("Measure System Data again, as you; folders only root can read stay as you can read them")
            }
        }
        .task {
            if model.phase == .idle { model.measure() }
        }
    }

    /// What scrolls.
    var content: some View {
            VStack(alignment: .leading, spacing: Spacing.xl) {
                PanelHeading(
                    title: model.report.map { "System Data: about \(ByteCount($0.total).formatted)" } ?? "System Data",
                    symbol: "internaldrive",
                    detail: "System Settings › General › Storage adds up its other categories and counts the rest of the "
                        + "used space as System Data, leaving purgeable space out. Raker does the same sum with what it "
                        + "measures, then names what that rest is made of. It only reads: nothing here is changed.",
                    tint: Palette.iris)
                if case .measuring(let measured, let total) = model.phase {
                    HStack(spacing: Spacing.s) {
                        ProgressView().controlSize(.small)
                        Text(total > 0 ? "Measuring… \(measured.formatted()) of \(total.formatted()) places" : "Measuring…")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Button("Stop") { model.cancel() }
                    }
                }
                if let notice = model.notice {
                    Label(notice, systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let report = model.report {
                    SystemDataBreakdown(report: report, home: NSHomeDirectory())
                        .padding(Spacing.l)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .surfaceCard()
                    if !report.rootFolders.isEmpty || !report.rootRefusals.isEmpty || model.isMeasuringAsRoot {
                        RootFoldersCard(model: model, report: report)
                    }
                    if !report.refusedInHome.isEmpty {
                        PrivacyCard(app: app, report: report)
                    }
                    CountedApartCard(app: app, report: report)
                    SnapshotsSummaryCard(app: app, report: report)
                }
            }
    }
}

/// The bar of System Data's parts and the rest, then each part with what it is and where.
private struct SystemDataBreakdown: View {
    let report: SystemDataReport
    let home: String

    private var shown: [SystemDataReport.Segment] {
        report.segments.filter { $0.part != .localSnapshots && ($0.bytes > 0 || $0.isPartial) }
            .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.part.title < $1.part.title }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            SystemDataBar(report: report)
            if report.partsExceedEstimate {
                Label("The parts come to more than System Settings leaves for System Data, likely because macOS counts part of "
                    + "them as purgeable, so the total here is the parts.", systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(shown) { segment in
                SegmentRow(segment: segment, total: report.total, home: home)
                Divider()
            }
            UnaccountedRow(bytes: report.unaccounted, total: report.total)
            let empty = report.segments.filter { $0.part != .localSnapshots && $0.bytes == 0 && !$0.isPartial }
            if !empty.isEmpty {
                Text("None on this Mac: " + empty.map { $0.part.title.lowercased() }.joined(separator: ", ") + ".")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// System Data as one bar: each part in its color, largest first, then what isn't attributed.
private struct SystemDataBar: View {
    let report: SystemDataReport

    var body: some View {
        let segments = report.largestSegments
        let total = Double(max(report.total, 1))
        GeometryReader { proxy in
            HStack(spacing: 1) {
                ForEach(segments) { segment in
                    Rectangle()
                        .fill(segment.part.tint.gradient)
                        .frame(width: max(2, proxy.size.width * Double(segment.bytes) / total))
                }
                if report.unaccounted > 0 {
                    Rectangle()
                        .fill(.quaternary)
                        .frame(width: max(2, proxy.size.width * Double(report.unaccounted) / total))
                }
                Spacer(minLength: 0)
            }
            .clipShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        }
        .frame(height: 18)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText(segments))
    }

    private func accessibilityText(_ segments: [SystemDataReport.Segment]) -> String {
        let parts = segments.map { "\($0.part.title), \(ByteCount($0.bytes).formatted)" }
            + (report.unaccounted > 0 ? ["\(SystemDataPart.unaccountedTitle), \(ByteCount(report.unaccounted).formatted)"] : [])
        return "System Data, \(ByteCount(report.total).formatted): " + parts.joined(separator: "; ")
    }
}

/// One part: its color, name and size, what it is, and its largest places.
private struct SegmentRow: View {
    let segment: SystemDataReport.Segment
    let total: UInt64
    let home: String
    private static let shownPlaces = 3

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.m) {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(segment.part.tint)
                .frame(width: 12, height: 12)
                .padding(.top, 4)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack(alignment: .firstTextBaseline) {
                    Text(segment.part.title).font(.headline)
                    if segment.bytes == 0, segment.isPartial {
                        Text("couldn't be read").font(.caption).foregroundStyle(Palette.ochre)
                    } else if segment.isPartial {
                        Text("partly read").font(.caption).foregroundStyle(Palette.ochre)
                    }
                    if segment.measuredByAdministrator {
                        Text("measured as root").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    SizeText(segment.bytes).font(.headline)
                }
                Text(segment.part.explanation)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                let places = segment.locations.filter { $0.bytes > 0 }
                ForEach(places.prefix(Self.shownPlaces), id: \.path) { place in
                    HStack(spacing: Spacing.s) {
                        Text(SystemDataText.abbreviated(place.path, home: home))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(place.path)
                        if place.isPartial { Text("partly read").foregroundStyle(Palette.ochre) }
                        Spacer()
                        SizeText(place.bytes).foregroundStyle(.secondary)
                        RevealButton(path: place.path)
                    }
                    .font(.caption)
                    .accessibilityElement(children: .combine)
                }
                if places.count > Self.shownPlaces {
                    Text("and \(places.count - Self.shownPlaces) more places")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }
}

private struct UnaccountedRow: View {
    let bytes: UInt64
    let total: UInt64

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.m) {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(.quaternary)
                .frame(width: 12, height: 12)
                .padding(.top, 4)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack(alignment: .firstTextBaseline) {
                    Text(SystemDataPart.unaccountedTitle).font(.headline)
                    Spacer()
                    SizeText(bytes).font(.headline)
                }
                Text(SystemDataPart.unaccountedExplanation)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Shows a place in Finder.
private struct RevealButton: View {
    let path: String

    var body: some View {
        Button {
            NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "")
        } label: {
            Image(systemName: "magnifyingglass")
        }
        .buttonStyle(.borderless)
        .help("Show in Finder")
        .accessibilityLabel("Show \(Paths.lastComponent(path)) in Finder")
    }
}

/// The folders only root can read: what they are, the exact command, and measuring them after an
/// administrator's password, only when the person asks.
private struct RootFoldersCard: View {
    @Bindable var model: SystemDataModel
    let report: SystemDataReport

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(alignment: .top, spacing: Spacing.m) {
                Image(systemName: "lock.shield")
                    .font(.title2)
                    .foregroundStyle(Palette.iris)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text(report.rootFolders.isEmpty
                        ? "Folders only root can read"
                        : "\(report.rootFolders.count.formatted()) folder\(report.rootFolders.count == 1 ? "" : "s") only root can read in full")
                        .font(.headline)
                    Text("The sizes above count what you can read of them. Measuring the rest takes an administrator's "
                        + "password, and reads sizes only: nothing is changed or recorded.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !report.rootFolders.isEmpty {
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    ForEach(report.rootFolders, id: \.self) { folder in
                        Text(folder).font(.caption).lineLimit(1).truncationMode(.middle)
                    }
                }
                Text(model.rootCommandLine)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .help("The exact command that runs as root")
            }
            ForEach(report.rootRefusals.sorted(by: { $0.key < $1.key }), id: \.key) { folder, why in
                Label("Root didn't measure \(folder): \(why).", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(Palette.ochre)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if model.isMeasuringAsRoot {
                    ProgressView().controlSize(.small)
                    Text("Waiting for the administrator's password and the measuring…").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if model.canMeasureAsRoot || model.isMeasuringAsRoot {
                    Button("Measure with Administrator's Password…") { Task { await model.measureAsRoot() } }
                        .disabled(!model.canMeasureAsRoot)
                        .help("macOS asks for an administrator's password, then Raker measures these folders as root. Nothing is changed.")
                } else if !report.rootFolders.isEmpty, model.phase == .finished {
                    Text("This copy of Raker has no command-line tool inside, so it can't ask. The command above measures them in Terminal.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .surfaceCard()
    }
}

/// Places in the home folder macOS privacy protection kept Raker out of.
private struct PrivacyCard: View {
    let app: AppModel
    let report: SystemDataReport

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(alignment: .firstTextBaseline) {
                Label("macOS privacy protection kept Raker out of \(report.refusedInHome.count.formatted()) "
                    + "place\(report.refusedInHome.count == 1 ? "" : "s") in your home folder, so their parts may be larger "
                    + "than shown. Full Disk Access opens them.", systemImage: "hand.raised")
                    .foregroundStyle(Palette.ochre)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                AccessSettingsButton(model: app)
            }
            .font(.callout)
            ForEach(report.refusedInHome.prefix(6), id: \.self) { path in
                Text(SystemDataText.abbreviated(path, home: NSHomeDirectory())).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .surfaceCard()
    }
}

/// What System Settings counts apart from System Data, which the estimate leaves out.
private struct CountedApartCard: View {
    let app: AppModel
    let report: SystemDataReport

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text("How the total is worked out").font(.headline)
            row("Used, as System Settings shows it", bytes: report.used,
                note: "\(ByteCount(report.space.purgeableEstimate).formatted) purgeable left out, counted as available")
            ForEach(report.categories.filter { $0.bytes > 0 || $0.isPartial }) { category in
                row("− \(category.category.title)", bytes: category.bytes, note: category.isPartial ? "partly read" : nil,
                    link: category.category == .iOSFiles ? Self.deviceBackupsLink(app) : nil)
                    .help(category.category.detail)
            }
            Divider()
            row("System Data", bytes: report.estimate, note: report.partsExceedEstimate ? "the parts come to more" : nil)
                .fontWeight(.semibold)
            HStack {
                Text("To compare, open System Settings › General › Storage and point at System Data.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Open Storage Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.settings.Storage") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .surfaceCard()
    }

    private func row(_ title: String, bytes: UInt64, note: String?, link: (title: String, open: () -> Void)? = nil) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
            if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            if let link {
                Button(link.title, action: link.open)
                    .buttonStyle(.link)
                    .font(.caption)
            }
            Spacer()
            SizeText(bytes)
        }
        .font(.callout)
        .accessibilityElement(children: .contain)
    }

    /// iOS Files is what Clean › Device Backups lists, backup by backup, with the same total.
    @MainActor
    static func deviceBackupsLink(_ app: AppModel) -> (title: String, open: () -> Void) {
        ("Show Device Backups", { app.selection = .deviceBackups })
    }
}

/// Local snapshots, briefly, with the way to System › Snapshots.
private struct SnapshotsSummaryCard: View {
    let app: AppModel
    let report: SystemDataReport

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.m) {
            Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                .font(.title2)
                .foregroundStyle(Palette.iris)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(title).font(.headline)
                Text(LocalSnapshots.systemDataNote)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("About Snapshots") { app.selection = .snapshots }
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .surfaceCard()
    }

    private var title: String {
        switch report.snapshots {
        case .success(let found) where found.isEmpty: "No local snapshots"
        case .success(let found): "\(found.count.formatted()) local snapshot\(found.count == 1 ? "" : "s")"
        case .failure: "Local snapshots couldn't be listed"
        case nil: "Local snapshots"
        }
    }
}

/// System › Snapshots: the startup disk's local snapshots and purgeable space, explained. Raker
/// never deletes a snapshot.
struct SnapshotsView: View {
    @Bindable var app: AppModel
    @Bindable var model: LocalSnapshotsModel

    var body: some View {
        ScrollView {
            content
                .padding(Spacing.xl)
                .frame(maxWidth: 860, alignment: .leading)
                .frame(maxWidth: .infinity)
        }
        .navigationTitle("Snapshots")
        .toolbar {
            ToolbarItem {
                Button {
                    Task { await model.refresh() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(model.isListing)
                .help("List the snapshots and read the purgeable space again")
            }
        }
        .task { await model.refresh() }
    }

    /// What scrolls.
    var content: some View {
            VStack(alignment: .leading, spacing: Spacing.xl) {
                PanelHeading(title: "Local Snapshots", symbol: "clock.arrow.trianglehead.counterclockwise.rotate.90",
                             detail: LocalSnapshots.explanation, tint: Palette.iris)
                VStack(alignment: .leading, spacing: Spacing.m) {
                    if model.listedAt == nil {
                        HStack(spacing: Spacing.s) {
                            ProgressView().controlSize(.small)
                            Text("Listing the snapshots…").foregroundStyle(.secondary)
                        }
                    }
                    switch model.snapshots {
                    case .success(let found) where found.isEmpty:
                        Label("The startup disk has no local snapshots now.", systemImage: "checkmark.circle")
                            .foregroundStyle(Palette.moss)
                    case .success(let found):
                        Text("\(found.count.formatted()) local snapshot\(found.count == 1 ? "" : "s") of the startup disk")
                            .font(.headline)
                        ForEach(found.reversed()) { snapshot in
                            SnapshotRow(snapshot: snapshot)
                        }
                    case .failure(let problem):
                        Label("The snapshots couldn't be listed: \(SnapshotText.describe(problem)).", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Palette.ochre)
                            .fixedSize(horizontal: false, vertical: true)
                    case nil:
                        EmptyView()
                    }
                    Text(LocalSnapshots.leftAlone)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(Spacing.l)
                .frame(maxWidth: .infinity, alignment: .leading)
                .surfaceCard()
                if let space = model.space {
                    PurgeableCard(space: space)
                }
                HStack(alignment: .top, spacing: Spacing.m) {
                    Text(LocalSnapshots.systemDataNote)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Open System Data") { app.selection = .systemData }
                }
            }
    }
}

private struct SnapshotRow: View {
    let snapshot: LocalSnapshot

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
            Image(systemName: snapshot.maker == .timeMachine ? "clock.arrow.trianglehead.counterclockwise.rotate.90" : "camera.metering.unknown")
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(snapshot.date?.formatted(date: .abbreviated, time: .shortened) ?? "Date unknown")
                Text(snapshot.name).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer()
            Text(SnapshotText.maker(snapshot.maker)).font(.caption).foregroundStyle(.secondary)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }
}

/// Purgeable space: how much, and what it is.
private struct PurgeableCard: View {
    let space: VolumeSpace

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(alignment: .firstTextBaseline) {
                Text("Purgeable space").font(.headline)
                Spacer()
                SizeText(space.purgeableEstimate).font(.rakerMetric)
            }
            HStack(spacing: Spacing.l) {
                Text("Free: \(ByteCount(space.free).formatted)")
                Text("Available, with purgeable: \(ByteCount(space.availableIncludingPurgeable).formatted)")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            Text(LocalSnapshots.purgeableExplanation)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .surfaceCard()
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Words and colors

enum SnapshotText {
    static func maker(_ maker: LocalSnapshot.Maker) -> String {
        switch maker {
        case .timeMachine: "Time Machine"
        case .softwareUpdate: "Software update"
        case .otherApp: "Another app"
        }
    }

    static func describe(_ problem: LocalSnapshots.Problem) -> String {
        switch problem {
        case .couldNotRun: "tmutil couldn't be run"
        case .failed(let said): said.isEmpty ? "tmutil failed" : "tmutil said “\(said)”"
        case .timedOut: "tmutil ran out of time"
        }
    }
}

enum SystemDataText {
    static func abbreviated(_ path: String, home: String) -> String {
        path == home || path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}

extension SystemDataPart {
    /// Each part's color in the bar and its row; always shown with its name.
    var tint: Color {
        switch self {
        case .sleepImage: Palette.iris
        case .swap: Palette.lagoon
        case .simulatorRuntimes: Palette.developer
        case .virtualMachines: Palette.apps
        case .mailDownloads: Palette.archives
        case .caches: Palette.caches
        case .logs: Palette.ochre
        case .indexes: Palette.system
        case .macOSVolumes: Color(nsColor: .systemBlue)
        case .systemDatabases: Palette.other
        case .libraryData: Palette.moss
        case .packages: Palette.installers
        case .hiddenItems: Color(nsColor: .systemYellow)
        case .appData: Palette.media
        case .localSnapshots: Palette.system
        }
    }
}
