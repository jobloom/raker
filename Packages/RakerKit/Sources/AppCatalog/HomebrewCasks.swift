import Foundation
import RakerFoundation
import RuleEngine
import SafetyPolicy

/// An app Homebrew installed as a cask, as the install receipt in its Caskroom records it: the
/// apps it put in place, the apps and launchd jobs `brew uninstall` stops, and the paths its
/// `uninstall` and `zap` stanzas remove. Read offline from Homebrew's own files: Raker never
/// runs `brew` and needs no network for it.
public struct HomebrewCask: Sendable, Hashable {
    /// What one of a cask's stanzas removes and stops.
    public struct Stanza: Sendable, Hashable {
        /// Paths it moves to the Trash or deletes, as the cask writes them, with `~` and wildcards.
        public var paths: [String] = []
        /// Folders it removes only when they're empty.
        public var emptyFolders: [String] = []
        /// Bundle IDs of apps it quits first.
        public var quit: [String] = []
        /// Labels of launchd jobs it unloads.
        public var launchctl: [String] = []
        /// IDs of the package receipts it forgets, as patterns `pkgutil --pkgs` matches.
        public var pkgutil: [String] = []

        public init(paths: [String] = [], emptyFolders: [String] = [], quit: [String] = [], launchctl: [String] = [],
                    pkgutil: [String] = []) {
            self.paths = paths
            self.emptyFolders = emptyFolders
            self.quit = quit
            self.launchctl = launchctl
            self.pkgutil = pkgutil
        }
    }

    /// The cask's name in Homebrew, such as `visual-studio-code`.
    public var token: String
    public var version: String?
    /// The apps the cask installed, as full paths.
    public var apps: [String]
    /// What `brew uninstall` removes and stops.
    public var uninstall: Stanza
    /// What `brew uninstall --zap` removes as well: the cask's curated list of the app's files.
    public var zap: Stanza

    public init(token: String, version: String? = nil, apps: [String], uninstall: Stanza = Stanza(), zap: Stanza = Stanza()) {
        self.token = token
        self.version = version
        self.apps = apps
        self.uninstall = uninstall
        self.zap = zap
    }

    /// Bundle IDs of the apps to quit before anything is removed, from both stanzas.
    public var appsToQuit: [String] { Self.unique(uninstall.quit + zap.quit) }

    /// Labels of the launchd jobs both stanzas unload.
    public var launchdLabels: [String] { Self.unique(uninstall.launchctl + zap.launchctl) }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0.lowercased()).inserted }
    }
}

/// The casks Homebrew installed on this Mac, read from the install receipts in its Caskroom
/// (`<prefix>/Caskroom/<token>/.metadata/INSTALL_RECEIPT.json`). A cask without a readable
/// receipt, such as one installed by a much older Homebrew, is left out.
public struct HomebrewCasks: Sendable {
    public var casks: [HomebrewCask]

    public init(casks: [HomebrewCask] = []) {
        self.casks = casks
    }

    /// Where Homebrew keeps its Caskroom: on Apple silicon, then on Intel.
    public static let standardCaskrooms = ["/opt/homebrew/Caskroom", "/usr/local/Caskroom"]

    /// Reads every installed cask's receipt. Nothing when Homebrew isn't installed.
    public static func installed(caskrooms: [String] = standardCaskrooms) -> HomebrewCasks {
        var casks: [HomebrewCask] = []
        for caskroom in caskrooms {
            let tokens = ((try? FileManager.default.contentsOfDirectory(atPath: caskroom)) ?? []).filter { !$0.hasPrefix(".") }
            for token in tokens.sorted() {
                let metadata = Paths.join(Paths.join(caskroom, token), ".metadata")
                guard let receipt = FileManager.default.contents(atPath: Paths.join(metadata, "INSTALL_RECEIPT.json")) else {
                    continue
                }
                let config = FileManager.default.contents(atPath: Paths.join(metadata, "config.json"))
                if let cask = parse(receipt: receipt, token: token, appdir: appdir(fromConfig: config)) {
                    casks.append(cask)
                }
            }
        }
        return HomebrewCasks(casks: casks)
    }

    /// The cask that installed the app: the one that put an app at its path, or else the one that
    /// quits its bundle ID before uninstalling. Nil for an app Homebrew didn't install.
    public func cask(forAppAt path: String, bundleID: String) -> HomebrewCask? {
        let key = PathCanonicalizer.comparisonKey(for: path)
        if let byPath = casks.first(where: { $0.apps.contains { PathCanonicalizer.comparisonKey(for: $0) == key } }) {
            return byPath
        }
        return casks.first { $0.appsToQuit.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame } }
    }

    // MARK: - Reading receipts

    /// The folder Homebrew put apps in for this cask: `appdir` from its config, the one given
    /// explicitly first, /Applications without one.
    static func appdir(fromConfig data: Data?) -> String {
        guard let data, let config = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return "/Applications" }
        for scope in ["explicit", "default"] {
            if let appdir = (config[scope] as? [String: Any])?["appdir"] as? String, appdir.hasPrefix("/") { return appdir }
        }
        return "/Applications"
    }

    /// A cask from its install receipt: `uninstall_artifacts`, a list of one-key objects such as
    /// `{"app": ["Slack.app"]}`, `{"uninstall": [{"quit": …, "launchctl": …, "delete": …}]}` and
    /// `{"zap": [{"trash": […], "rmdir": …}]}`, each value a string or a list of strings.
    static func parse(receipt data: Data, token: String, appdir: String) -> HomebrewCask? {
        guard let receipt = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let artifacts = receipt["uninstall_artifacts"] as? [[String: Any]]
        else { return nil }
        let version = (receipt["source"] as? [String: Any])?["version"] as? String
        var cask = HomebrewCask(token: token, version: version, apps: [])
        for artifact in artifacts {
            for (key, value) in artifact {
                switch key {
                case "app":
                    if let app = appPath(value, appdir: appdir) { cask.apps.append(app) }
                case "uninstall":
                    add(value, to: &cask.uninstall)
                case "zap":
                    add(value, to: &cask.zap)
                default:
                    continue
                }
            }
        }
        return cask
    }

    /// Where an `app` artifact put its app: `["Slack.app"]`, or `["Slack.app", {"target": "Chat.app"}]`
    /// when Homebrew gave it another name or place.
    private static func appPath(_ value: Any, appdir: String) -> String? {
        guard let values = value as? [Any], let source = values.first as? String, !source.isEmpty else { return nil }
        let target = values.dropFirst().compactMap { ($0 as? [String: Any])?["target"] as? String }.first
        let name = target ?? Paths.lastComponent(source)
        if name.hasPrefix("/") { return name }
        if name.hasPrefix("~/") { return nil }
        return Paths.join(appdir, name)
    }

    /// Adds what one stanza's directives list. `pkgutil` names the receipts it forgets, which the
    /// uninstaller lists for the person to check. Directives that run the cask's code, such as
    /// `script` or `signal`, are left out.
    private static func add(_ value: Any, to stanza: inout HomebrewCask.Stanza) {
        let directives = (value as? [[String: Any]]) ?? []
        for directive in directives {
            for (key, value) in directive {
                let strings = Self.strings(value)
                switch key {
                case "trash", "delete": stanza.paths += strings
                case "rmdir": stanza.emptyFolders += strings
                case "quit": stanza.quit += strings
                case "launchctl": stanza.launchctl += strings
                case "pkgutil": stanza.pkgutil += strings
                default: continue
                }
            }
        }
    }

    private static func strings(_ value: Any) -> [String] {
        if let string = value as? String { return string.isEmpty ? [] : [string] }
        return ((value as? [Any]) ?? []).compactMap { $0 as? String }.filter { !$0.isEmpty }
    }
}

extension HomebrewCask {
    /// A path the cask lists, as it is on this Mac: each existing item it matches.
    public struct Match: Sendable, Hashable {
        public var path: String
        /// The cask names this exact item, with no wildcard; only such matches are chosen for you.
        public var isExact: Bool
        /// From `zap`, the cask's list of support files; otherwise from `uninstall`.
        public var isZap: Bool
    }

    /// The items the cask's stanzas name in the person's home folder, where Raker removes things
    /// as the person: each path's existing matches, folders listed as `rmdir` only while they're
    /// empty, and the plists of launchd jobs it unloads that are the person's own agents. What it
    /// names outside the home folder needs an administrator, and is left to `outsideHome(in:)`.
    public func matchesInHome(_ environment: PathEnvironment) -> [Match] {
        var matches: [Match] = []
        var seen = Set<String>()
        func add(_ path: String, exact: Bool, zap: Bool) {
            guard Self.isInside(path, home: environment.home),
                  let key = PathCanonicalizer.comparisonKey(for: path), seen.insert(key).inserted
            else { return }
            matches.append(Match(path: path, isExact: exact, isZap: zap))
        }
        for (stanza, isZap) in [(uninstall, false), (zap, true)] {
            for pattern in stanza.paths {
                guard let expanded = PathPattern.expand(pattern, in: environment) else { continue }
                let exact = !Self.hasWildcard(pattern)
                for path in PathPattern.existingMatches(of: expanded) { add(path, exact: exact, zap: isZap) }
            }
            for pattern in stanza.emptyFolders where !Self.hasWildcard(pattern) {
                guard let path = PathPattern.expand(pattern, in: environment), Self.isEmptyFolder(path) else { continue }
                add(path, exact: true, zap: isZap)
            }
        }
        for label in launchdLabels where AssociatedFileFinder.isToken(label) {
            let plist = Paths.join(environment.home, "Library/LaunchAgents/\(label).plist")
            if FileManager.default.fileExists(atPath: plist) { add(plist, exact: true, zap: false) }
        }
        return matches
    }

    /// What the cask names outside the person's home folder that's there, such as privileged
    /// helpers and launch daemons: removing those needs an administrator, so Raker only lists them.
    /// - Parameter launchdFolders: Where launch daemons and agents for all users are.
    public func outsideHome(in environment: PathEnvironment,
                            launchdFolders: [String] = ["/Library/LaunchDaemons", "/Library/LaunchAgents"]) -> [String] {
        var found: [String] = []
        for pattern in uninstall.paths + zap.paths {
            guard let expanded = PathPattern.expand(pattern, in: environment), !Self.isInside(expanded, home: environment.home)
            else { continue }
            for path in PathPattern.existingMatches(of: expanded) where !found.contains(path) && !apps.contains(path) {
                found.append(path)
            }
        }
        for label in launchdLabels where AssociatedFileFinder.isToken(label) {
            for folder in launchdFolders {
                let plist = Paths.join(folder, "\(label).plist")
                if FileManager.default.fileExists(atPath: plist), !found.contains(plist) { found.append(plist) }
            }
        }
        return found
    }

    static func hasWildcard(_ pattern: String) -> Bool {
        pattern.contains { $0 == "*" || $0 == "?" || $0 == "[" }
    }

    static func isInside(_ path: String, home: String) -> Bool {
        guard let key = PathCanonicalizer.comparisonKey(for: path), let homeKey = PathCanonicalizer.comparisonKey(for: home)
        else { return false }
        return key.hasPrefix(homeKey + "/")
    }

    private static func isEmptyFolder(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
        return ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? ["?"]).filter { $0 != ".DS_Store" }.isEmpty
    }
}
