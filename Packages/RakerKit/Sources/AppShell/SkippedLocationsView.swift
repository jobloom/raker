import AppKit
import DesignSystem
import RakerFoundation
import RakerModel
import SwiftUI
import SystemKit

/// Locations a scan couldn't read, grouped by what keeps them closed, each group named
/// (privacy-protected, root-only or SIP-protected) with what would open it.
struct SkippedLocationsView: View {
    let model: AppModel
    let locations: [SkippedLocation]
    let onOpenSettings: () -> Void

    var body: some View {
        let groups = Self.groups(of: locations, fullDiskAccess: model.access.coverage(of: .fullDiskAccess))
        VStack(alignment: .leading, spacing: Spacing.m) {
            PanelHeading(title: "\(locations.count.formatted()) skipped location\(locations.count == 1 ? "" : "s")",
                         symbol: "lock.shield", detail: "Sizes exclude the locations Raker couldn’t read.", tint: Palette.ochre)
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.l) {
                    ForEach(groups) { group in
                        groupView(group)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 340)
            if groups.contains(where: { $0.protection == .privacy }) {
                HStack {
                    Spacer()
                    AccessSettingsButton(model: model, onOpen: onOpenSettings)
                        .prominentActionStyle()
                }
            }
        }
        .padding(Spacing.l)
        .frame(width: 420)
    }

    private func groupView(_ group: Group) -> some View {
        HStack(alignment: .top, spacing: Spacing.m) {
            SymbolTile(group.symbol, tint: Palette.ochre, size: 28)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(group.title).font(.body.weight(.medium))
                Text(group.label).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Text(group.fix).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(group.paths.prefix(3), id: \.self) { path in
                    Text(Self.abbreviated(path))
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if group.paths.count > 3 {
                    Text("and \((group.paths.count - 3).formatted()) more")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if group.protection == .rootOnly {
                    Button("Copy Command") { Self.copyMeasuringCommand(for: group.paths) }
                        .controlSize(.small)
                        .padding(.top, Spacing.xxs)
                        .help("Copies a Terminal command that measures these folders as an administrator: \(Self.measuringCommand(for: group.paths.prefix(1)))…")
                }
            }
        }
    }

    struct Group: Identifiable, Equatable {
        let id: String
        let title: String
        let symbol: String
        /// The gap's name: privacy-protected, root-only, SIP-protected, or couldn't be read.
        let label: String
        /// What would open it, or why nothing needs to.
        let fix: String
        let protection: SkippedLocation.Protection?
        var paths: [String]
    }

    /// The groups, privacy-protected ones first since the person can open those. Files & Folders
    /// areas each have their own switch in System Settings, so they're listed one by one;
    /// everything under one permission is listed together.
    /// - Parameter fullDiskAccess: How much of Full Disk Access Raker has. Without all of it, some
    ///   locations outside the home folder that macOS refused may open with it.
    static func groups(of locations: [SkippedLocation], fullDiskAccess: AccessMap.Coverage) -> [Group] {
        var result: [Group] = []
        for location in locations {
            let group = group(for: location, fullDiskAccess: fullDiskAccess)
            if let index = result.firstIndex(where: { $0.id == group.id }) {
                result[index].paths.append(location.path)
            } else {
                var new = group
                new.paths = [location.path]
                result.append(new)
            }
        }
        let order: [SkippedLocation.Protection?] = [.privacy, .rootOnly, .systemIntegrity, nil]
        return result.sorted {
            let first = order.firstIndex(of: $0.protection) ?? order.count
            let second = order.firstIndex(of: $1.protection) ?? order.count
            return first != second ? first < second : $0.paths.count > $1.paths.count
        }
    }

    private static func group(for location: SkippedLocation, fullDiskAccess: AccessMap.Coverage) -> Group {
        switch (location.protection, location.reason) {
        case (.privacy, .permissionDenied(let area)):
            let label = "Privacy-protected"
            switch area.permission {
            case .filesAndFolders:
                return Group(id: area.rawValue, title: area.title, symbol: area.symbol, label: label,
                             fix: "Allow it in System Settings › Privacy & Security › Files & Folders.",
                             protection: .privacy, paths: [])
            case .fullDiskAccess, .administrator:
                return Group(id: "fullDiskAccess", title: "Full Disk Access", symbol: "lock.shield", label: label,
                             fix: "Mail, Safari, the Trash and other folders macOS protects. Full Disk Access opens them.",
                             protection: .privacy, paths: [])
            case .appData:
                return Group(id: "appData", title: "Other apps' data", symbol: ProtectedArea.otherAppsData.symbol, label: label,
                             fix: "macOS asks before Raker looks inside another app's folders. Full Disk Access covers them too.",
                             protection: .privacy, paths: [])
            }
        case (.rootOnly, _):
            return Group(id: "rootOnly", title: "System and other accounts' folders", symbol: "lock", label: "Root-only",
                         fix: "Their permissions let only macOS's own accounts, or another person's, read them. An administrator can measure them: Copy Command copies a command for Terminal, which asks for your password.",
                         protection: .rootOnly, paths: [])
        case (.systemIntegrity, _):
            let caveat = fullDiskAccess == .all ? "" : " Full Disk Access is off, so some may be privacy-protected instead and open with it."
            return Group(id: "systemIntegrity", title: "Protected by macOS itself", symbol: "lock.shield.fill",
                         label: "SIP-protected",
                         fix: "System Integrity Protection keeps every app out, an administrator's included. Nothing needs changing: macOS looks after them." + caveat,
                         protection: .systemIntegrity, paths: [])
        default:
            return Group(id: "error", title: "Couldn't be read", symbol: "exclamationmark.triangle", label: "Read error",
                         fix: "The disk reported an error, or the item went away during the scan. Scanning again may read it.",
                         protection: nil, paths: [])
        }
    }

    /// A Terminal command that measures the folders as an administrator, read-only: `du` sums
    /// each one, staying on its disk.
    static func measuringCommand(for paths: some Sequence<String>) -> String {
        (["sudo du -shx"] + paths.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }).joined(separator: " ")
    }

    private static func copyMeasuringCommand(for paths: [String]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(measuringCommand(for: paths), forType: .string)
    }

    private static func abbreviated(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path == home || path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}

/// A calm note under a list: some locations were protected, with details on request.
struct ProtectedLocationsNotice: View {
    @Bindable var model: AppModel
    let locations: [SkippedLocation]

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.m) {
            Image(systemName: "lock.shield")
                .font(.title3)
                .foregroundStyle(Palette.review)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text("\(locations.count.formatted()) location\(locations.count == 1 ? " is" : "s are") protected by macOS")
                    .font(.headline)
                Text("Raker couldn't look inside, so they aren't listed. Full Disk Access lets Raker measure them.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Details…") { model.isShowingUnreadable = true }
                .popover(isPresented: $model.isShowingUnreadable, arrowEdge: .top) {
                    SkippedLocationsView(model: model, locations: locations) { model.isShowingUnreadable = false }
                }
        }
        .padding(.vertical, Spacing.xs)
    }
}

/// Opens Settings at the Access Center.
struct AccessSettingsButton: View {
    let model: AppModel
    var onOpen: () -> Void = {}
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("Open Access Settings") {
            model.settingsTab = .access
            onOpen()
            openSettings()
        }
    }
}
