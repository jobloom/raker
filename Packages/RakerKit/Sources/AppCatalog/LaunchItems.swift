import Darwin
import FileSystemKit
import Foundation
import RakerFoundation
import RakerModel
import Security

// Startup and background items: the jobs launchd starts at login, at startup or when something asks
// for them. Each comes from a property list: the person's own in ~/Library/LaunchAgents, run in their
// session; agents for every user in /Library/LaunchAgents, run in each person's session; daemons in
// /Library/LaunchDaemons, run for the whole Mac; and jobs apps registered with ServiceManagement
// (`SMAppService`), whose property list stays inside the app and which System Settings › General ›
// Login Items turns on and off. macOS's own, in /System, are left out.
//
// Listing only reads: the property lists, `launchctl print` of the person's session and of the system
// domain, and each program's code signature. Nothing is ever chosen for anyone. Removing an item moves
// its property list to the Trash through the Tray, the person's own as the person, the others through
// root operations; stopping one is `launchctl bootout`, asked first, and only for the job launchd
// loaded from the property list the person saw.

/// A job launchd starts, where it comes from, and what launchd and the disk say about it.
public struct LaunchItem: Sendable, Hashable, Identifiable {
    /// Where the job comes from, which says who may remove it and how.
    public enum Place: String, Sendable, Hashable, CaseIterable, Codable {
        /// ~/Library/LaunchAgents: the person's own agents, run in their session. Theirs to stop and remove.
        case userAgents
        /// /Library/LaunchAgents: agents for every user, run in each person's session. Root's folder.
        case allUsersAgents
        /// /Library/LaunchDaemons: daemons, run for the whole Mac, usually as root. Root's folder.
        case daemons
        /// Registered by an app with ServiceManagement: System Settings › Login Items manages it.
        case registeredByApps
        /// Loaded from a property list anywhere else, such as one given to `launchctl bootstrap`.
        case elsewhere
    }

    /// What launchd says about the job now.
    public enum State: Sendable, Hashable {
        /// Loaded from this property list, and a process runs it now.
        case running(pid: Int32)
        /// Loaded from this property list, waiting to be started.
        case loaded
        /// Not loaded: it starts at the next login or restart, unless it's switched off.
        case notLoaded
        /// A job with this label is loaded, but from another property list.
        case loadedFromElsewhere(String)
        /// launchctl didn't say.
        case unknown

        /// Whether launchd has the job from this property list now, so stopping it means something.
        public var isLoaded: Bool {
            switch self {
            case .running, .loaded: true
            case .notLoaded, .loadedFromElsewhere, .unknown: false
            }
        }
    }

    /// Whether what the job runs is there.
    public enum ProgramState: Sendable, Hashable {
        case present
        /// It names a program that isn't there: launchd can't start it.
        case missing
        /// It names none Raker can tell, such as a program found through PATH.
        case unknown
    }

    /// Who signed what the job runs, as its code signature says, read on this Mac without the network.
    public enum Signature: Sendable, Hashable {
        /// Part of macOS, signed by Apple.
        case apple
        /// Signed with a certificate Apple issued to a developer, with their team's ID.
        case developer(team: String)
        /// Signed, but with a certificate Apple didn't issue, such as one made on this Mac.
        case otherCertificate
        /// Signed without a certificate (ad hoc).
        case adHoc
        case unsigned
        /// Its signature doesn't match what it signs: it was changed after it was signed.
        case invalid
        /// Not checked: there's no program to check, or it couldn't be read.
        case notChecked
    }

    /// The app the job belongs to.
    public struct Owner: Sendable, Hashable {
        public enum Evidence: String, Sendable, Hashable {
            /// Its property list names the app (`AssociatedBundleIdentifiers`), as System Settings shows it.
            case declared
            /// What it runs is inside the app.
            case programInsideApp
            /// An app registered it with ServiceManagement.
            case registered
            /// Its label starts with the app's bundle ID: likely, not certain.
            case label
        }

        public var name: String
        public var bundleID: String?
        /// Where the app is, when it's installed.
        public var appPath: String?
        public var evidence: Evidence

        public init(name: String, bundleID: String?, appPath: String?, evidence: Evidence) {
            self.name = name
            self.bundleID = bundleID
            self.appPath = appPath
            self.evidence = evidence
        }

        public var isInstalled: Bool { appPath != nil }
    }

    /// Why a property list couldn't be read as a job.
    public enum Problem: String, Sendable, Hashable {
        /// macOS kept Raker from reading it, or it isn't a property list.
        case unreadable
        /// It's a link, which launchd doesn't load from these folders; Raker leaves it alone.
        case link
        /// It gives no label, so launchd never loads it.
        case noLabel
        /// launchd has the job loaded, but its property list isn't there any more: it stops at the
        /// next login or restart.
        case propertyListGone
    }

    public let id: String
    public let place: Place
    /// The property list, where there is one on disk.
    public let path: String?
    /// The property list's device, inode, size and date, for staging it.
    public let identity: FileIdentity?
    public let label: String?
    /// What it runs, as an absolute path, when Raker can tell.
    public let program: String?
    public let programState: ProgramState
    /// launchd starts it when it's loaded: at login for an agent, at startup for a daemon.
    public let runsAtLoad: Bool
    /// launchd starts it again whenever it stops.
    public let keepsAlive: Bool
    /// Switched off: launchd's switch for it says disabled, as Login Items or `launchctl disable`
    /// leaves it, or its property list says Disabled and no switch overrides that.
    public let isDisabled: Bool
    public let state: State
    public let owner: Owner?
    public let signature: Signature
    public let problem: Problem?

    public init(id: String, place: Place, path: String?, identity: FileIdentity?, label: String?, program: String?,
                programState: ProgramState, runsAtLoad: Bool, keepsAlive: Bool, isDisabled: Bool, state: State,
                owner: Owner?, signature: Signature, problem: Problem?) {
        self.id = id
        self.place = place
        self.path = path
        self.identity = identity
        self.label = label
        self.program = program
        self.programState = programState
        self.runsAtLoad = runsAtLoad
        self.keepsAlive = keepsAlive
        self.isDisabled = isDisabled
        self.state = state
        self.owner = owner
        self.signature = signature
        self.problem = problem
    }

    /// Apple's own, which macOS manages: listed, never stopped or removed.
    public var isApple: Bool {
        label.map { $0.lowercased().hasPrefix("com.apple.") } ?? false
            || path.map { Paths.lastComponent($0).lowercased().hasPrefix("com.apple.") } ?? false
    }

    /// Removing it takes an administrator: its property list is in a folder root owns.
    public var needsAdministrator: Bool { place == .allUsersAgents || place == .daemons }

    /// Whether its property list can go in the Tray: a file of its own in one of the three folders
    /// that reads as a property list, so what it names can be checked again right before it goes; not
    /// Apple's. Never chosen for anyone; staging is the person's choice.
    public var canStage: Bool {
        switch place {
        case .userAgents, .allUsersAgents, .daemons:
            path != nil && identity != nil && problem != .link && problem != .propertyListGone && problem != .unreadable
                && !isApple
        case .registeredByApps, .elsewhere:
            false
        }
    }

    /// Whether it can be stopped now from Raker: loaded from this property list in a place Raker
    /// stops jobs in, with a label, not Apple's.
    public var canStop: Bool {
        guard label != nil, !isApple, state.isLoaded || problem == .propertyListGone else { return false }
        switch place {
        case .userAgents, .allUsersAgents, .daemons: return path != nil
        case .registeredByApps, .elsewhere: return false
        }
    }

    /// The name lists show: the owning app with the label, else the label, else the file's name.
    public var title: String {
        label ?? path.map { Paths.lastComponent($0) } ?? id
    }
}

// MARK: - Finding them

/// Reads every program's code signature; tests use a fake.
public protocol CodeSignatureReading: Sendable {
    func signature(of path: String) -> LaunchItem.Signature
}

/// What the code signature of a program says, from Security's static code checks, offline: the
/// signature's own seal is checked against the program, not every resource of the app it's in.
public struct CodeSignatures: CodeSignatureReading {
    public init() {}

    public func signature(of path: String) -> LaunchItem.Signature {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code else {
            return .notChecked
        }
        let flags = SecCSFlags(rawValue: kSecCSDoNotValidateResources)
        let validity = SecStaticCodeCheckValidityWithErrors(code, flags, nil, nil)
        if validity == errSecCSUnsigned { return .unsigned }
        guard validity == errSecSuccess else { return .invalid }
        if Self.satisfies(code, "anchor apple", flags: flags) { return .apple }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let signing = information as? [String: Any]
        else { return .notChecked }
        let signatureFlags = (signing[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        if signatureFlags & SecCodeSignatureFlags.adhoc.rawValue != 0 { return .adHoc }
        if Self.satisfies(code, "anchor apple generic", flags: flags),
           let team = signing[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty {
            return .developer(team: team)
        }
        return .otherCertificate
    }

    private static func satisfies(_ code: SecStaticCode, _ text: String, flags: SecCSFlags) -> Bool {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else {
            return false
        }
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }
}

/// The startup and background items on this Mac, and what launchd said about them.
public struct LaunchItemsReport: Sendable, Hashable {
    public var items: [LaunchItem]
    /// launchctl answered for the person's session, and for the system domain; without an answer
    /// each item there is listed with its state unknown.
    public var sessionAnswered: Bool
    public var systemAnswered: Bool
    /// The folders that couldn't be read.
    public var unreadableFolders: [String]

    public init(items: [LaunchItem], sessionAnswered: Bool, systemAnswered: Bool, unreadableFolders: [String]) {
        self.items = items
        self.sessionAnswered = sessionAnswered
        self.systemAnswered = systemAnswered
        self.unreadableFolders = unreadableFolders
    }

    /// The items from one place, in the order listed.
    public func items(in place: LaunchItem.Place) -> [LaunchItem] {
        items.filter { $0.place == place }
    }
}

/// Finds the startup and background items: reads the three folders' property lists, asks launchctl
/// what's loaded in the person's session and in the system domain, and tells the app each belongs
/// to. It only reads, and runs `/bin/launchctl print` through the process runner, with argument lists.
public struct LaunchItemFinder: Sendable {
    /// Where the property lists are; tests give folders of their own.
    public struct Folders: Sendable, Hashable {
        public var userAgents: String
        public var allUsersAgents: String
        public var daemons: String

        public init(userAgents: String, allUsersAgents: String, daemons: String) {
            self.userAgents = userAgents
            self.allUsersAgents = allUsersAgents
            self.daemons = daemons
        }

        public static func standard(home: String) -> Folders {
            Folders(userAgents: Paths.join(home, "Library/LaunchAgents"), allUsersAgents: "/Library/LaunchAgents",
                    daemons: "/Library/LaunchDaemons")
        }

        func folder(for place: LaunchItem.Place) -> String? {
            switch place {
            case .userAgents: userAgents
            case .allUsersAgents: allUsersAgents
            case .daemons: daemons
            case .registeredByApps, .elsewhere: nil
            }
        }
    }

    /// The largest property list read.
    static let largestPropertyList = 1 << 20

    private let folders: Folders
    private let runner: any ProcessRunning
    private let userID: uid_t
    private let apps: [AppBundleInfo]
    private let signatures: any CodeSignatureReading

    /// - Parameters:
    ///   - apps: The installed apps, to tell which each job belongs to.
    public init(folders: Folders = .standard(home: NSHomeDirectory()), runner: any ProcessRunning = ProcessRunner(),
                userID: uid_t = getuid(), apps: [AppBundleInfo] = [], signatures: any CodeSignatureReading = CodeSignatures()) {
        self.folders = folders
        self.runner = runner
        self.userID = userID
        self.apps = apps
        self.signatures = signatures
    }

    /// The person's session, as launchctl names it.
    var session: String { "gui/\(userID)" }

    /// Every item, the person's own agents first, then agents for every user, daemons, what apps
    /// registered and what's loaded from elsewhere; by label within each. Blocks; call it off the
    /// main thread.
    public func find() -> LaunchItemsReport {
        let sessionDomain = domain(session)
        let systemDomain = domain("system")
        var items: [LaunchItem] = []
        var unreadable: [String] = []
        var listedLabels: [String: Set<String>] = [session: [], "system": []]
        // The property lists listed, folded, so a job loaded from one that couldn't be read isn't listed twice.
        var listedPaths = Set<String>()

        for place in [LaunchItem.Place.userAgents, .allUsersAgents, .daemons] {
            guard let folder = folders.folder(for: place) else { continue }
            let names: [String]
            do {
                names = try FileManager.default.contentsOfDirectory(atPath: folder)
            } catch {
                // A folder that isn't there holds nothing; one that can't be read is named.
                if (error as NSError).code != NSFileReadNoSuchFileError { unreadable.append(folder) }
                continue
            }
            let domainName = place == .daemons ? "system" : session
            let listing = place == .daemons ? systemDomain : sessionDomain
            for name in names.sorted() where !name.hasPrefix(".") && name.lowercased().hasSuffix(".plist") {
                let item = readItem(at: Paths.join(folder, name), place: place, domain: domainName, listing: listing)
                if let label = item.label { listedLabels[domainName, default: []].insert(label) }
                if let path = item.path { listedPaths.insert(Self.folded(path)) }
                items.append(item)
            }
        }

        // What's loaded without a property list in those folders: what apps registered, jobs whose
        // property list is gone, and jobs loaded from elsewhere. macOS's own are left out.
        for (domainName, listing) in [(session, sessionDomain), ("system", systemDomain)] {
            guard let services = listing?.services else { continue }
            for (label, listed) in services.sorted(by: { $0.key < $1.key })
                where !(listedLabels[domainName]?.contains(label) ?? false) && !Self.isMacOSLabel(label) {
                guard let item = loadedItem(label, listed: listed, domain: domainName, listing: listing),
                      !(item.path.map { listedPaths.contains(Self.folded($0)) } ?? false)
                else { continue }
                items.append(item)
            }
        }
        let order = Dictionary(uniqueKeysWithValues: LaunchItem.Place.allCases.enumerated().map { ($1, $0) })
        items.sort { lhs, rhs in
            if lhs.place != rhs.place { return order[lhs.place, default: 0] < order[rhs.place, default: 0] }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
        return LaunchItemsReport(items: items, sessionAnswered: sessionDomain != nil, systemAnswered: systemDomain != nil,
                                 unreadableFolders: unreadable)
    }

    /// Labels that are macOS's or that launchd makes up for running apps, never startup items.
    static func isMacOSLabel(_ label: String) -> Bool {
        let folded = label.lowercased()
        return folded.hasPrefix("com.apple.") || folded.hasPrefix("application.")
    }

    // MARK: Property lists

    /// What a property list says, as launchd would read it.
    struct Job: Sendable, Hashable {
        var label: String?
        var program: String?
        var runsAtLoad = false
        var keepsAlive = false
        var disabled = false
        var associatedBundleIDs: [String] = []
    }

    /// A job from a property list's contents; nil when they aren't a property list.
    static func job(from data: Data) -> Job? {
        guard let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else {
            return nil
        }
        var job = Job()
        if let label = plist["Label"] as? String, Launchd.isLabel(label) { job.label = label }
        let arguments = plist["ProgramArguments"] as? [Any]
        let program = (plist["Program"] as? String) ?? (arguments?.first as? String)
        if let program, program.hasPrefix("/") { job.program = program }
        job.runsAtLoad = plist["RunAtLoad"] as? Bool ?? false
        // KeepAlive is true, or conditions under which launchd restarts it.
        if let keepAlive = plist["KeepAlive"] as? Bool { job.keepsAlive = keepAlive } else { job.keepsAlive = plist["KeepAlive"] is [String: Any] }
        job.disabled = plist["Disabled"] as? Bool ?? false
        if let one = plist["AssociatedBundleIdentifiers"] as? String {
            job.associatedBundleIDs = [one]
        } else {
            job.associatedBundleIDs = (plist["AssociatedBundleIdentifiers"] as? [Any])?.compactMap { $0 as? String } ?? []
        }
        return job
    }

    /// Reads a property list without following a link: a regular file of at most 1 MB.
    static func readPropertyList(at path: String) -> (status: FileStatus?, data: Data?) {
        guard let status = try? FileStatus.of(path) else { return (nil, nil) }
        guard !status.isSymlink, !status.isDirectory, status.size <= UInt64(largestPropertyList) else { return (status, nil) }
        let file = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return (status, nil) }
        defer { close(file) }
        var opened = stat()
        guard fstat(file, &opened) == 0, opened.st_ino == status.inode, opened.st_mode & S_IFMT == S_IFREG else { return (status, nil) }
        var data = Data(count: Int(opened.st_size))
        let count = data.withUnsafeMutableBytes { buffer in buffer.baseAddress.map { pread(file, $0, buffer.count, 0) } ?? 0 }
        return (status, count == data.count ? data : nil)
    }

    private func readItem(at path: String, place: LaunchItem.Place, domain: String, listing: DomainListing?) -> LaunchItem {
        let (status, data) = Self.readPropertyList(at: path)
        let job = data.flatMap(Self.job(from:))
        let problem: LaunchItem.Problem? = if status?.isSymlink == true { .link } else if job == nil { .unreadable }
            else if job?.label == nil { .noLabel } else { nil }
        let label = job?.label
        // Without a label launchd never loads it; without its contents Raker can't tell.
        let state = label.map { state(of: $0, plist: path, domain: domain, listing: listing) }
            ?? (problem == .noLabel ? .notLoaded : .unknown)
        let program = job?.program
        let programState = Self.programState(program)
        let switched = label.flatMap { listing?.disabled[$0] }
        return LaunchItem(
            id: path, place: place, path: path, identity: status?.identity, label: label, program: program,
            programState: programState, runsAtLoad: job?.runsAtLoad ?? false, keepsAlive: job?.keepsAlive ?? false,
            isDisabled: switched ?? job?.disabled ?? false, state: state,
            owner: owner(declared: job?.associatedBundleIDs ?? [], program: program, label: label),
            signature: programState == .present ? signatures.signature(of: program!) : .notChecked, problem: problem)
    }

    // MARK: What's loaded

    /// A domain's services and switches, as `launchctl print <domain>` lists them.
    struct DomainListing: Sendable {
        var services: [String: Launchd.Listed]
        var disabled: [String: Bool]
    }

    private func domain(_ name: String) -> DomainListing? {
        let command = ProcessRunner.Command(Launchd.launchctl, ["print", name], timeout: .seconds(15))
        guard let output = try? runner.run(command), output.succeeded,
              let services = Launchd.services(fromDomainPrint: output.text)
        else { return nil }
        return DomainListing(services: services, disabled: Launchd.disabled(fromDomainPrint: output.text))
    }

    private func service(_ label: String, in domain: String) -> Launchd.Service? {
        let command = ProcessRunner.Command(Launchd.launchctl, ["print", "\(domain)/\(label)"], timeout: .seconds(10))
        guard let output = try? runner.run(command), output.succeeded else { return nil }
        let service = Launchd.service(fromPrint: output.text)
        return service.fields.isEmpty ? nil : service
    }

    /// What launchd has of the job from this property list.
    private func state(of label: String, plist: String, domain: String, listing: DomainListing?) -> LaunchItem.State {
        guard let listing else { return .unknown }
        guard let listed = listing.services[label] else { return .notLoaded }
        guard let service = service(label, in: domain) else { return .unknown }
        guard let loadedFrom = service.path else { return .loadedFromElsewhere(service.fields["path"] ?? "an app") }
        guard Launchd.isSameJobFile(loadedFrom, plist) else { return .loadedFromElsewhere(loadedFrom) }
        return (listed.pid ?? service.pid).map { .running(pid: $0) } ?? .loaded
    }

    /// Two spellings of one property list: the same path, case and normalization aside.
    static func isSameFile(_ lhs: String, _ rhs: String) -> Bool {
        folded(lhs) == folded(rhs)
    }

    static func folded(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// A job launchd has loaded that no property list in the folders gave: one an app registered, one
    /// whose property list is gone, or one loaded from elsewhere; nil for macOS's own.
    private func loadedItem(_ label: String, listed: Launchd.Listed, domain: String, listing: DomainListing?) -> LaunchItem? {
        guard let service = service(label, in: domain) else { return nil }
        let state: LaunchItem.State = listed.pid.map { .running(pid: $0) } ?? .loaded
        let switched = listing?.disabled[label] ?? false
        if service.isManagedByServiceManagement {
            let owner = service.parentBundleID.map { bundleID in
                app(bundleID: bundleID).map { LaunchItem.Owner(name: $0.name, bundleID: bundleID, appPath: $0.path, evidence: .registered) }
                    ?? LaunchItem.Owner(name: bundleID, bundleID: bundleID, appPath: nil, evidence: .registered)
            }
            let program = service.program
            let programState = Self.programState(program)
            return LaunchItem(
                id: "launchd:\(domain)/\(label)", place: .registeredByApps, path: nil, identity: nil, label: label,
                program: program, programState: programState, runsAtLoad: false, keepsAlive: false, isDisabled: switched,
                state: state, owner: owner ?? self.owner(declared: [], program: program, label: label),
                signature: programState == .present ? signatures.signature(of: program!) : .notChecked, problem: nil)
        }
        guard let path = service.path, !Self.isMacOSPath(path) else { return nil }
        // Loaded from one of the folders, but the file is gone: it runs until it's stopped or the Mac
        // restarts, and launchd says where it was.
        let gone: LaunchItem.Place? = [LaunchItem.Place.userAgents, .allUsersAgents, .daemons].first { place in
            guard let folder = folders.folder(for: place), (place == .daemons) == (domain == "system") else { return false }
            return Self.isSameFile((path as NSString).deletingLastPathComponent, folder)
        }
        let program = service.program
        let programState = Self.programState(program)
        return LaunchItem(
            id: "launchd:\(domain)/\(label)", place: gone ?? .elsewhere, path: path, identity: nil, label: label,
            program: program, programState: programState, runsAtLoad: false, keepsAlive: false, isDisabled: switched,
            state: state, owner: owner(declared: [], program: program, label: label),
            signature: programState == .present ? signatures.signature(of: program!) : .notChecked,
            problem: gone != nil && !FileManager.default.fileExists(atPath: path) ? .propertyListGone : nil)
    }

    /// macOS's own places: what's loaded from there is part of macOS.
    static func isMacOSPath(_ path: String) -> Bool {
        let folded = path.lowercased()
        return ["/system/", "/usr/", "/bin/", "/sbin/", "/library/apple/"].contains { folded.hasPrefix($0) }
    }

    // MARK: Programs and owners

    static func programState(_ program: String?) -> LaunchItem.ProgramState {
        guard let program else { return .unknown }
        var info = stat()
        if lstat(program, &info) == 0 { return .present }
        return errno == ENOENT || errno == ENOTDIR ? .missing : .unknown
    }

    private func app(bundleID: String) -> AppBundleInfo? {
        apps.first { $0.bundleID.caseInsensitiveCompare(bundleID) == .orderedSame }
    }

    /// The app a job belongs to: the one its property list names, the one its program is in, or, less
    /// surely, the one whose bundle ID its label starts with.
    func owner(declared: [String], program: String?, label: String?) -> LaunchItem.Owner? {
        for bundleID in declared where !bundleID.isEmpty {
            if let app = app(bundleID: bundleID) {
                return LaunchItem.Owner(name: app.name, bundleID: app.bundleID, appPath: app.path, evidence: .declared)
            }
        }
        if let program, let range = program.range(of: ".app/", options: .caseInsensitive) {
            let bundle = String(program[..<range.lowerBound]) + ".app"
            if let app = apps.first(where: { Self.isSameFile($0.path, bundle) }) ?? AppInventory.info(at: bundle) {
                return LaunchItem.Owner(name: app.name, bundleID: app.bundleID, appPath: app.path, evidence: .programInsideApp)
            }
            // The app it was in isn't there any more.
            return LaunchItem.Owner(name: String(Paths.lastComponent(bundle).dropLast(4)), bundleID: nil, appPath: nil,
                                    evidence: .programInsideApp)
        }
        if let first = declared.first(where: { !$0.isEmpty }) {
            return LaunchItem.Owner(name: first, bundleID: first, appPath: nil, evidence: .declared)
        }
        if let label {
            let folded = label.lowercased()
            let match = apps.filter { app in
                let id = app.bundleID.lowercased()
                return id.split(separator: ".").count >= 2 && (folded == id || folded.hasPrefix(id + "."))
            }.max { $0.bundleID.count < $1.bundleID.count }
            if let match { return LaunchItem.Owner(name: match.name, bundleID: match.bundleID, appPath: match.path, evidence: .label) }
        }
        return nil
    }
}

// MARK: - Staging and checking again

extension LaunchItem {
    /// The ID of the finding staging the property list at `path`.
    public static func findingID(_ path: String) -> String { "startupItems:" + path }

    /// The kind of evidence a launch item's finding records its witness in: the label and the program
    /// its property list named when it was listed (`ItemWitness.launchJob`).
    public static let witnessEvidence = ItemWitness.launchJob

    /// The cleanup's check of a staged property list right before it goes (L5): it still reads as a
    /// property list naming the label and the program the person saw. A file can be rewritten to start
    /// something else at the same size and date; this is what tells. One that can't be read now can't
    /// be told to hold, so it counts as changed.
    public static let witness = ItemWitness(kind: witnessEvidence) { finding in
        guard case .file(let ref) = finding.subject, let values = finding.witnessValues(witnessEvidence), values.count == 2 else {
            return .changed
        }
        do {
            guard try !FileStatus.of(ref.path).isSymlink else { return .changed }
        } catch let error as POSIXError {
            return error.code == .ENOENT ? .gone : .changed
        } catch {
            return .changed
        }
        guard let job = LaunchItemFinder.readPropertyList(at: ref.path).data.flatMap(LaunchItemFinder.job(from:)) else {
            return .changed
        }
        return [job.label ?? "", job.program ?? ""] == values ? .holds : .changed
    }

    /// The property list as a finding, ready to stage; nil when it can't be staged (`canStage`). It
    /// always goes to the Trash, and is never chosen for anyone.
    public func finding() -> Finding? {
        guard canStage, let path, let identity else { return nil }
        let size = (try? FileStatus.of(path)).map { SizeEstimate(logical: $0.size, allocated: $0.allocatedSize, reclaimable: nil) }
            ?? SizeEstimate(logical: identity.size, allocated: identity.size, reclaimable: nil)
        return Finding(
            id: Self.findingID(path),
            subject: .file(FileRef(path: path, identity: identity)),
            category: CategoryID(rawValue: "startup.\(place.rawValue)"),
            safety: .review,
            size: size,
            evidence: [.owner(name: owner.map { "\($0.name): \(title)" } ?? title, bundleID: owner?.bundleID),
                       .custom(kind: Self.witnessEvidence, values: [label ?? "", program ?? ""])],
            explanation: explanation,
            constraints: [],
            preselected: false)
    }

    /// What the item is, and what removing it does.
    public var explanation: String {
        let runs = program.map { " It runs \($0)." } ?? ""
        let when = runsAtLoad ? (place == .daemons ? " at startup" : " at login") : " when something asks for it"
        let again = keepsAlive ? ", and starts it again whenever it stops" : ""
        switch place {
        case .userAgents:
            return "A launch agent of yours: launchd starts it in your session\(when)\(again).\(runs) Removing it moves its "
                + "property list to the Trash and stops it; Put Back brings the file back, and it starts again at your next login."
        case .allUsersAgents:
            return "A launch agent for every user: launchd starts it in each person's session\(when)\(again).\(runs) Removing "
                + "it needs an administrator's password: its property list goes to your Trash and it stops in your session; "
                + "other people's sessions keep it until they log out."
        case .daemons:
            return "A launch daemon: launchd runs it for the whole Mac\(when)\(again), usually as root.\(runs) Removing it "
                + "needs an administrator's password: its property list goes to your Trash and launchd stops it."
        case .registeredByApps:
            return "\(owner?.name ?? "An app") registered it with macOS.\(runs) It's turned on and off in System Settings › "
                + "General › Login Items, and goes when the app does."
        case .elsewhere:
            return "launchd loaded it from \(path ?? "a property list elsewhere").\(runs) Raker leaves it as it is."
        }
    }
}
