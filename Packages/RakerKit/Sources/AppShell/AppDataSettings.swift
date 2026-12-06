import DesignSystem
import SafetyPolicy
import SwiftUI

/// Settings › Access: the data apps manage, which Raker never suggests and asks about before
/// staging. The list is built in and read-only; people protect more with exclusions and locked
/// originals.
struct AppDataSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        AccessSection(
            title: "Data Apps Manage",
            detail: "Raker never counts these as caches or old downloads, never chooses them for you, and asks before you stage them. Once an app is removed, Leftovers lists its data, unchecked."
        ) {
            VStack(alignment: .leading, spacing: Spacing.m) {
                row(title: "Apps' sandboxes", where: "~/Library/Containers and ~/Library/Group Containers",
                    explanation: "What apps keep in their sandbox: documents, libraries, settings and databases. Only their caches and temporary files are ever cleaned.")
                ForEach(model.appDataList) { location in
                    Divider()
                    row(title: location.title, where: place(of: location), explanation: location.explanation)
                }
                Divider()
                HStack(alignment: .firstTextBaseline) {
                    Text("This list is built in. To keep something else, exclude it or lock it as an original.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Exclusions…") { model.settingsTab = .exclusions }
                }
            }
        }
    }

    private func row(title: String, where place: String, explanation: String) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            Text(title)
                .font(.callout.weight(.medium))
            Text(place)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Text(explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    /// Where the data is: its folders with the home folder as ~, and its package types.
    private func place(of location: ManagedLocation) -> String {
        let home = NSHomeDirectory()
        let paths = location.paths.map { $0 == home || $0.hasPrefix(home + "/") ? "~" + $0.dropFirst(home.count) : $0 }
        let packages = location.extensions.map { "any .\($0)" }
        return (paths + packages).joined(separator: ", ")
    }
}
