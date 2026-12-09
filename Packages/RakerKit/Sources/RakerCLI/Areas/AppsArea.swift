import ArgumentParser

/// The commands behind the app's Apps area: the apps you can remove, an app's files, and what
/// removed apps left behind.
enum AppsArea {
    static let commands = CommandGroup(name: "Apps", subcommands: [Apps.self, AppFiles.self, LeftoverFiles.self])
}
