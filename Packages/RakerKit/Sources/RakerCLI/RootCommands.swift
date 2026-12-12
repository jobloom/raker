import ArgumentParser
import CleanEngine
import FileSystemKit
import Foundation
import Persistence
import RakerFoundation
import RakerModel
import RuleEngine
import SafetyPolicy

/// `raker root`: the few jobs only root can do, run with sudo instead of through a resident helper
/// (`RootOperations`). Every command acts only inside its own fixed list of places, checks each item
/// again right before acting, moves what it removes to your Trash, and records each result in
/// Raker's history. `--dry-run` changes nothing, and works without sudo from what you can read.
struct RootCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "root",
        abstract: "Do the few jobs only root can, with sudo: system caches and logs, an app's daemons, agents and helper, receipts, DNS, Spotlight.",
        discussion: """
        Each command acts only inside its own fixed list of places, and never on /System, /usr (but \
        /usr/local), /bin, /sbin, /private/var/db, /Library/Apple or anything System Integrity \
        Protection keeps, however a path is spelled. Every item is checked again right before \
        anything is done to it, removed items go to your Trash (`sudo raker root restore` puts them \
        back), and every result is recorded in Raker's history. With --dry-run nothing is changed, \
        and sudo isn't needed.
        """,
        subcommands: [
            RootMeasure.self, RootRemoveCaches.self, RootRemoveComponents.self, RootRemove.self,
            RootForgetReceipt.self, RootBootout.self, RootFlushDNS.self, RootReindexSpotlight.self,
            RootRestore.self, RootHistory.self,
        ]
    )
}

/// What every root command takes.
struct RootOptions: ParsableArguments {
    @Flag(help: "Show what would happen, and change nothing. Works without sudo, from what you can read.")
    var dryRun = false

    @Flag(help: "Don't ask for confirmation.")
    var yes = false

    @Option(help: ArgumentHelp(
        "Whose Trash and history to use, by user ID, when not run with sudo. Raker's app passes it.", valueName: "uid"))
    var user: UInt32?
}

// MARK: - measure

struct RootMeasure: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "measure",
        abstract: "Show the size of folders only root can read. Nothing is changed or recorded.",
        discussion: """
        Measures folders in the system Library, /private/var and /private/tmp, other accounts' folders, \
        Applications, /opt, /usr/local, /cores, the Data volume's .Spotlight-V100, .fseventsd and \
        .DocumentRevisions-V100, and other disks, staying on each folder's disk and never following a \
        link. A folder that holds what root operations never touch, such as /Library (Apple's /Library/Apple) \
        or /private/var (its db), isn't measured whole: measure the folders inside it. Without sudo, it \
        measures what you can read, and says how many folders it couldn't.
        """
    )

    @Argument(help: "The folders to measure.")
    var paths: [String]

    @Flag(help: "Print JSON instead of text.")
    var json = false

    @Option(help: ArgumentHelp("Whose account this is for, by user ID, when not run with sudo.", valueName: "uid"))
    var user: UInt32?

    func run() throws {
        let context = try RootContext.make(user: user, acting: false)
        let results = context.operations.measure(paths.map(RootText.absolute))
        if json {
            try Output.printJSON(results.map(RootMeasurementJSON.init))
            return
        }
        for result in results {
            if let refusal = result.refusal {
                print("\(result.path): not measured, \(RootText.describe(refusal))")
                continue
            }
            let size = result.size ?? SizeEstimate(logical: 0, allocated: 0, reclaimable: 0)
            var detail = Receipts.items(result.items)
            if result.isPartial {
                detail += ", \(result.unreadFolders.formatted()) folder\(result.unreadFolders == 1 ? "" : "s") unread"
                    + (context.isRoot ? "" : " (sudo reads more)")
            }
            print(Output.row(result.path, size: size.allocated, detail: detail))
        }
    }
}

/// One measured folder, as `raker root measure --json` prints it.
struct RootMeasurementJSON: Encodable {
    let path: String
    let allocatedBytes: UInt64?
    let logicalBytes: UInt64?
    let items: Int?
    /// Folders inside it couldn't be read, so the sizes are lower bounds.
    let partial: Bool?
    /// Why it wasn't measured.
    let refusal: String?

    init(_ measurement: RootOperations.Measurement) {
        path = measurement.path
        allocatedBytes = measurement.size?.allocated
        logicalBytes = measurement.size?.logical
        items = measurement.refusal == nil ? measurement.items : nil
        partial = measurement.refusal == nil ? measurement.isPartial : nil
        refusal = measurement.refusal.map(RootText.describe)
    }
}

// MARK: - remove

/// The items a removal takes, and what the app passes along with them.
struct RootRemovalArguments: ParsableArguments {
    @Argument(help: "The items to move to your Trash. Without any, --dry-run lists what's there.")
    var items: [String] = []

    @Option(help: ArgumentHelp(
        "The cleanup in Raker's history whose waiting items these are; the app passes it.", valueName: "id"))
    var cleanup: String?

    @Option(name: .customLong("identity"), help: ArgumentHelp(
        "The device and inode each item must still have, in the items' order; the app passes them.",
        valueName: "device:inode"))
    var identities: [String] = []

    @Flag(help: """
        Once a launch daemon's or agent's property list is in your Trash, stop the job launchd loaded from \
        it (launchctl bootout), as the app does. Only a job loaded from that very file.
        """)
    var bootout = false

    @Option(name: .customLong("label"), help: ArgumentHelp(
        "The label each launch daemon's or agent's property list was shown with, in the items' order, - where none; the app passes them. One that no longer gives it stays, and only those jobs are stopped.",
        valueName: "label"))
    var labels: [String] = []
}

/// What `remove-caches`, `remove-components` and `remove` share.
enum RootRemoving {
    static func run(_ arguments: RootRemovalArguments, _ options: RootOptions, scopes: [SafetyPolicy.RootScope]) throws {
        let acting = !options.dryRun
        let context = try RootContext.make(user: options.user, acting: acting)
        let items = arguments.items.map(RootText.absolute)
        let cleanupID = try arguments.cleanup.map { text in
            guard let id = UUID(uuidString: text) else { throw ValidationError("--cleanup takes a cleanup's whole ID.") }
            return id
        }
        let identities = try parse(arguments.identities, count: items.count, required: cleanupID != nil)
        let labels = try parseLabels(arguments.labels, count: items.count)

        guard !items.isEmpty else {
            guard options.dryRun else {
                throw ValidationError("Name the items to move to your Trash, or add --dry-run to list what's there.")
            }
            let candidates = context.operations.candidates(in: scopes)
            let folders = scopes.flatMap(\.folders).joined(separator: ", ")
            guard !candidates.isEmpty else {
                print("Nothing in \(folders). Nothing was changed.")
                return
            }
            print("What's in \(folders), and what each would do (nothing was changed):")
            printChecked(candidates, context: context, dryRun: true)
            if !context.isRoot { print("Without sudo, items you can't read are checked only as far as you can read them.") }
            return
        }

        let checked = context.operations.check(items, scopes: scopes, expecting: identities)
        guard acting else {
            printChecked(checked, context: context, dryRun: true)
            print("Nothing was changed (dry run).")
            return
        }
        let ready = checked.filter(\.isReady)
        if cleanupID == nil {
            printChecked(checked, context: context, dryRun: true)
            guard !ready.isEmpty else {
                print("Nothing to move.")
                throw ExitCode.failure
            }
            let size = ByteCount(ready.reduce(UInt64(0)) { $0 &+ ($1.size?.allocated ?? 0) }).formatted
            guard try RootText.confirm("Move \(Receipts.items(ready.count)), \(size), to \(context.person.name)'s Trash?",
                                       yes: options.yes)
            else {
                print("Cancelled. Nothing was changed.")
                return
            }
        }
        let report = context.operations.remove(items, scopes: scopes, expecting: identities, handedOverBy: cleanupID,
                                               bootingOut: arguments.bootout, labels: labels)
        if let problem = report.problem, report.items.isEmpty {
            throw ValidationError(RootText.describe(problem))
        }
        for (removal, outcome) in report.items {
            print(RootText.line(for: removal, outcome: outcome, home: context.person.home))
            for (path, stop) in report.bootouts where path == removal.path {
                print("         \(RootText.describe(stop))")
            }
        }
        if let problem = report.problem { print(RootText.describe(problem)) }
        if let id = report.cleanupID, report.items.contains(where: { if case .movedToTrash = $0.outcome { true } else { false } }) {
            print("Recorded as cleanup \(id.uuidString.prefix(8)). `sudo raker root restore \(id.uuidString.prefix(8))` puts it back.")
        }
        let allMoved = report.problem == nil && report.items.allSatisfy { if case .movedToTrash = $0.outcome { true } else { false } }
        if !allMoved { throw ExitCode.failure }
    }

    /// The label shown for each item, "-" where none was; one per item when given at all.
    static func parseLabels(_ labels: [String], count: Int) throws -> [String?]? {
        guard !labels.isEmpty else { return nil }
        guard labels.count == count else {
            throw ValidationError("Give one --label per item, in the items' order, - where none (\(labels.count) for \(count)).")
        }
        return try labels.map { label in
            if label == "-" { return nil }
            guard Launchd.isLabel(label) else { throw ValidationError("“\(label)” isn't a launchd label.") }
            return label
        }
    }

    /// `device:inode` for each item; required, one per item, when the app hands over a cleanup.
    static func parse(_ identities: [String], count: Int, required: Bool) throws -> [ItemIdentity?]? {
        guard required || !identities.isEmpty else { return nil }
        guard identities.count == count else {
            throw ValidationError("Give one --identity per item, in the items' order (\(identities.count) for \(count)).")
        }
        return try identities.map { text in
            let parts = text.split(separator: ":")
            guard parts.count == 2, let device = Int32(parts[0]), let inode = UInt64(parts[1]) else {
                throw ValidationError("--identity takes device:inode, such as 16777231:4295012345.")
            }
            return ItemIdentity(device: device, inode: inode)
        }
    }

    static func printChecked(_ removals: [RootOperations.Removal], context: RootContext, dryRun: Bool) {
        for removal in removals {
            let path = RootText.abbreviated(removal.path, home: context.person.home)
            if let refusal = removal.refusal {
                print("  stays  \(path): \(RootText.describe(refusal))")
            } else {
                let size = removal.size.map { ByteCount($0.allocated).formatted } ?? "size unknown"
                print("  \(dryRun ? "would move" : "moves")  \(path) (\(size)) to your Trash")
            }
        }
    }
}

struct RootRemoveCaches: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "remove-caches",
        abstract: "Move items out of the system's caches and logs to your Trash.",
        discussion: """
        Takes any item in /Library/Caches, and files in /Library/Logs and /private/var/log: the \
        folders services write their logs into stay, and their files can go one by one. Nothing \
        System Integrity Protection keeps, nothing locked, nothing on another disk, and nothing you \
        excluded or locked in Raker. Without items, --dry-run lists what's in those folders and what \
        each would do. Each result is recorded as a cleanup in `raker history`.
        """
    )

    @OptionGroup var removal: RootRemovalArguments
    @OptionGroup var options: RootOptions

    func run() throws {
        try RootRemoving.run(removal, options, scopes: [.systemCaches])
    }
}

struct RootRemoveComponents: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "remove-components",
        abstract: "Move an app's launch daemon, launch agent for every user or privileged helper tool to your Trash.",
        discussion: """
        Takes a launch daemon's property list directly in /Library/LaunchDaemons, a launch agent's \
        directly in /Library/LaunchAgents, or a helper tool directly in /Library/PrivilegedHelperTools, \
        never Apple's (com.apple.…). A job launchd has loaded keeps running until it's booted out \
        (--bootout, or `raker root bootout`), or the Mac restarts. Without items, --dry-run lists what's \
        in those folders.
        """
    )

    @OptionGroup var removal: RootRemovalArguments
    @OptionGroup var options: RootOptions

    func run() throws {
        try RootRemoving.run(removal, options, scopes: [.launchDaemons, .launchAgents, .privilegedHelpers])
    }
}

struct RootRemove: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "remove",
        abstract: "Move items that remove-caches or remove-components would take to your Trash.",
        discussion: """
        Raker's app runs this, through macOS's administrator prompt, for the items in the Tray that \
        need an administrator, with --cleanup, --user and an --identity for each, so each result goes \
        in that cleanup's receipt.
        """
    )

    @OptionGroup var removal: RootRemovalArguments
    @OptionGroup var options: RootOptions

    func run() throws {
        try RootRemoving.run(removal, options, scopes: SafetyPolicy.RootScope.removal)
    }
}

// MARK: - Receipts, daemons, DNS, Spotlight

/// What the root actions share: dry run or confirmation, then the report.
enum RootActing {
    typealias Action = (RootOperations, _ dryRun: Bool) -> RootOperations.ActionReport

    static func run(_ options: RootOptions, question: String, _ action: @escaping Action) throws {
        try run(options, question: question, [action])
    }

    /// Several actions under one question, such as forgetting a few receipts: each is looked at first,
    /// changing nothing; only those that would run are asked about and then run, in order, stopping at
    /// the first the journal couldn't record.
    static func run(_ options: RootOptions, question: String, _ actions: [Action]) throws {
        let context = try RootContext.make(user: options.user, acting: !options.dryRun)
        var failed = false
        var ready: [Action] = []
        if options.dryRun {
            ready = actions
        } else {
            // A look first, changing nothing, so the question says what will happen.
            for action in actions {
                let preview = action(context.operations, true)
                print(RootText.describe(preview))
                switch preview.outcome {
                case .wouldRun: ready.append(action)
                case .skipped: break
                case .refused, .failed, .notRecorded, .done: failed = true
                }
            }
            guard !ready.isEmpty else {
                if failed { throw ExitCode.failure }
                return
            }
            guard try RootText.confirm(question, yes: options.yes) else {
                print("Cancelled. Nothing was changed.")
                return
            }
        }
        for action in ready {
            let report = action(context.operations, options.dryRun)
            print(RootText.describe(report))
            switch report.outcome {
            case .wouldRun, .done, .skipped: break
            case .refused, .failed, .notRecorded: failed = true
            }
            if report.journalFailed { break }
        }
        if failed { throw ExitCode.failure }
    }
}

struct RootForgetReceipt: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "forget-receipt",
        abstract: "Forget installer packages' receipts with pkgutil --forget.",
        discussion: """
        The files a package installed stay where they are; macOS just stops listing it as \
        installed. What each receipt said (version, where and when it installed) is recorded first, \
        since a forgotten receipt can't go to the Trash. Apple's packages are never forgotten. \
        `pkgutil --pkgs` lists the package IDs. Raker's app runs this for the receipts you check \
        when uninstalling an app.
        """
    )

    @Argument(help: "The packages' IDs, such as com.example.app.pkg.")
    var packageIDs: [String]

    @OptionGroup var options: RootOptions

    func run() throws {
        guard !packageIDs.isEmpty else { throw ValidationError("Name the package IDs whose receipts to forget.") }
        let question = packageIDs.count == 1 ? "Forget the receipt of \(packageIDs[0])?" : "Forget these \(packageIDs.count) receipts?"
        try RootActing.run(options, question: question, packageIDs.map { packageID in
            { operations, dryRun in operations.forgetReceipt(packageID, dryRun: dryRun) }
        })
    }
}

struct RootBootout: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "bootout",
        abstract: "Stop a launch daemon, or a launch agent for every user in your session, now with launchctl bootout.",
        discussion: """
        Only a daemon launchd loaded from /Library/LaunchDaemons, or an agent it loaded from \
        /Library/LaunchAgents into your own session, never Apple's. With --plist, only a job loaded from \
        that property list. The property list stays; `raker root remove-components` moves it to your \
        Trash, so it doesn't start again.
        """
    )

    @Argument(help: "The job's label, such as com.example.helper.")
    var label: String

    @Option(help: ArgumentHelp("The property list launchd must have loaded it from; the app passes the one it showed.",
                               valueName: "path"))
    var plist: String?

    @OptionGroup var options: RootOptions

    func run() throws {
        try RootActing.run(options, question: "Boot out \(label)?") { operations, dryRun in
            operations.bootout(label, dryRun: dryRun, loadedFrom: plist.map(RootText.absolute))
        }
    }
}

struct RootFlushDNS: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "flush-dns",
        abstract: "Empty the DNS cache: dscacheutil -flushcache, then killall -HUP mDNSResponder."
    )

    @OptionGroup var options: RootOptions

    func run() throws {
        try RootActing.run(options, question: "Flush the DNS cache?") { operations, dryRun in
            operations.flushDNS(dryRun: dryRun)
        }
    }
}

struct RootReindexSpotlight: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "reindex-spotlight",
        abstract: "Erase a disk's Spotlight index and build it again, with mdutil -E.",
        discussion: """
        The startup disk (/), or another local disk mounted in /Volumes that can be written to. \
        Spotlight searches are incomplete until it has indexed the disk again, which can take a while.
        """
    )

    @Argument(help: "The disk: / for the startup disk, or its folder in /Volumes.")
    var volume = "/"

    @OptionGroup var options: RootOptions

    func run() throws {
        try RootActing.run(options, question: "Rebuild the Spotlight index of \(volume)?") { operations, dryRun in
            operations.reindexSpotlight(volume: volume, dryRun: dryRun)
        }
    }
}

// MARK: - restore and history

struct RootRestore: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "restore",
        abstract: "Put back what a root removal moved to your Trash.",
        discussion: """
        Puts each item back where it was, never over anything, and only into the folders root \
        removals take from; items you could put back yourself work with `raker restore` too. The \
        cleanup's ID comes from `raker history`.
        """
    )

    @Argument(help: "The cleanup's ID, or its first few characters.")
    var cleanup: String

    @OptionGroup var options: RootOptions

    func run() throws {
        let context = try RootContext.make(user: options.user, acting: !options.dryRun, needsHistory: true)
        guard let journal = context.journal else { throw ValidationError("Raker's history couldn't be opened.") }
        let receipt = try Receipts.find(cleanup, in: journal)
        if !options.dryRun {
            let preview = context.operations.restore(cleanupID: receipt.id, dryRun: true)
            let count = preview.items.filter { if case .success = $0.outcome { true } else { false } }.count
            guard count > 0 else {
                RootText.print(preview, home: context.person.home, dryRun: true)
                throw ExitCode.failure
            }
            guard try RootText.confirm("Put back \(Receipts.items(count))?", yes: options.yes) else {
                print("Cancelled. Nothing was changed.")
                return
            }
        }
        let report = context.operations.restore(cleanupID: receipt.id, dryRun: options.dryRun)
        RootText.print(report, home: context.person.home, dryRun: options.dryRun)
        if report.problem != nil || report.items.contains(where: { if case .failure = $0.outcome { true } else { false } }) {
            throw ExitCode.failure
        }
    }
}

struct RootHistory: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "history",
        abstract: "List what root actions did: receipts forgotten, daemons booted out, DNS flushed, Spotlight reindexed.",
        discussion: "Items root removals moved to your Trash are cleanups, listed by `raker history`."
    )

    @Option(name: .shortAndLong, help: "How many to list.")
    var limit = 20

    @Option(help: ArgumentHelp("Whose history, by user ID, when not run with sudo.", valueName: "uid"))
    var user: UInt32?

    func run() throws {
        let context = try RootContext.make(user: user, acting: false, needsHistory: true)
        guard let journal = context.journal else { throw ValidationError("Raker's history couldn't be opened.") }
        // Read as it is: a history no root action has been recorded in may not have their table yet.
        let actions = (try? journal.rootActions(limit: limit)) ?? []
        guard !actions.isEmpty else {
            print("No root actions yet.")
            return
        }
        for action in actions {
            let when = action.startedAt.formatted(date: .abbreviated, time: .shortened)
            let what = RootText.title(of: action.operation) + (action.target.map { " \($0)" } ?? "")
            print("\(when)  \(what): \(RootText.describe(action.outcome))" + (action.detail.map { " (\($0))" } ?? ""))
        }
    }
}

// MARK: - Shared

/// The person, their history and rules, and the operations, set up the same way for every command.
struct RootContext {
    let person: RootPerson
    let operations: RootOperations
    let journal: JournalStore?
    /// Whether this process can act as root.
    let isRoot: Bool

    /// - Parameters:
    ///   - acting: The command changes something: it needs root and the person's history.
    ///   - needsHistory: It reads the person's history even when it changes nothing.
    static func make(user: UInt32?, acting: Bool, needsHistory: Bool = false) throws -> RootContext {
        let person: RootPerson
        switch RootPerson.resolve(given: user) {
        case .success(let found): person = found
        case .failure(let problem): throw ValidationError(RootText.describe(problem))
        }
        // From here on the process acts as the person, and is root only around each operation, so
        // whatever it writes to their history stays theirs.
        guard let privileges = ProcessPrivileges.actingAs(person) else {
            throw ValidationError("Couldn't act on \(person.name)'s behalf; nothing was changed.")
        }
        if acting, !privileges.canActAsRoot {
            throw ValidationError("This needs root: run it with sudo, or add --dry-run to see what it would do.")
        }
        // The person's own database, which this never creates: the app makes it. What changes nothing
        // reads it as it is, without even bringing its schema up to date.
        var journal: JournalStore?
        var rules: [UserRule] = []
        if FileManager.default.fileExists(atPath: person.database) {
            let url = URL(fileURLWithPath: person.database)
            let database = acting ? try? AppDatabase.open(at: url) : try? AppDatabase.openReadOnly(at: url)
            journal = database?.journal
            rules = (try? database?.userRules.all()) ?? []
        }
        if acting || needsHistory, journal == nil {
            throw ValidationError("Raker's history at \(person.database) couldn't be opened, so nothing was changed. "
                + "Open Raker once first.")
        }
        let current = PathEnvironment.current()
        let environment = PathEnvironment(home: person.home, userRoot: current.userRoot, userDirectory: current.userDirectory,
                                          userTemporary: current.userTemporary, userCache: current.userCache)
        let managed = (try? RulePackLoader.baseline())?.managedData(in: environment) ?? []
        let policy = SafetyPolicy(homeDirectory: person.home, exclusions: rules.exclusions,
                                  lockedOriginals: rules.lockedOriginals, managedData: managed)
        let operations = RootOperations(person: person, privileges: privileges, journal: journal, policy: policy,
                                        managedData: managed)
        return RootContext(person: person, operations: operations, journal: journal, isRoot: privileges.canActAsRoot)
    }
}

/// The words root commands print.
enum RootText {
    static func absolute(_ path: String) -> String {
        path.hasPrefix("/") ? path : Paths.join(FileManager.default.currentDirectoryPath, path)
    }

    static func abbreviated(_ path: String, home: String) -> String {
        path == home || path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// Asks for a yes in the terminal, unless `yes` already said it.
    static func confirm(_ question: String, yes: Bool) throws -> Bool {
        if yes { return true }
        guard isatty(STDIN_FILENO) == 1 else {
            throw ValidationError("This needs a yes: run it in a terminal, or add --yes.")
        }
        Swift.print("\(question) Type yes to go on: ", terminator: "")
        return readLine()?.trimmingCharacters(in: .whitespaces).lowercased() == "yes"
    }

    static func describe(_ problem: RootPerson.Problem) -> String {
        switch problem {
        case .unknown: "Run it with sudo from your own account, so Raker knows whose Trash and history to use."
        case .noAccount(let uid): "No account with user ID \(uid) has a home folder of its own."
        case .root: "Root operations work for a person: run them with sudo from your own account."
        case .mismatch(let sudo, let given): "--user \(given) isn't the account that ran this (\(sudo))."
        }
    }

    static func describe(_ problem: RootOperations.RemovalReport.Problem) -> String {
        switch problem {
        case .notRoot: "This needs root: run it with sudo. Nothing was changed."
        case .journalUnavailable: "Raker's history couldn't be saved, so Raker stopped there."
        case .cleanupNotRunning: "That cleanup isn't waiting any more, so nothing was changed."
        }
    }

    static func describe(_ refusal: RootOperations.Refusal) -> String {
        switch refusal {
        case .path(let refusal): describe(refusal)
        case .policy(let reason): "the safety policy keeps it (\(reason.rawValue))"
        case .kept(let item, let isInside):
            switch (item.isLockedOriginal, isInside) {
            case (true, false): "you locked it as an original"
            case (false, false): "you excluded it"
            case (true, true): "it holds “\(SkipReason.name(of: item.path))”, which you locked as an original"
            case (false, true): "it holds “\(SkipReason.name(of: item.path))”, which you excluded"
            }
        case .managedByApp(let app): "\(app) manages it"
        case .missing: "it isn't there"
        case .changed: "it changed since it was checked"
        case .symlinkOnTheWay: "the way to it goes through a link"
        case .protected(.systemIntegrity, let path): "System Integrity Protection keeps \(path)"
        case .protected(.locked, let path): "\(path) is locked"
        case .otherVolume: "part of it is on another disk"
        case .logFolder: "a folder services write their logs into stays; its files can go one by one"
        case .wrongKind: "only a file goes from there, never a link"
        case .tooDeep: "it's nested too deep to check everything inside"
        case .unreadable(let path, let code): "\(path) couldn't be checked (\(String(cString: strerror(code))))"
        case .trashUnavailable: "your Trash isn't there, or isn't on the same disk"
        case .notWaiting: "it isn't waiting in that cleanup"
        }
    }

    static func describe(_ refusal: SafetyPolicy.RootRefusal) -> String {
        switch refusal {
        case .notAbsolute: "not an absolute path"
        case .notPlain: "it has a . or .. in it; give the plain path"
        case .neverTouched: "macOS's own: root operations never touch /System, /usr (but /usr/local), /bin, /sbin, /private/var/db or /Library/Apple"
        case .holdsNeverTouched: "it holds folders root operations never touch; measure the folders inside it"
        case .outsideAllowList: "outside the folders this command acts on"
        case .allowListFolder: "the folder itself stays; name the items in it"
        case .notDirectlyInside: "only items directly in the folder"
        case .notPropertyList: "only a launch daemon's or agent's .plist file"
        case .applesOwn: "Apple's own, which macOS manages"
        }
    }

    /// One removed item's line: where it went, or why it stayed.
    static func line(for removal: RootOperations.Removal, outcome: ItemOutcome, home: String) -> String {
        let path = abbreviated(removal.path, home: home)
        switch outcome {
        case .movedToTrash(let trashPath): return "  moved  \(path) → \(abbreviated(trashPath, home: home))"
        case .skipped where removal.refusal != nil: return "  stays  \(path): \(describe(removal.refusal!))"
        case .skipped(let reason): return "  stays  \(path): \(reason.explanation(appName: { $0 }))"
        case .failed(let reason): return "  failed \(path): \(reason.explanation)"
        case .interrupted: return "  unknown \(path): check where it was and your Trash"
        case .deleted: return "  deleted \(path)"
        }
    }

    static func describe(_ report: RootOperations.ActionReport) -> String {
        let what = title(of: report.operation) + (report.target.map { " \($0)" } ?? "")
        let commands = report.commands.map { ([$0.executable] + $0.arguments).joined(separator: " ") }.joined(separator: "; ")
        switch report.outcome {
        case .wouldRun(let detail): return "Would run: \(commands) (\(detail)). Nothing was changed (dry run)."
        case .refused(let why): return "\(what): refused, \(why). Nothing was changed."
        case .done(let detail): return "\(what): done (\(detail)). Recorded in `raker root history`."
        case .skipped(let why): return "\(what): nothing to do, \(why)."
        case .failed(let detail): return "\(what): failed (\(detail)). Recorded in `raker root history`."
        case .notRecorded(let detail): return "\(what): ran (\(detail)), but Raker's history couldn't record how it ended."
        }
    }

    static func title(of operation: RootActionRecord.Operation) -> String {
        switch operation {
        case .forgetReceipt: "Forget receipt"
        case .bootoutDaemon: "Boot out"
        case .flushDNS: "Flush DNS cache"
        case .reindexSpotlight: "Reindex Spotlight"
        }
    }

    static func describe(_ outcome: RootActionRecord.Outcome) -> String {
        switch outcome {
        case .interrupted: "outcome unknown, Raker stopped before recording it"
        case .done: "done"
        case .skipped: "nothing to do"
        case .failed: "failed"
        }
    }

    static func print(_ report: RootOperations.RestoreReport, home: String, dryRun: Bool) {
        if let problem = report.problem {
            switch problem {
            case .notRoot: Swift.print("Putting items back into system folders needs root: run it with sudo.")
            case .journalUnavailable: Swift.print("Raker's history couldn't be read.")
            case .noSuchCleanup: Swift.print("No such cleanup.")
            case .cleanupRunning: Swift.print("That cleanup is still running; try again when it finishes.")
            }
            return
        }
        guard !report.items.isEmpty else {
            Swift.print("Nothing from this cleanup is waiting in your Trash.")
            return
        }
        for (item, outcome) in report.items {
            let path = abbreviated(item.path, home: home)
            switch outcome {
            case .success(let destination):
                Swift.print(dryRun ? "  would put back  \(path)" : "  put back  \(abbreviated(destination, home: home))")
            case .failure(.notFromAllowList):
                Swift.print("  stays in the Trash  \(path): not from a folder root removals take from; use `raker restore`")
            case .failure(.notInPersonsTrash):
                Swift.print("  stays in the Trash  \(path): Raker can't tell it's the item that went there")
            case .failure(.put(let failure)):
                Swift.print("  stays in the Trash  \(path): \(describe(failure))")
            }
        }
        if dryRun { Swift.print("Nothing was changed (dry run).") }
    }

    static func describe(_ failure: PutBack.Failure) -> String {
        switch failure {
        case .notInTrash: "it isn't in the Trash any more"
        case .trashUnreadable: "the Trash couldn't be read"
        case .trashBusy: "Raker is emptying that Trash"
        case .destinationTaken: "something else is where it was; nothing is ever replaced"
        case .destinationUnavailable: "its folder isn't there, or the way to it goes through a link"
        case .otherVolume: "its folder is on another disk"
        case .invalidName: "its name can't be used"
        case .ioError(let code): "error \(code)"
        }
    }
}
