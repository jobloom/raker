import ArgumentParser

/// The commands behind the app's History area: past cleanups, putting them back, and saved scans.
enum HistoryArea {
    static let commands = CommandGroup(name: "History", subcommands: [History.self, Restore.self, Snapshots.self])
}
