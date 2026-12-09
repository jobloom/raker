import ArgumentParser
import Foundation
import RakerFoundation
import SafetyPolicy

/// The commands behind the app's Clean area: caches, temporary files and logs, cleaning them, and
/// what's left alone: exclusions, locked originals and what the safety policy allows.
enum CleanArea {
    static let commands = CommandGroup(name: "Clean", subcommands: [
        Junk.self, Clean.self, Exclude.self, Exclusions.self, Check.self,
        // `TrashCommand.self` (`raker trash`, in CleanCommands.swift) joins this list in wave 3A,
        // together with the Clean › Trash screen and its review and confirmation: emptying a
        // Trash can't be undone, so it stays unregistered until then.
    ])
}

// MARK: - check

struct Check: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show what the safety policy says about paths. Nothing is removed."
    )

    @Argument(help: "Paths to evaluate.")
    var paths: [String]

    func run() {
        let policy = SafetyPolicy(homeDirectory: NSHomeDirectory(), managedData: loadManagedData())
        for path in paths {
            let absolute = path.hasPrefix("/") ? path : Paths.join(FileManager.default.currentDirectoryPath, path)
            var verdict: String
            switch policy.evaluate(absolute) {
            case .allowed: verdict = "allowed (rules may target it)"
            case .selectionOnly(let reason): verdict = "only by explicit selection (\(reason.rawValue))"
            case .denied(let reason): verdict = "never removable (\(reason.rawValue))"
            }
            if let managed = policy.managedLocation(of: absolute) {
                verdict += "; app data: \(managed.title), managed by \(managed.app)"
            }
            print("\(absolute): \(verdict)")
        }
    }
}
