import ArgumentParser
import FileSystemKit
import Foundation

/// The commands behind the app's System area: the disk's capacity, the Mac's readings, and the few
/// jobs only root can do (`raker root`, with sudo).
enum SystemArea {
    static let commands = CommandGroup(name: "System", subcommands: [Volume.self, Performance.self, RootCommand.self])
}

// MARK: - volume

struct Volume: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show capacity of the volume that holds a path.")

    @Argument(help: "Any path on the volume.")
    var path = "/"

    func run() throws {
        let space = try VolumeInfo.space(containing: path)
        let name = VolumeInfo.name(containing: path) ?? path
        print(name)
        print(Output.row("  Capacity", size: space.total, detail: ""))
        print(Output.row("  Used", size: space.used, detail: ""))
        print(Output.row("  Free", size: space.free, detail: ""))
        print(Output.row("  Available, including purgeable", size: space.availableIncludingPurgeable, detail: ""))
        print(Output.row("  Purgeable (estimate)", size: space.purgeableEstimate, detail: ""))
    }
}
