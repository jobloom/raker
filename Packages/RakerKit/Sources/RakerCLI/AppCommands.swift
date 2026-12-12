import AppCatalog
import ArgumentParser
import Foundation
import RakerFoundation
import RakerModel
import SafetyPolicy
import SystemKit

// MARK: - apps

struct Apps: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "List the apps you can remove, wherever they are, with their version, where each came from and what it runs on.",
        discussion: """
        Raker looks in /Applications and ~/Applications and the folders inside them, at macOS's own apps, and asks \
        Spotlight for apps anywhere else, such as Downloads or another drive. Apps that are part of macOS are listed \
        with --show macos; Raker never removes them. Intel-only apps need Rosetta 2. Read-only.
        """
    )

    enum Show: String, ExpressibleByArgument, CaseIterable {
        case removable
        case outside
        case macos

        var filter: AppFilter {
            switch self {
            case .removable: .removable
            case .outside: .outsideApplications
            case .macos: .partOfMacOS
            }
        }
    }

    @Option(help: "Which apps: removable, outside (removable ones outside the Applications folders) or macos (part of macOS).")
    var show: Show = .removable

    @Flag(help: "Sort by size, measuring every app first.")
    var bySize = false

    @Flag(help: "Also list what Spotlight returned that isn't an app to list, and why.")
    var skipped = false

    func run() async throws {
        let report = await Task.detached { AppInventory(casks: HomebrewCasks.installed()).find() }.value
        var apps = report.apps.filter(show.filter.includes)
        var sizes: [String: SizeEstimate] = [:]
        if bySize {
            let bundles = apps.map { AppFile(path: $0.path, kind: .application, confidence: .high, isShared: false, reason: .bundle) }
            sizes = await Task.detached { AppFile.measure(bundles) }.value.mapValues(\.size)
            apps.sort { (sizes[$0.path]?.allocated ?? 0) > (sizes[$1.path]?.allocated ?? 0) }
        }
        for app in apps {
            let details = ([app.version, app.source.title] + app.kindTitles + [app.architecture == .intel ? "Intel only" : nil])
                .compactMap { $0 }
            if bySize {
                print(Output.row(app.name, size: sizes[app.path]?.allocated ?? 0, detail: details.joined(separator: ", ")))
            } else {
                print(app.name.padding(toLength: 40, withPad: " ", startingAt: 0) + " " + details.joined(separator: ", "))
            }
        }

        let removable = report.apps.filter(\.isRemovable)
        let outside = removable.filter(\.isOutsideApplications).count
        let system = report.apps.count - removable.count
        let intel = apps.filter { $0.architecture == .intel }.count
        print("""

        \(Text.count(removable.count, "app")) you can remove, \(outside) of them outside the Applications folders. \
        \(system) more \(system == 1 ? "is" : "are") part of macOS\(show == .macos ? "" : " (--show macos)").\
        \(intel > 0 ? " \(intel) listed \(intel == 1 ? "is" : "are") Intel-only." : "")
        Looked in \(report.folders.map(Text.abbreviated).formatted(.list(type: .and))), with the folders inside them, \
        and in \(report.systemFolders.formatted(.list(type: .and))).
        """)
        switch report.spotlight {
        case .notAsked:
            break
        case .noAnswer:
            print("Spotlight didn't answer, so apps outside these folders may be missing.")
        case .answered(let results):
            let skippedCount = results.skipped.values.reduce(0, +)
            let reasons = AppInventory.Skip.allCases.compactMap { reason in
                results.skipped[reason].map { "\($0) \(reason.title)" }
            }
            print("Spotlight returned \(Text.count(results.total, "app bundle")): \(results.alreadyFound) already listed, "
                + "\(results.added) more \(results.added == 1 ? "app" : "apps"), \(skippedCount) left out"
                + (reasons.isEmpty ? "." : ": " + reasons.joined(separator: ", ") + "."))
            if skipped {
                for reason in AppInventory.Skip.allCases {
                    for path in results.skippedPaths[reason] ?? [] {
                        print("  \(reason.title): \(Text.abbreviated(path))")
                    }
                }
            }
        }
        print("`raker app <name>` lists an app's files.")
    }
}

extension Text {
    /// "1 app", "2 apps".
    static func count(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }
}

extension AppBundleInfo {
    /// What sets the app apart, beyond where it came from.
    var kindTitles: [String] {
        var titles: [String] = []
        if platform == .iPhoneOrIPad { titles.append("iPhone/iPad app") }
        if isOutsideApplications {
            titles.append("outside Applications, in " + Text.abbreviated((path as NSString).deletingLastPathComponent))
        }
        if let volume { titles.append("on \(volume)") }
        return titles
    }
}

extension AppInventory.Skip {
    var title: String {
        switch self {
        case .insideBundle: "inside another bundle"
        case .trash: "in the Trash"
        case .library: "in a Library folder"
        case .buildOutput: "build output"
        case .backup: "in a Time Machine backup"
        case .hidden: "in a hidden folder"
        case .managed: "kept by macOS or a package manager"
        case .readOnlyVolume: "on a read-only volume"
        case .unreadable: "not a readable app"
        }
    }
}

// MARK: - app

struct AppFiles: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "app",
        abstract: "List an app's files across your Library, what it installed for every user, and how sure Raker is that each belongs to it.",
        discussion: """
        Read-only. ✓ marks what uninstalling would choose for you: certain matches no other app uses. For an app \
        Homebrew installed as a cask, the files its cask lists, read from Homebrew's own records, count as the app's. \
        Launch daemons, launch agents for every user and privileged helper tools are listed but never chosen: \
        removing them needs an administrator. So do the app's package receipts, which `sudo raker root \
        forget-receipt` forgets.
        """
    )

    @Argument(help: "The app's name, its bundle ID, or the path of an app bundle anywhere.")
    var query: String

    func run() async throws {
        let casks = HomebrewCasks.installed()
        let apps = AppInventory(casks: casks).apps()
        let app: AppBundleInfo
        if query.lowercased().hasSuffix(".app"), let bundle = AppInventory.info(at: Text.absolute(query)) {
            app = bundle
        } else {
            // By its bundle ID, or by any of its names: "Visual Studio Code" calls itself "Code".
            let matches = apps.filter { app in
                app.bundleID.caseInsensitiveCompare(query) == .orderedSame
                    || ([app.name] + app.names).contains { $0.localizedCaseInsensitiveContains(query) }
            }
            let exact = matches.first { app in ([app.name] + app.names).contains { $0.caseInsensitiveCompare(query) == .orderedSame } }
            guard let found = exact ?? matches.first else {
                throw ValidationError("No installed app matches \"\(query)\".")
            }
            app = found
        }
        let pack = try? loadPack()
        let rules = pack?.rules ?? []
        let managed = loadManagedData()
        let stored = StoredRules.load()
        let identity = AppIdentity.of(app)
        let files = await Task.detached {
            AssociatedFileFinder(otherApps: apps, rules: rules, managedData: managed, exclusions: stored.exclusions,
                                 lockedOriginals: stored.lockedOriginals, casks: casks).files(for: app, identity: identity)
        }.value
        let sizes = await Task.detached { AppFile.measure(files) }.value

        print("\(app.name) \(app.version ?? "")  ·  \(app.bundleID)  ·  \(([app.source.title] + app.kindTitles).joined(separator: ", "))")
        if !app.isRemovable { print("Part of macOS: Raker won't remove it or reset it; its files are listed to look at.") }
        // Nothing of an app that's part of macOS is ever chosen.
        let isChosen = { (file: AppFile) in app.isRemovable && file.isPreselected }
        for file in files {
            let mark = isChosen(file) ? "✓" : " "
            var detail = "\(file.kind.title), \(file.confidence.title.lowercased()) confidence"
            if file.isShared { detail += ", may be shared" }
            if let cask = file.cask { detail += ", listed by the \(cask) cask" }
            if let managed = file.managedBy { detail += ", kept: \(managed.title)" }
            if file.isForAllUsers { detail += ", for every user: needs an administrator" }
            if let kept = Output.keptDetail(file) { detail += ", kept: \(kept)" }
            if sizes[file.path]?.isRefused == true { detail += ", not readable without Full Disk Access" }
            print(Output.row("\(mark) \(Text.abbreviated(file.path))", size: sizes[file.path]?.size.allocated ?? 0, detail: detail))
        }
        let total = files.reduce(UInt64(0)) { $0 &+ (sizes[$1.path]?.size.allocated ?? 0) }
        let chosen = files.filter(isChosen).reduce(UInt64(0)) { $0 &+ (sizes[$1.path]?.size.allocated ?? 0) }
        let choice = app.isRemovable ? "Uninstalling would choose \(ByteCount(chosen).formatted)." : "None of it can be uninstalled."
        print("\n\(files.count) items, \(ByteCount(total).formatted). \(choice) Nothing was changed.")
        // What the app manages stays unless the person chooses it, and Raker asks first.
        for file in files where app.isRemovable {
            guard let managed = file.managedBy else { continue }
            print("Keeps \(managed.title) (\(ByteCount(sizes[file.path]?.size.allocated ?? 0).formatted)) unless you choose it: \(managed.explanation)")
        }
        let forAllUsers = files.filter(\.isForAllUsers)
        if app.isRemovable, !forAllUsers.isEmpty {
            print("\(Text.count(forAllUsers.count, "item")) installed for every user \(forAllUsers.count == 1 ? "isn't" : "aren't") chosen: "
                + "in the app, check them to remove them too, after an administrator's password.")
        }
        let cask = casks.cask(forAppAt: app.path, bundleID: app.bundleID)
        if let cask {
            print("Installed with Homebrew as \(cask.token)\(cask.version.map { " \($0)" } ?? ""): the files its cask lists are this app's.")
            let listed = Set(files.map(\.path))
            let outside = cask.outsideHome(in: .current()).filter { !listed.contains($0) }
            if !outside.isEmpty {
                print("Its cask also names \(Text.count(outside.count, "item")) outside your home folder that Raker doesn't list or remove:")
                for path in outside { print("  \(path)") }
            }
        }
        let receipts = app.isRemovable ? await Task.detached { PackageReceipts().receipts(for: app, identity: identity, cask: cask) }.value : []
        if !receipts.isEmpty {
            print("Package receipts, never chosen; `sudo raker root forget-receipt <id>` forgets one:")
            for receipt in receipts {
                let about = [receipt.version.map { "version \($0)" }, receipt.isCertain ? nil : "named after the app"].compactMap { $0 }
                print("  \(receipt.id)" + (about.isEmpty ? "" : " (\(about.joined(separator: ", ")))"))
            }
        }
        if app.isRemovable, let vendor = pack?.vendorUninstaller(forBundleID: app.bundleID) {
            print("\(vendor.app) has an uninstaller of its own: \(vendor.instructions)")
        }
    }
}

// MARK: - leftovers

struct LeftoverFiles: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "leftovers",
        abstract: "List files left behind by apps that are no longer installed.",
        discussion: """
        Only what macOS knew as an app counts: one that had a sandbox or saved windows, or a \
        background agent whose program is gone. Read-only. ✓ marks what cleaning would choose \
        for you: leftovers no installed app could use. A removed app's library and settings are \
        listed as its data but never chosen.
        """
    )

    func run() async throws {
        let managed = loadManagedData()
        let stored = StoredRules.load()
        let groups = await Task.detached {
            let installed = AppInventory().apps().map(AppIdentity.of)
            return LeftoverFinder(apps: LaunchServicesAppDirectory(), installed: installed, managedData: managed,
                                  exclusions: stored.exclusions, lockedOriginals: stored.lockedOriginals).leftovers()
        }.value
        let files = groups.flatMap(\.files)
        let sizes = await Task.detached { AppFile.measure(files) }.value
        func size(_ group: Leftovers) -> UInt64 {
            group.files.reduce(UInt64(0)) { $0 &+ (sizes[$1.path]?.size.allocated ?? 0) }
        }

        for group in groups.sorted(by: { size($0) > size($1) }) {
            print(Output.row(group.bundleID, size: size(group), detail: group.files.count == 1 ? "1 item" : "\(group.files.count) items"))
            for file in group.files {
                let mark = file.isPreselected ? "✓" : " "
                var detail = file.kind.title
                if file.isShared { detail += ", may be shared" }
                if let data = file.removedAppData { detail += ", \(data.title): never chosen; keep it if you might install the app again" }
                if let kept = Output.keptDetail(file) { detail += ", kept: \(kept)" }
                if sizes[file.path]?.isRefused == true { detail += ", not readable without Full Disk Access" }
                print(Output.row("  \(mark) \(Text.abbreviated(file.path))", size: sizes[file.path]?.size.allocated ?? 0, detail: detail))
            }
        }
        let total = files.reduce(UInt64(0)) { $0 &+ (sizes[$1.path]?.size.allocated ?? 0) }
        let chosen = files.filter(\.isPreselected).reduce(UInt64(0)) { $0 &+ (sizes[$1.path]?.size.allocated ?? 0) }
        print("\n\(groups.count) removed apps, \(files.count) items, \(ByteCount(total).formatted). Cleaning would choose \(ByteCount(chosen).formatted). Nothing was changed.")
    }
}

extension AppBundleInfo.Source {
    var title: String {
        switch self {
        case .appStore: "App Store"
        case .setapp: "Setapp"
        case .apple: "Part of macOS"
        case .direct: "Downloaded"
        case .homebrew: "Homebrew"
        }
    }
}

extension AppFile.Kind {
    var title: String {
        switch self {
        case .application: "Application"
        case .supportFiles: "Support files"
        case .caches: "Caches"
        case .preferences: "Preferences"
        case .container: "Container"
        case .groupContainer: "Shared container"
        case .savedState: "Saved windows"
        case .webData: "Website data"
        case .logs: "Logs"
        case .launchAgent: "Launch agent"
        case .launchDaemon: "Launch daemon"
        case .privilegedHelper: "Privileged helper"
        case .scripts: "Scripts"
        case .temporary: "Temporary files"
        }
    }
}

extension AppFile.Confidence {
    var title: String {
        switch self {
        case .high: "High"
        case .medium: "Medium"
        case .low: "Low"
        }
    }
}

extension Output {
    /// What a listed file keeps for the person, as `raker app` and `raker leftovers` say it: they
    /// excluded or locked it, or it holds something they did. Nil when it keeps nothing.
    static func keptDetail(_ file: AppFile) -> String? {
        guard let kept = file.kept else { return nil }
        if file.isKeptItself { return kept.isLockedOriginal ? "a locked original" : "you excluded it" }
        let what = Text.abbreviated(kept.path)
        return kept.isLockedOriginal ? "holds \(what), a locked original" : "holds \(what), which you excluded"
    }
}
