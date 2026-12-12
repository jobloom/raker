import FileSystemKit
import Foundation
import RakerFoundation
import RakerModel
import RuleEngine
import SafetyPolicy
import ScanEngine
import Security
import Synchronization

/// Identifiers that tie files to an app.
public struct AppIdentity: Sendable, Hashable {
    public var bundleID: String
    public var names: [String]
    public var teamID: String?
    /// App groups from the app's entitlements; their containers hold the app's shared data.
    public var appGroups: [String]
    /// Bundle IDs of the login items, helpers and XPC services inside the app.
    public var helperIDs: [String]
    /// The labels of the privileged helpers the app installs for every user (`SMPrivilegedExecutables`
    /// in its Info.plist): each a tool in /Library/PrivilegedHelperTools and a daemon in
    /// /Library/LaunchDaemons by that name.
    public var privilegedExecutables: [String]

    public init(bundleID: String, names: [String], teamID: String? = nil, appGroups: [String] = [], helperIDs: [String] = [],
                privilegedExecutables: [String] = []) {
        self.bundleID = bundleID
        self.names = names
        self.teamID = teamID
        self.appGroups = appGroups
        self.helperIDs = helperIDs
        self.privilegedExecutables = privilegedExecutables
    }

    /// Reads the app's code signature and the bundles embedded in it.
    public static func of(_ app: AppBundleInfo) -> AppIdentity {
        var identity = AppIdentity(bundleID: app.bundleID, names: app.names)
        var code: SecStaticCode?
        var information: CFDictionary?
        if SecStaticCodeCreateWithPath(URL(fileURLWithPath: app.path) as CFURL, [], &code) == errSecSuccess, let code,
           SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
           let signing = information as? [String: Any] {
            identity.teamID = signing[kSecCodeInfoTeamIdentifier as String] as? String
            let entitlements = signing[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
            identity.appGroups = entitlements?["com.apple.security.application-groups"] as? [String] ?? []
        }
        let embedded = ["Contents/Library/LoginItems", "Contents/XPCServices", "Contents/Library/SystemExtensions",
                        "Contents/Library/LaunchServices", "Contents/Helpers"]
        var helpers: [String] = []
        for folder in embedded {
            let base = Paths.join(app.path, folder)
            for name in (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? [] {
                let plist = NSDictionary(contentsOfFile: Paths.join(base, name + "/Contents/Info.plist"))
                if let id = plist?["CFBundleIdentifier"] as? String {
                    helpers.append(id)
                } else if folder.hasSuffix("LaunchServices"), name.contains(".") {
                    // Privileged helpers are bare executables named after their bundle ID.
                    helpers.append(name)
                }
            }
        }
        identity.helperIDs = helpers.filter { $0 != app.bundleID }.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
        let info = NSDictionary(contentsOfFile: Paths.join(app.path, "Contents/Info.plist"))
        identity.privilegedExecutables = ((info?["SMPrivilegedExecutables"] as? [String: Any]).map { Array($0.keys) } ?? [])
            .filter { Launchd.isLabel($0) }.sorted()
        return identity
    }
}

/// A file or folder that belongs to an app, and how sure Raker is of that.
public struct AppFile: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable, CaseIterable {
        case application
        case supportFiles
        case caches
        case preferences
        case container
        case groupContainer
        case savedState
        case webData
        case logs
        case launchAgent
        /// A launch daemon's property list, in /Library/LaunchDaemons: removed through root operations.
        case launchDaemon
        /// A privileged helper tool, in /Library/PrivilegedHelperTools: removed through root operations.
        case privilegedHelper
        case scripts
        case temporary
    }

    public enum Confidence: Int, Sendable, Comparable {
        case low
        case medium
        case high

        public static func < (lhs: Confidence, rhs: Confidence) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// Why Raker thinks it belongs to the app.
    public enum Reason: Sendable, Hashable {
        case bundle
        case bundleID
        case helperID(String)
        case appGroup(String)
        case bundleIDPrefix
        /// A rule in the rule pack says this location belongs to the app.
        case rule(String)
        case name
        /// The Homebrew cask that installed the app lists it, in its `uninstall` or `zap` stanza.
        case homebrew(cask: String)
        /// A launchd property list for every user names the app (`AssociatedBundleIdentifiers`) or
        /// runs its program or its privileged helper, or it's the helper such a property list runs.
        case launchdJob
    }

    public var path: String
    public var kind: Kind
    public var confidence: Confidence
    /// Another installed app may use it too.
    public var isShared: Bool
    public var reason: Reason
    /// The data an app manages that this is, or holds, such as the app's library. It's listed
    /// apart when uninstalling and, once the app is gone, in Leftovers as the app's data; it's
    /// never chosen for you, and staging it asks first.
    public var managedBy: ManagedLocation?
    /// What the person keeps that removing this would take along: they excluded it or locked it
    /// as an original, or something inside it. It's never chosen for you and can't go in the Tray.
    public var kept: SafetyPolicy.KeptItem?
    /// The Homebrew cask that lists it, whichever way Raker found it: strong evidence it's the
    /// app's, which the safety policy still checks.
    public var cask: String?
    /// Installed for every user, outside the home folder: a launch daemon, a launch agent for
    /// every user or a privileged helper tool. Only root operations remove it, after an
    /// administrator's password, so it's never chosen for anyone: the person checks it.
    public var isForAllUsers: Bool

    public var id: String { path }

    /// Chosen for you when uninstalling: only certain matches that no other app uses, never data
    /// an app manages, such as its library, never what the person keeps or a folder holding some,
    /// and never what's installed for every user.
    public var isPreselected: Bool {
        confidence == .high && !isShared && managedBy == nil && kept == nil && !isForAllUsers
    }

    /// Whether the person excluded or locked this itself, or a folder around it, rather than
    /// something inside it.
    public var isKeptItself: Bool {
        guard let kept, let key = PathCanonicalizer.comparisonKey(for: path),
              let keptKey = PathCanonicalizer.comparisonKey(for: kept.path)
        else { return false }
        return key == keptKey || key.hasPrefix(keptKey + "/")
    }

    public init(path: String, kind: Kind, confidence: Confidence, isShared: Bool, reason: Reason,
                managedBy: ManagedLocation? = nil, kept: SafetyPolicy.KeptItem? = nil, cask: String? = nil,
                isForAllUsers: Bool = false) {
        self.path = path
        self.kind = kind
        self.confidence = confidence
        self.isShared = isShared
        self.reason = reason
        self.managedBy = managedBy
        self.kept = kept
        self.cask = cask
        self.isForAllUsers = isForAllUsers
    }
}

extension SafetyPolicy {
    /// The data an app manages that a file found for an app is, is in, or holds: what its path
    /// tells, and for a folder a library package inside it, such as a Photos library moved there.
    func managedLocation(ofAppFile path: String, libraryNames: ExtensionMatcher) -> ManagedLocation? {
        if let managed = managedLocation(of: path) { return managed }
        guard !libraryNames.isEmpty, (try? FileStatus.of(path))?.isDirectory == true else { return nil }
        return BulkWalker.firstItem(inside: path, named: libraryNames).flatMap(managedLocation(of:))
    }
}

/// Where apps install parts for every user, outside the home folder: launch daemons, launch agents
/// for every user and privileged helper tools. Root owns these folders, so only root operations
/// remove what's in them. Tests give folders of their own.
public struct SystemComponentFolders: Sendable, Hashable {
    public var launchDaemons: String
    public var launchAgents: String
    public var privilegedHelperTools: String

    public init(launchDaemons: String, launchAgents: String, privilegedHelperTools: String) {
        self.launchDaemons = launchDaemons
        self.launchAgents = launchAgents
        self.privilegedHelperTools = privilegedHelperTools
    }

    public static let standard = SystemComponentFolders(
        launchDaemons: "/Library/LaunchDaemons", launchAgents: "/Library/LaunchAgents",
        privilegedHelperTools: "/Library/PrivilegedHelperTools")

    /// The kind of file an item directly in one of the folders is; nil anywhere else.
    func kind(of path: String) -> AppFile.Kind? {
        let folder = (path as NSString).deletingLastPathComponent
        if LaunchItemFinder.isSameFile(folder, launchDaemons) { return path.lowercased().hasSuffix(".plist") ? .launchDaemon : nil }
        if LaunchItemFinder.isSameFile(folder, launchAgents) { return path.lowercased().hasSuffix(".plist") ? .launchAgent : nil }
        if LaunchItemFinder.isSameFile(folder, privilegedHelperTools) { return .privilegedHelper }
        return nil
    }
}

/// Finds an app's files across the user's Library and per-user folders, what it installed for every
/// user (its launch daemons, launch agents and privileged helper tools), and, for an app Homebrew
/// installed, the files its cask lists.
public struct AssociatedFileFinder: Sendable {
    private let environment: PathEnvironment
    private let otherApps: [AppBundleInfo]
    private let rules: [Rule]
    private let policy: SafetyPolicy
    private let libraryNames: ExtensionMatcher
    private let casks: HomebrewCasks
    private let systemFolders: SystemComponentFolders

    /// - Parameters:
    ///   - otherApps: The other installed apps, to tell when a file may be shared.
    ///   - rules: Rules that name the apps they belong to, such as a browser's cache rule.
    ///   - managedData: The rule pack's list of data apps manage, expanded for this Mac. Such data,
    ///     an app's sandbox, and a folder holding some, is listed apart and never chosen for you.
    ///   - exclusions, lockedOriginals: The person's rules. What they name, and a folder holding
    ///     some, is listed but never chosen for you.
    ///   - casks: The casks Homebrew installed. The paths a cask's `uninstall` and `zap` stanzas
    ///     name in the home folder are the app's, with high confidence, and chosen for you only
    ///     where the cask names the exact item; the safety policy checks them like anything else.
    ///   - systemFolders: Where apps install parts for every user; the system's own unless given.
    public init(environment: PathEnvironment = .current(), otherApps: [AppBundleInfo], rules: [Rule] = [],
                managedData: [ManagedLocation] = [], exclusions: [String] = [], lockedOriginals: [String] = [],
                casks: HomebrewCasks = HomebrewCasks(), systemFolders: SystemComponentFolders = .standard) {
        self.environment = environment
        self.otherApps = otherApps
        self.rules = rules
        self.casks = casks
        self.systemFolders = systemFolders
        policy = SafetyPolicy(homeDirectory: environment.home, exclusions: exclusions, lockedOriginals: lockedOriginals,
                              managedData: managedData)
        libraryNames = ExtensionMatcher(managedData.flatMap(\.extensions))
    }

    /// The app bundle and its files, most certain first within each kind.
    public func files(for app: AppBundleInfo, identity: AppIdentity) -> [AppFile] {
        var found: [String: AppFile] = [:]
        func add(_ pattern: String, _ kind: AppFile.Kind, _ confidence: AppFile.Confidence, _ reason: AppFile.Reason) {
            guard let expanded = PathPattern.expand(pattern, in: environment) else { return }
            for path in PathPattern.existingMatches(of: expanded) where path != app.path {
                if let existing = found[path], existing.confidence >= confidence { continue }
                found[path] = AppFile(path: path, kind: kind, confidence: confidence,
                                      isShared: isShared(path, reason: reason, app: app), reason: reason,
                                      managedBy: policy.managedLocation(ofAppFile: path, libraryNames: libraryNames),
                                      kept: policy.keptItem(affecting: path))
            }
        }

        for id in [identity.bundleID] + identity.helperIDs where Self.isToken(id) {
            let reason: AppFile.Reason = id == identity.bundleID ? .bundleID : .helperID(id)
            add("~/Library/Application Support/\(id)", .supportFiles, .high, reason)
            add("~/Library/Caches/\(id)", .caches, .high, reason)
            add("~/Library/Preferences/\(id).plist", .preferences, .high, reason)
            add("~/Library/Preferences/ByHost/\(id).*.plist", .preferences, .high, reason)
            add("~/Library/Containers/\(id)", .container, .high, reason)
            add("~/Library/Saved Application State/\(id).savedState", .savedState, .high, reason)
            add("~/Library/HTTPStorages/\(id)", .webData, .high, reason)
            add("~/Library/HTTPStorages/\(id).binarycookies", .webData, .high, reason)
            add("~/Library/WebKit/\(id)", .webData, .high, reason)
            add("~/Library/Cookies/\(id).binarycookies", .webData, .high, reason)
            add("~/Library/Logs/\(id)", .logs, .high, reason)
            add("~/Library/LaunchAgents/\(id).plist", .launchAgent, .high, reason)
            add("~/Library/Application Scripts/\(id)", .scripts, .high, reason)
            add("$DARWIN_USER_CACHE_DIR/\(id)", .caches, .high, reason)
            add("$DARWIN_USER_TEMP_DIR/\(id)", .temporary, .high, reason)
        }
        if Self.isToken(identity.bundleID) {
            // Agents named after the app's ID, such as its updater.
            add("~/Library/LaunchAgents/\(identity.bundleID).*.plist", .launchAgent, .medium, .bundleIDPrefix)
        }
        for group in identity.appGroups where Self.isToken(group) {
            // Declared in the app's own entitlements. Shared only if another app from the vendor is installed.
            add("~/Library/Group Containers/\(group)", .groupContainer, .high, .appGroup(group))
            add("~/Library/Application Scripts/\(group)", .scripts, .high, .appGroup(group))
        }
        for rule in rules where rule.appBundleIDs.contains(identity.bundleID) {
            for target in rule.targets {
                add(target.path, Self.kind(ofCategory: rule.category), .high, .rule(rule.id))
            }
        }
        let cask = casks.cask(forAppAt: app.path, bundleID: app.bundleID)
        if let cask {
            addCask(cask, for: app, to: &found)
        }
        addForAllUsers(app, identity: identity, cask: cask, to: &found)
        for name in identity.names where Self.isDistinctive(name) {
            add("~/Library/Application Support/\(name)", .supportFiles, .low, .name)
            add("~/Library/Caches/\(name)", .caches, .low, .name)
            add("~/Library/Logs/\(name)", .logs, .low, .name)
            // "Google Chrome" keeps its files in Google/Chrome.
            let words = name.split(separator: " ", maxSplits: 1).map(String.init)
            if words.count == 2, Self.isToken(words[0]), Self.isToken(words[1]) {
                add("~/Library/Application Support/\(words[0])/\(words[1])", .supportFiles, .medium, .name)
                add("~/Library/Caches/\(words[0])/\(words[1])", .caches, .medium, .name)
                add("~/Library/Logs/\(words[0])/\(words[1])", .logs, .medium, .name)
            }
        }

        let bundle = AppFile(path: app.path, kind: .application, confidence: .high, isShared: false, reason: .bundle,
                             kept: policy.keptItem(affecting: app.path))
        let order = Dictionary(uniqueKeysWithValues: AppFile.Kind.allCases.enumerated().map { ($1, $0) })
        return [bundle] + found.values.sorted { lhs, rhs in
            if lhs.kind != rhs.kind { return order[lhs.kind, default: 0] < order[rhs.kind, default: 0] }
            if lhs.confidence != rhs.confidence { return lhs.confidence > rhs.confidence }
            return lhs.path < rhs.path
        }
    }

    /// What the app's cask lists in the home folder. Each item is checked by the safety policy, as
    /// anything else found for the app is: strong evidence never makes a protected item the app's.
    /// An item the cask names exactly is certain; one it matches with a wildcard is likely, so it
    /// isn't chosen for you. An item found another way keeps its reason and gets the cask's mark.
    private func addCask(_ cask: HomebrewCask, for app: AppBundleInfo, to found: inout [String: AppFile]) {
        for match in cask.matchesInHome(environment) where match.path != app.path {
            guard policy.evaluate(match.path).permitsUserSelection || policy.keptItem(affecting: match.path) != nil else { continue }
            if var existing = found[match.path] {
                existing.cask = cask.token
                found[match.path] = existing
                continue
            }
            let reason = AppFile.Reason.homebrew(cask: cask.token)
            found[match.path] = AppFile(path: match.path, kind: Self.kind(ofPathIn: match.path, home: environment.home),
                                        confidence: match.isExact ? .high : .medium,
                                        isShared: isShared(match.path, reason: reason, app: app), reason: reason,
                                        managedBy: policy.managedLocation(ofAppFile: match.path, libraryNames: libraryNames),
                                        kept: policy.keptItem(affecting: match.path), cask: cask.token)
        }
    }

    /// What the app installed for every user: launch daemons and agents, and privileged helper tools.
    /// They're the app's when they're named after it, its helpers or the privileged helpers its
    /// Info.plist declares; when a property list there names the app or runs its program or one of
    /// those helpers, with the helper it runs; and when its Homebrew cask lists them. Apple's never are,
    /// and nothing here is chosen for anyone (`AppFile.isForAllUsers`): root operations remove them,
    /// each checked again, after an administrator's password.
    private func addForAllUsers(_ app: AppBundleInfo, identity: AppIdentity, cask: HomebrewCask?,
                                to found: inout [String: AppFile]) {
        // What the other installed apps say, read the first time it's needed: a part another app also
        // names, runs from or declares is shared, and the person is told so.
        var others: OtherApps?
        func sharers() -> OtherApps {
            if let others { return others }
            let read = OtherApps(self.otherApps.filter {
                $0.bundleID.caseInsensitiveCompare(app.bundleID) != .orderedSame && $0.path != app.path
            })
            others = read
            return read
        }
        func add(_ path: String, _ kind: AppFile.Kind, _ confidence: AppFile.Confidence, _ reason: AppFile.Reason,
                 shared: Bool, cask token: String? = nil) {
            // A file of its own, directly in its folder, never Apple's, never through a link.
            guard Self.isToken(Paths.lastComponent(path)), !Self.isApples(Paths.lastComponent(path)),
                  let status = try? FileStatus.of(path), !status.isSymlink,
                  kind == .privilegedHelper || !status.isDirectory,
                  policy.evaluate(path).permitsUserSelection || policy.keptItem(affecting: path) != nil
            else { return }
            if var existing = found[path] {
                // However it was found first, it's installed for every user: never chosen for anyone,
                // and a launchd property list carries what it names, to be checked again.
                existing.isForAllUsers = true
                existing.kind = kind
                existing.isShared = existing.isShared || shared
                if let token { existing.cask = token }
                if existing.confidence < confidence {
                    existing.confidence = confidence
                    existing.reason = reason
                }
                found[path] = existing
                return
            }
            found[path] = AppFile(path: path, kind: kind, confidence: confidence, isShared: shared, reason: reason,
                                  kept: policy.keptItem(affecting: path), cask: token, isForAllUsers: true)
        }

        // Named after the app, its helpers, or the privileged helpers it declares.
        let ids = Self.unique([identity.bundleID] + identity.helperIDs + identity.privilegedExecutables)
            .filter { Self.isToken($0) && !Self.isApples($0) }
        for id in ids {
            let reason: AppFile.Reason = id == identity.bundleID ? .bundleID : .helperID(id)
            for (path, kind) in [(Paths.join(systemFolders.launchDaemons, id + ".plist"), AppFile.Kind.launchDaemon),
                                 (Paths.join(systemFolders.launchAgents, id + ".plist"), .launchAgent),
                                 (Paths.join(systemFolders.privilegedHelperTools, id), .privilegedHelper)]
                where FileManager.default.fileExists(atPath: path) {
                add(path, kind, .high, reason, shared: sharers().claims(name: id))
            }
        }

        // What the property lists there say: the app they're for, what they run.
        let helpers = Set(ids.map { Paths.join(systemFolders.privilegedHelperTools, $0) }.map(LaunchItemFinder.folded))
        let bundle = LaunchItemFinder.folded(app.path) + "/"
        let labels = Set((cask?.launchdLabels ?? []).map { $0.lowercased() })
        let prefix = identity.bundleID.lowercased() + "."
        for (folder, kind) in [(systemFolders.launchDaemons, AppFile.Kind.launchDaemon), (systemFolders.launchAgents, .launchAgent)] {
            for name in ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted()
                where name.lowercased().hasSuffix(".plist") && !Self.isApples(name) {
                let path = Paths.join(folder, name)
                guard let data = LaunchItemFinder.readPropertyList(at: path).data, let job = LaunchItemFinder.job(from: data) else {
                    // Named after the app's ID, but unreadable: likely, never certain.
                    if name.lowercased().hasPrefix(prefix) {
                        add(path, kind, .medium, .bundleIDPrefix, shared: sharers().claims(name: String(name.dropLast(6))))
                    }
                    continue
                }
                let program = job.program.map(LaunchItemFinder.folded)
                let names = job.associatedBundleIDs.contains { $0.caseInsensitiveCompare(identity.bundleID) == .orderedSame }
                let runsApp = program.map { $0.hasPrefix(bundle) } ?? false
                let runsHelper = program.map { helpers.contains($0) } ?? false
                let confidence: AppFile.Confidence
                if names || runsApp || runsHelper {
                    confidence = .high
                    add(path, kind, .high, .launchdJob, shared: sharers().claims(job))
                } else if let label = job.label, labels.contains(label.lowercased()), let cask {
                    confidence = .high
                    add(path, kind, .high, .homebrew(cask: cask.token), shared: sharers().claims(job), cask: cask.token)
                } else if name.lowercased().hasPrefix(prefix) {
                    confidence = .medium
                    add(path, kind, .medium, .bundleIDPrefix, shared: sharers().claims(job))
                } else {
                    continue
                }
                // The privileged helper a job of the app runs is the app's too, as sure as the job is,
                // and shared when the job is.
                if let tool = job.program, systemFolders.kind(of: tool) == .privilegedHelper {
                    add(tool, .privilegedHelper, confidence, .launchdJob,
                        shared: sharers().claims(job) || sharers().claims(name: Paths.lastComponent(tool)))
                }
            }
        }

        // What the cask's stanzas name there, directly in those folders.
        guard let cask else { return }
        for pattern in cask.uninstall.paths + cask.zap.paths {
            guard let expanded = PathPattern.expand(pattern, in: environment) else { continue }
            let exact = !HomebrewCask.hasWildcard(pattern)
            for path in PathPattern.existingMatches(of: expanded) {
                guard let kind = systemFolders.kind(of: path) else { continue }
                let name = Paths.lastComponent(path)
                let stem = kind == .privilegedHelper ? name : String(name.dropLast(6))
                add(path, kind, exact ? .high : .medium, .homebrew(cask: cask.token), shared: sharers().claims(name: stem),
                    cask: cask.token)
            }
        }
    }

    /// What the other installed apps name, run from or declare, to tell a part they share.
    struct OtherApps {
        /// Their bundle IDs, lowercased.
        let bundleIDs: Set<String>
        /// Where they are, folded, each followed by "/".
        let bundles: [String]
        /// The privileged helpers their Info.plists declare, lowercased.
        let privilegedExecutables: Set<String>

        init(_ apps: [AppBundleInfo]) {
            bundleIDs = Set(apps.map { $0.bundleID.lowercased() })
            bundles = apps.map { LaunchItemFinder.folded($0.path) + "/" }
            privilegedExecutables = Set(apps.flatMap { app -> [String] in
                let info = NSDictionary(contentsOfFile: Paths.join(app.path, "Contents/Info.plist"))
                return ((info?["SMPrivilegedExecutables"] as? [String: Any]).map { Array($0.keys) } ?? []).map { $0.lowercased() }
            })
        }

        /// Another app is named this, or declares a privileged helper by this name.
        func claims(name: String) -> Bool {
            let folded = name.lowercased()
            return bundleIDs.contains(folded) || privilegedExecutables.contains(folded)
        }

        /// The job names another app, runs from inside one, or is a helper another app declares.
        func claims(_ job: LaunchItemFinder.Job) -> Bool {
            job.associatedBundleIDs.contains { bundleIDs.contains($0.lowercased()) }
                || job.program.map { program in
                    let folded = LaunchItemFinder.folded(program)
                    return bundles.contains { folded.hasPrefix($0) } || claims(name: Paths.lastComponent(program))
                } == true
                || job.label.map { claims(name: $0) } == true
        }
    }

    /// Apple's own, by name: `com.apple.…`.
    static func isApples(_ name: String) -> Bool {
        name.lowercased().hasPrefix("com.apple.")
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0.lowercased()).inserted }
    }

    /// What kind of file a path in the home folder is, from the Library folder it's in.
    static func kind(ofPathIn path: String, home: String) -> AppFile.Kind {
        let relative = path.hasPrefix(home + "/") ? String(path.dropFirst(home.count + 1)).lowercased() : path.lowercased()
        let folders: [(String, AppFile.Kind)] = [
            ("library/preferences/", .preferences), ("library/caches/", .caches), ("library/logs/", .logs),
            ("library/launchagents/", .launchAgent), ("library/containers/", .container),
            ("library/group containers/", .groupContainer), ("library/saved application state/", .savedState),
            ("library/httpstorages/", .webData), ("library/webkit/", .webData), ("library/cookies/", .webData),
            ("library/application scripts/", .scripts),
        ]
        return folders.first { relative.hasPrefix($0.0) }?.1 ?? .supportFiles
    }

    /// Matches named after the app belong to it. Looser ones are shared when another
    /// installed app could explain them: one from the same vendor, or one with the same name.
    /// What a cask lists counts as shared when it's named after another installed app.
    private func isShared(_ path: String, reason: AppFile.Reason, app: AppBundleInfo) -> Bool {
        switch reason {
        case .bundle, .bundleID, .helperID, .bundleIDPrefix, .rule, .launchdJob:
            return false
        case .homebrew:
            let name = Paths.lastComponent(path)
            let stem = name.contains(".") && !name.hasPrefix(".") ? String(name[..<(name.lastIndex(of: ".") ?? name.endIndex)]) : name
            return otherApps.contains { other in
                other.bundleID != app.bundleID
                    && ([other.bundleID] + other.names).contains {
                        $0.caseInsensitiveCompare(name) == .orderedSame || $0.caseInsensitiveCompare(stem) == .orderedSame
                    }
            }
        case .appGroup(let group):
            guard !group.localizedCaseInsensitiveContains(app.bundleID) else { return false }
            let vendor = app.bundleID.split(separator: ".").prefix(2).joined(separator: ".")
            return otherApps.contains { $0.bundleID != app.bundleID && $0.bundleID.hasPrefix(vendor + ".") }
        case .name:
            let name = Paths.lastComponent(path)
            return otherApps.contains { other in
                other.bundleID != app.bundleID && other.names.contains { $0.localizedCaseInsensitiveCompare(name) == .orderedSame }
            }
        }
    }

    /// What kind of file a rule's category describes.
    static func kind(ofCategory category: String) -> AppFile.Kind {
        if category.hasPrefix("caches") || category.hasSuffix("caches") { return .caches }
        if category.hasPrefix("logs") { return .logs }
        if category.hasPrefix("temporary") { return .temporary }
        return .supportFiles
    }

    /// Usable inside a path pattern: one component, without wildcard characters.
    static func isToken(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.contains { "/*?[]".contains($0) }
    }

    /// Specific enough that a folder with this name likely belongs to the app.
    static func isDistinctive(_ name: String) -> Bool {
        let generic: Set<String> = ["data", "cache", "caches", "logs", "support", "updates", "updater", "helper",
                                    "library", "settings", "temp", "plugins", "google", "microsoft", "adobe", "apple"]
        return name.count >= 4 && isToken(name) && !generic.contains(name.lowercased())
    }
}

extension AppFile {
    /// Measures the files, several at a time. A measurement says when macOS kept Raker out.
    /// Blocks; call it off the main thread.
    public static func measure(_ files: [AppFile]) -> [String: PathMeasurement] {
        let results = Mutex([String: PathMeasurement]())
        DispatchQueue.concurrentPerform(iterations: files.count) { index in
            let path = files[index].path
            if let measurement = PathMeasurer.measure(path, workerCount: 2) {
                results.withLock { $0[path] = measurement }
            }
        }
        return results.withLock { $0 }
    }

    /// The file as a finding, ready to stage. It always goes to the Trash, and only while
    /// the app isn't running. Data the app manages says so, so staging it asks first.
    /// - Parameter alsoQuitting: Bundle IDs of other apps that must quit first too, such as the
    ///   ones the app's Homebrew cask quits before uninstalling it.
    public func finding(for app: AppBundleInfo, size: SizeEstimate?, alsoQuitting: [String] = []) -> Finding? {
        guard let status = try? FileStatus.of(path), !status.isSymlink, let launchWitness else { return nil }
        var quit = [app.bundleID]
        for bundleID in alsoQuitting where !quit.contains(where: { $0.caseInsensitiveCompare(bundleID) == .orderedSame }) {
            quit.append(bundleID)
        }
        return Finding(
            id: "apps:\(path)",
            subject: .file(FileRef(path: path, identity: status.identity)),
            category: CategoryID(rawValue: "apps.\(kind.rawValue)"),
            safety: .review,
            size: size ?? SizeEstimate(logical: status.size, allocated: status.allocatedSize, reclaimable: nil),
            evidence: [.owner(name: app.name, bundleID: app.bundleID)] + caskEvidence + launchWitness,
            explanation: managedBy?.findingExplanation ?? kind.explanation(appName: app.name),
            constraints: quit.map { .requiresQuit(bundleID: $0) } + (managedBy.map { [$0.constraint] } ?? [])
        )
    }

    /// For a launchd property list, the label and program it names now, as the witness cleaning
    /// checks right before it goes (`LaunchItem.witness`); none for anything else. Nil for a property
    /// list that can't be read as one: what it names can't be checked again, so it can't be staged.
    var launchWitness: [Evidence]? {
        guard kind == .launchAgent || kind == .launchDaemon else { return [] }
        guard let job = LaunchItemFinder.readPropertyList(at: path).data.flatMap(LaunchItemFinder.job(from:)) else { return nil }
        return [.custom(kind: LaunchItem.witnessEvidence, values: [job.label ?? "", job.program ?? ""])]
    }

    /// The evidence a Homebrew cask that lists the file gives (`Evidence.custom`, kind
    /// `homebrew.cask`, with the cask's token), for the inspector.
    var caskEvidence: [Evidence] {
        cask.map { [.custom(kind: AppFile.homebrewEvidenceKind, values: [$0])] } ?? []
    }

    /// The kind of evidence a Homebrew cask that lists a file gives.
    public static let homebrewEvidenceKind = "homebrew.cask"
}

extension AppFile.Kind {
    public func explanation(appName name: String) -> String {
        switch self {
        case .application: "The \(name) app itself."
        case .supportFiles: "Files \(name) keeps to work, such as its data and downloads."
        case .caches: "Data \(name) keeps to work faster."
        case .preferences: "\(name)'s settings."
        case .container: "\(name)'s sandbox: its documents, settings and caches."
        case .groupContainer: "Data \(name) shares with its helpers, extensions or other apps."
        case .savedState: "The windows \(name) reopens when it starts."
        case .webData: "Cookies and website data from \(name)."
        case .logs: "\(name)'s logs."
        case .launchAgent: "Starts part of \(name) in the background, such as an updater."
        case .launchDaemon: "Runs part of \(name) for the whole Mac, usually as root, such as a helper that changes settings."
        case .privilegedHelper: "A helper tool \(name) installed to do what needs root."
        case .scripts: "Scripts \(name) is allowed to run."
        case .temporary: "\(name)'s temporary files."
        }
    }
}

// MARK: - Package receipts

/// What macOS records about a package an installer put on the Mac: which files it installed, its
/// version, where and when. Forgetting one (`pkgutil --forget`, through root operations) only drops
/// that record; the files it installed stay unless they're removed too.
public struct PackageReceipt: Sendable, Hashable, Identifiable {
    /// Why Raker thinks the receipt is the app's.
    public enum Evidence: Sendable, Hashable {
        /// The receipt lists the app among the files it installed.
        case installedApp
        /// The app's Homebrew cask forgets it when it uninstalls (`pkgutil` in its `uninstall` stanza).
        case homebrew(cask: String)
        /// Its ID starts with the app's bundle ID: likely, not certain.
        case bundleIDPrefix
    }

    /// The package's ID, such as com.example.app.pkg.
    public var id: String
    public var version: String?
    public var installedAt: Date?
    public var evidence: Evidence

    public init(id: String, version: String?, installedAt: Date?, evidence: Evidence) {
        self.id = id
        self.version = version
        self.installedAt = installedAt
        self.evidence = evidence
    }

    /// Certain matches: the receipt lists the app, or its cask names it. Still never chosen for anyone.
    public var isCertain: Bool { evidence != .bundleIDPrefix }
}

/// Finds an app's package receipts with `pkgutil`, by absolute path and argument lists, reading only:
/// the receipts that list the app's bundle, the ones its Homebrew cask forgets, and those named after
/// it. Apple's are never listed.
public struct PackageReceipts: Sendable {
    static let pkgutil = "/usr/sbin/pkgutil"
    private let runner: any ProcessRunning

    public init(runner: any ProcessRunning = ProcessRunner()) {
        self.runner = runner
    }

    /// The app's receipts, certain ones first. Blocks; call it off the main thread.
    public func receipts(for app: AppBundleInfo, identity: AppIdentity, cask: HomebrewCask?) -> [PackageReceipt] {
        var found: [String: PackageReceipt] = [:]
        var order: [String] = []
        func add(_ id: String, _ evidence: PackageReceipt.Evidence, version: String? = nil, installedAt: Date? = nil) {
            guard Self.isPackageID(id), !id.lowercased().hasPrefix("com.apple.") else { return }
            if let existing = found[id], existing.isCertain || evidence == .bundleIDPrefix { return }
            if found[id] == nil { order.append(id) }
            found[id] = PackageReceipt(id: id, version: version ?? found[id]?.version, installedAt: installedAt ?? found[id]?.installedAt,
                                       evidence: evidence)
        }
        // The receipts that installed the app itself.
        if let output = run(["--file-info", app.path]) {
            for entry in Self.fileInfo(output) { add(entry.id, .installedApp, version: entry.version, installedAt: entry.installedAt) }
        }
        // The ones its cask forgets, and those named after it, from every receipt's ID.
        let patterns = (cask?.uninstall.pkgutil ?? []) + (cask?.zap.pkgutil ?? [])
        let prefixes = ([identity.bundleID] + identity.helperIDs).map { $0.lowercased() }.filter { $0.split(separator: ".").count >= 2 }
        if !patterns.isEmpty || !prefixes.isEmpty, let output = run(["--pkgs"]) {
            let ids = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            for id in ids {
                if let cask, patterns.contains(where: { Self.matches(id, pattern: $0) }) {
                    add(id, .homebrew(cask: cask.token))
                } else if prefixes.contains(where: { id.lowercased() == $0 || id.lowercased().hasPrefix($0 + ".") }) {
                    add(id, .bundleIDPrefix)
                }
            }
        }
        // What each says about itself, for the ones found without it.
        for id in order where found[id]?.version == nil {
            guard let output = run(["--pkg-info-plist", id]),
                  let info = (try? PropertyListSerialization.propertyList(from: Data(output.utf8), format: nil)) as? [String: Any]
            else { continue }
            found[id]?.version = info["pkg-version"] as? String
            found[id]?.installedAt = (info["install-time"] as? Int).map { Date(timeIntervalSince1970: TimeInterval($0)) }
        }
        let receipts = order.compactMap { found[$0] }
        return receipts.filter(\.isCertain) + receipts.filter { !$0.isCertain }
    }

    private func run(_ arguments: [String]) -> String? {
        guard let output = try? runner.run(ProcessRunner.Command(Self.pkgutil, arguments, timeout: .seconds(30))), output.succeeded
        else { return nil }
        return output.text
    }

    /// The receipts `pkgutil --file-info` lists for a path: each `pkgid:` with the `pkg-version:` and
    /// `install-time:` lines after it.
    static func fileInfo(_ text: String) -> [(id: String, version: String?, installedAt: Date?)] {
        var entries: [(id: String, version: String?, installedAt: Date?)] = []
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("pkgid: ") {
                entries.append((String(trimmed.dropFirst("pkgid: ".count)), nil, nil))
            } else if trimmed.hasPrefix("pkg-version: "), !entries.isEmpty {
                entries[entries.count - 1].version = String(trimmed.dropFirst("pkg-version: ".count))
            } else if trimmed.hasPrefix("install-time: "), !entries.isEmpty,
                      let seconds = TimeInterval(trimmed.dropFirst("install-time: ".count)) {
                entries[entries.count - 1].installedAt = Date(timeIntervalSince1970: seconds)
            }
        }
        return entries
    }

    /// Whether a package ID is all of what a cask's `pkgutil` pattern matches, as a regular expression.
    static func matches(_ id: String, pattern: String) -> Bool {
        guard let expression = try? NSRegularExpression(pattern: "^(?:" + pattern + ")$") else { return false }
        return expression.firstMatch(in: id, range: NSRange(id.startIndex..., in: id)) != nil
    }

    /// A package ID pkgutil can be asked about: letters, digits, dots, hyphens, underscores and plus
    /// signs, with a dot, starting with a letter or digit, never `..`.
    static func isPackageID(_ id: String) -> Bool {
        guard let first = id.unicodeScalars.first, id.utf8.count <= 255, id.contains("."), !id.contains("..") else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-+")
        return CharacterSet.alphanumerics.contains(first) && first.isASCII && id.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}
