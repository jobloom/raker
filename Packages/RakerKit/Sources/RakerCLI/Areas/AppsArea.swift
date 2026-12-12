import AppCatalog
import ArgumentParser
import Foundation

/// The commands behind the app's Apps area: the apps you can remove, an app's files, what removed
/// apps left behind, and what launchd starts.
enum AppsArea {
    static let commands = CommandGroup(name: "Apps", subcommands: [Apps.self, AppFiles.self, LeftoverFiles.self, StartupItems.self])
}

// MARK: - startup-items

struct StartupItems: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "startup-items",
        abstract: "List what launchd starts: your launch agents, agents for every user, daemons and what apps registered. Nothing is changed.",
        discussion: """
        Each item with whether launchd has it loaded or running (from launchctl print of your session \
        and of the system domain), the app it belongs to, who signed its program, and a program that's \
        missing, so it can't start. macOS's own are left out. Remove one in the app's Apps › Startup \
        Items, which moves its property list to the Trash and stops it; items for every user and daemons \
        need an administrator's password there. What apps registered is turned on and off in System \
        Settings › General › Login Items.
        """
    )

    @Flag(help: "Print JSON instead of text.")
    var json = false

    func run() async throws {
        let apps = await Task.detached { AppInventory(casks: HomebrewCasks.installed()).apps() }.value
        let report = await Task.detached { LaunchItemFinder(apps: apps).find() }.value
        if json {
            try Output.printJSON(report.items.map(StartupItemJSON.init))
            return
        }
        for place in LaunchItem.Place.allCases {
            let items = report.items(in: place)
            guard !items.isEmpty else { continue }
            print("\n\(place.heading) (\(items.count))")
            for item in items {
                print("  \(item.title)  ·  \(item.stateText)" + (item.owner.map { "  ·  \($0.name)" } ?? ""))
                var details: [String] = []
                if let path = item.path { details.append(Text.abbreviated(path)) }
                if let program = item.program {
                    details.append("runs \(Text.abbreviated(program))" + (item.programState == .missing ? ", which is missing" : ""))
                }
                if item.runsAtLoad { details.append(place == .daemons ? "at startup" : "at login") }
                if item.keepsAlive { details.append("kept running") }
                if let signature = item.signatureText { details.append(signature) }
                if item.isDisabled { details.append("switched off") }
                if item.isApple { details.append("Apple's") }
                if let problem = item.problemText { details.append(problem) }
                if place == .registeredByApps { details.append("turned on and off in Login Items") }
                if !details.isEmpty { print("    " + details.joined(separator: "; ")) }
            }
        }
        let missing = report.items.filter { $0.programState == .missing }.count
        let loaded = report.items.filter(\.state.isLoaded).count
        print("""

        \(Text.count(report.items.count, "item")), \(loaded) loaded now\(missing > 0 ? ", \(missing) with a missing program" : "").
        """)
        if !report.sessionAnswered { print("launchctl didn't answer for your session, so what's loaded there is unknown.") }
        if !report.systemAnswered { print("launchctl didn't answer for the system domain, so what's loaded there is unknown.") }
        for folder in report.unreadableFolders { print("\(Text.abbreviated(folder)) couldn't be read.") }
        print("Nothing was changed. Apps › Startup Items in the app removes or stops one, after asking.")
    }
}

/// One startup item, as `raker startup-items --json` prints it.
struct StartupItemJSON: Encodable {
    struct Owner: Encodable {
        let name: String
        let bundleID: String?
        let appPath: String?
        let evidence: String
    }

    let place: String
    let path: String?
    let label: String?
    let state: String
    let pid: Int32?
    let loadedFrom: String?
    let program: String?
    let programMissing: Bool
    let owner: Owner?
    let signature: String
    let team: String?
    let runsAtLoad: Bool
    let keepsAlive: Bool
    let disabled: Bool
    let apple: Bool
    let problem: String?

    init(_ item: LaunchItem) {
        place = item.place.rawValue
        path = item.path
        label = item.label
        switch item.state {
        case .running(let found):
            state = "running"
            pid = found
            loadedFrom = nil
        case .loaded:
            state = "loaded"
            pid = nil
            loadedFrom = nil
        case .notLoaded:
            state = "notLoaded"
            pid = nil
            loadedFrom = nil
        case .loadedFromElsewhere(let other):
            state = "loadedFromElsewhere"
            pid = nil
            loadedFrom = other
        case .unknown:
            state = "unknown"
            pid = nil
            loadedFrom = nil
        }
        program = item.program
        programMissing = item.programState == .missing
        owner = item.owner.map { Owner(name: $0.name, bundleID: $0.bundleID, appPath: $0.appPath, evidence: $0.evidence.rawValue) }
        switch item.signature {
        case .apple: (signature, team) = ("apple", nil)
        case .developer(let found): (signature, team) = ("developer", found)
        case .otherCertificate: (signature, team) = ("otherCertificate", nil)
        case .adHoc: (signature, team) = ("adHoc", nil)
        case .unsigned: (signature, team) = ("unsigned", nil)
        case .invalid: (signature, team) = ("invalid", nil)
        case .notChecked: (signature, team) = ("notChecked", nil)
        }
        runsAtLoad = item.runsAtLoad
        keepsAlive = item.keepsAlive
        disabled = item.isDisabled
        apple = item.isApple
        problem = item.problem?.rawValue
    }
}

extension LaunchItem.Place {
    var heading: String {
        switch self {
        case .userAgents: "Your launch agents (~/Library/LaunchAgents)"
        case .allUsersAgents: "Launch agents for every user (/Library/LaunchAgents)"
        case .daemons: "Launch daemons (/Library/LaunchDaemons)"
        case .registeredByApps: "Registered by apps (System Settings › General › Login Items)"
        case .elsewhere: "Loaded from elsewhere"
        }
    }
}

extension LaunchItem {
    var stateText: String {
        switch state {
        case .running(let pid): "running (pid \(pid))"
        case .loaded: "loaded"
        case .notLoaded: isDisabled ? "not loaded, switched off" : "not loaded"
        case .loadedFromElsewhere(let other): "a job with its label is loaded from \(Text.abbreviated(other))"
        case .unknown: "state unknown"
        }
    }

    var signatureText: String? {
        switch signature {
        case .apple: "signed by Apple"
        case .developer(let team): "signed by a developer (team \(team))"
        case .otherCertificate: "signed with a certificate Apple didn't issue"
        case .adHoc: "signed ad hoc"
        case .unsigned: "not signed"
        case .invalid: "its signature doesn't match the program"
        case .notChecked: nil
        }
    }

    var problemText: String? {
        switch problem {
        case .unreadable: "its property list couldn't be read"
        case .link: "a link, which launchd doesn't load from here"
        case .noLabel: "no label, so launchd never loads it"
        case .propertyListGone: "its property list is gone; it runs until it's stopped or the Mac restarts"
        case nil: nil
        }
    }
}
