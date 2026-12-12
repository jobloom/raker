import Foundation
import Testing
@testable import SafetyPolicy

/// The fixed allow-lists of `sudo raker root …`, from the path alone: what each operation may reach,
/// and the refusals, in every spelling. The disk's part (symlinks, System Integrity Protection, other
/// volumes) is in CleanEngineTests' `RootOperationsTests`.
@Suite("Root operations' allow-lists")
struct RootAllowListTests {
    typealias Scope = SafetyPolicy.RootScope

    static func target(_ path: String, _ scope: Scope) -> SafetyPolicy.RootTarget? {
        try? SafetyPolicy.rootTarget(path, in: scope).get()
    }

    static func refusal(_ path: String, _ scope: Scope) -> SafetyPolicy.RootRefusal? {
        if case .failure(let refusal) = SafetyPolicy.rootTarget(path, in: scope) { return refusal }
        return nil
    }

    // MARK: Never touched

    /// macOS's own: /System, /usr (but /usr/local), /bin, /sbin, /private/var/db and /Library/Apple,
    /// as the root shows them, through the Data volume, through /var, in any case.
    static let neverTouchedPaths: [String] = [
        "/System", "/System/Library/Caches/com.apple.x", "/SYSTEM/library/caches", "/System/Library/LaunchDaemons/com.example.plist",
        "/System/Volumes/Data/System/Library/x", "/System/Volumes/Data/System/Volumes/Data/System/x",
        "/usr", "/usr/bin/ls", "/usr/lib/libSystem.B.dylib", "/USR/LIB", "/usr/libexec/cups", "/usr/localx",
        "/System/Volumes/Data/usr/share/x",
        "/bin", "/bin/sh", "/BIN/zsh", "/sbin", "/sbin/launchd", "/Sbin/mount",
        "/private/var/db", "/private/var/db/receipts/com.example.pkg.plist", "/var/db/receipts/x.bom", "/VAR/DB/x",
        "/System/Volumes/Data/private/var/db/diagnostics", "/PRIVATE/VAR/DB/x", "/private//var///db/uuidtext",
        "/Library/Apple", "/Library/Apple/System/Library/x", "/library/apple/x", "/System/Volumes/Data/Library/Apple/usr/x",
        "/Library/Apple/Library/LaunchDaemons/com.example.plist",
    ]

    @Test("What root operations never touch is refused by every one of them, measuring included, however it's spelled",
          arguments: neverTouchedPaths)
    func neverTouched(path: String) {
        for scope in Scope.allCases {
            #expect(Self.refusal(path, scope) == .neverTouched, "\(scope): \(path)")
        }
    }

    @Test("Spellings made up from each never-touched folder never get through, whatever follows them")
    func neverTouchedSpellings() {
        let roots = ["/System", "/usr", "/usr/bin", "/bin", "/sbin", "/private/var/db", "/Library/Apple"]
        let suffixes = ["", "/x", "/Library/Caches/x", "/LaunchDaemons/com.example.plist", "/PrivilegedHelperTools/helper",
                        "/var/log/system.log"]
        var spellings: [String] = []
        for root in roots {
            for suffix in suffixes {
                let path = root + suffix
                spellings += [
                    path, path.uppercased(), path.lowercased(), "/System/Volumes/Data" + path,
                    "/System/Volumes/Data/System/Volumes/Data" + path, path.replacingOccurrences(of: "/", with: "//"),
                    path + "/", path.replacingOccurrences(of: "/private/var", with: "/var"),
                    path.decomposedStringWithCanonicalMapping,
                ]
            }
        }
        for path in spellings where path != "/" {
            for scope in Scope.allCases {
                #expect(Self.target(path, scope) == nil, "\(scope) took \(path)")
            }
        }
    }

    // MARK: Plain paths only

    @Test("A path with . or .. is refused outright, even one that would land inside an allow-list", arguments: [
        "/Library/Caches/../Apple/x", "/Library/Caches/./x", "/Library/Caches/x/..", "/Library/Caches/../Caches/x",
        "/private/var/log/../db/x", "/Library/LaunchDaemons/../../System/Library/LaunchDaemons/x.plist",
        "/Library/PrivilegedHelperTools/./helper", "/Users/../System",
    ])
    func notPlain(path: String) {
        for scope in Scope.allCases {
            #expect(Self.refusal(path, scope) == .notPlain, "\(scope): \(path)")
        }
    }

    @Test("A relative path, or one with a NUL, is refused")
    func notAbsolute() {
        for scope in Scope.allCases {
            #expect(Self.refusal("Library/Caches/x", scope) == .notAbsolute)
            #expect(Self.refusal("", scope) == .notAbsolute)
            #expect(Self.refusal("/Library/Caches/x\0/../../System", scope) == .notPlain)
        }
    }

    // MARK: System caches and logs

    @Test("System caches and logs take items inside /Library/Caches, /Library/Logs and /private/var/log, by any alias",
          arguments: [
              ("/Library/Caches/com.example.app", "/Library/Caches"),
              ("/Library/Caches/com.example.app/data/cache.db", "/Library/Caches"),
              ("/LIBRARY/caches/X", "/Library/Caches"),
              ("/System/Volumes/Data/Library/Caches/ColorSync", "/Library/Caches"),
              ("//Library//Caches//x", "/Library/Caches"),
              ("/Library/Logs/DiagnosticReports/x.ips", "/Library/Logs"),
              ("/Library/Logs/MCXTools.log", "/Library/Logs"),
              ("/private/var/log/system.log.0.gz", "/private/var/log"),
              ("/var/log/install.log", "/private/var/log"),
              ("/System/Volumes/Data/private/var/log/wifi.log", "/private/var/log"),
          ])
    func systemCaches(path: String, folder: String) {
        let target = Self.target(path, .systemCaches)
        #expect(target?.folder == folder, "\(path)")
        #expect(target?.scope == .systemCaches)
    }

    @Test("The canonical spelling is what's acted on: aliases mapped to the root's folders, the case as given")
    func canonicalSpelling() {
        #expect(Self.target("/var/log/install.log", .systemCaches)?.path == "/private/var/log/install.log")
        #expect(Self.target("/System/Volumes/Data/Library/Caches/ColorSync", .systemCaches)?.path == "/Library/Caches/ColorSync")
        #expect(Self.target("/LIBRARY/caches/X", .systemCaches)?.path == "/LIBRARY/caches/X")
        #expect(Self.target("/Library/Caches/com.example/data/cache.db", .systemCaches)?.componentsBelowFolder
            == ["com.example", "data", "cache.db"])
    }

    @Test("The allow-listed folders themselves always stay", arguments: [
        "/Library/Caches", "/Library/Caches/", "/library/CACHES", "/Library/Logs", "/private/var/log", "/var/log",
        "/System/Volumes/Data/private/var/log", "/Library/LaunchDaemons", "/Library/PrivilegedHelperTools", "/Library/LaunchAgents",
    ])
    func folders(path: String) {
        #expect(SafetyPolicy.rootTarget(path, inAny: Scope.removal) == .failure(.allowListFolder), "\(path)")
    }

    @Test("Anywhere else is outside every removal allow-list", arguments: [
        "/", "/Library", "/Library/Application Support/com.example", "/Library/Preferences/com.example.plist",
        "/Library/LaunchAgentsX/com.example.plist", "/Library/CachesX/y", "/Library/Logsx", "/private/var/logs/x",
        "/Users/alex/Library/LaunchAgents/com.example.plist",
        "/private/var/log2/x", "/private/var/folders/xy/T/x", "/private/tmp/x", "/tmp/x", "/private/etc/hosts", "/etc/hosts",
        "/Users/alex/Library/Caches/com.example", "/Users/alex/Library/Logs/x.log", "/Applications/Example.app",
        "/Volumes/Macintosh HD/Library/Caches/x", "/Volumes/Backup/Library/Caches/x", "/opt/homebrew/var/log/x",
        "/usr/local/var/log/x", "/cores/core.123", "/.Spotlight-V100", "/System/Volumes/Data/.fseventsd/x",
        "/System/Volumes/Data", "/Library/Caches-old/x",
    ])
    func outsideRemoval(path: String) {
        #expect(SafetyPolicy.rootTarget(path, inAny: Scope.removal) == .failure(.outsideAllowList), "\(path)")
    }

    // MARK: Launch daemons and helper tools

    @Test("A launch daemon goes only as a .plist directly in /Library/LaunchDaemons", arguments: [
        "/Library/LaunchDaemons/com.example.helper.plist", "/Library/LaunchDaemons/com.Example.PLIST",
        "/System/Volumes/Data/Library/LaunchDaemons/org.example.agent.plist",
    ])
    func launchDaemons(path: String) {
        #expect(Self.target(path, .launchDaemons)?.folder == "/Library/LaunchDaemons", "\(path)")
    }

    @Test("Apple's daemons, anything but a .plist, and anything deeper stay", arguments: [
        ("/Library/LaunchDaemons/com.apple.foo.plist", SafetyPolicy.RootRefusal.applesOwn),
        ("/Library/LaunchDaemons/COM.APPLE.foo.plist", .applesOwn),
        ("/Library/LaunchDaemons/foo.txt", .notPropertyList),
        ("/Library/LaunchDaemons/.plist", .notPropertyList),
        ("/Library/LaunchDaemons/com.example.plist.bak", .notPropertyList),
        ("/Library/LaunchDaemons/sub/x.plist", .notDirectlyInside),
    ])
    func launchDaemonRefusals(path: String, refusal: SafetyPolicy.RootRefusal) {
        #expect(Self.refusal(path, .launchDaemons) == refusal, "\(path)")
    }

    @Test("A launch agent for every user goes only as a .plist directly in /Library/LaunchAgents, never Apple's")
    func launchAgents() {
        #expect(Self.target("/Library/LaunchAgents/com.example.agent.plist", .launchAgents)?.folder == "/Library/LaunchAgents")
        #expect(Self.target("/library/LAUNCHAGENTS/com.Example.PLIST", .launchAgents) != nil)
        #expect(Self.refusal("/Library/LaunchAgents/com.apple.agent.plist", .launchAgents) == .applesOwn)
        #expect(Self.refusal("/Library/LaunchAgents/com.example.agent", .launchAgents) == .notPropertyList)
        #expect(Self.refusal("/Library/LaunchAgents/.plist", .launchAgents) == .notPropertyList)
        #expect(Self.refusal("/Library/LaunchAgents/sub/com.example.plist", .launchAgents) == .notDirectlyInside)
        #expect(Self.refusal("/Library/LaunchDaemons/com.example.plist", .launchAgents) == .outsideAllowList)
        let agent = try? SafetyPolicy.rootTarget("/Library/LaunchAgents/com.example.plist", inAny: Scope.removal).get()
        #expect(agent?.scope == .launchAgents)
        #expect(Scope.launchAgents.holdsLaunchJobs && Scope.launchDaemons.holdsLaunchJobs)
        #expect(!Scope.privilegedHelpers.holdsLaunchJobs && !Scope.systemCaches.holdsLaunchJobs && !Scope.measure.holdsLaunchJobs)
    }

    @Test("A privileged helper tool goes only from directly in /Library/PrivilegedHelperTools, never Apple's")
    func privilegedHelpers() {
        #expect(Self.target("/Library/PrivilegedHelperTools/com.example.helper", .privilegedHelpers) != nil)
        #expect(Self.refusal("/Library/PrivilegedHelperTools/com.apple.helper", .privilegedHelpers) == .applesOwn)
        #expect(Self.refusal("/Library/PrivilegedHelperTools/com.example.helper/Contents/x", .privilegedHelpers)
            == .notDirectlyInside)
        #expect(Self.refusal("/Library/LaunchDaemons/com.example.helper", .privilegedHelpers) == .outsideAllowList)
    }

    @Test("Of several scopes, the first that takes a path wins; otherwise the refusal of the folder it's in")
    func anyScope() throws {
        let caches = try SafetyPolicy.rootTarget("/Library/Caches/x", inAny: Scope.removal).get()
        #expect(caches.scope == .systemCaches)
        let daemon = try SafetyPolicy.rootTarget("/Library/LaunchDaemons/com.example.plist", inAny: Scope.removal).get()
        #expect(daemon.scope == .launchDaemons)
        #expect(SafetyPolicy.rootTarget("/Library/LaunchDaemons/com.apple.x.plist", inAny: Scope.removal) == .failure(.applesOwn))
        #expect(SafetyPolicy.rootTarget("/System/x", inAny: Scope.removal) == .failure(.neverTouched))
        let everyRemovalRemoves = Scope.removal.allSatisfy { $0.removes }
        #expect(everyRemovalRemoves)
        #expect(!Scope.measure.removes)
    }

    // MARK: Measuring

    @Test("Measuring reads root-only folders: system ones, other accounts', the Data volume's stores, other disks",
          arguments: [
              "/private/var/root", "/private/var/folders/xy", "/private/var/vm", "/var/folders/xy/T", "/private/tmp",
              "/Users/Deleted Users", "/Users/other", "/Library/Caches", "/Library/Application Support/com.example",
              "/usr/local", "/usr/local/Cellar", "/opt/homebrew", "/cores", "/Volumes/Backup", "/Applications/Xcode.app",
              "/System/Volumes/Data/.Spotlight-V100", "/.fseventsd", "/System/Volumes/Data/.DocumentRevisions-V100/x",
          ])
    func measure(path: String) {
        #expect(Self.target(path, .measure) != nil, "\(path)")
    }

    @Test("The Data volume's own stores are opened where they are, at /System/Volumes/Data")
    func dataVolumeFolders() {
        #expect(Self.target("/System/Volumes/Data/.Spotlight-V100/Store-V2", .measure)?.diskFolder
            == "/System/Volumes/Data/.Spotlight-V100")
        #expect(Self.target("/.fseventsd", .measure)?.diskFolder == "/System/Volumes/Data/.fseventsd")
        #expect(Self.target("/private/var/vm", .measure)?.diskFolder == "/private/var")
        #expect(Self.target("/Library/Caches/x", .systemCaches)?.diskFolder == "/Library/Caches")
    }

    @Test("A folder holding what's never touched isn't measured whole", arguments: [
        "/Library", "/LIBRARY", "/private/var", "/var", "/System/Volumes/Data/private/var", "/System/Volumes/Data/Library",
    ])
    func measureHoldsNeverTouched(path: String) {
        #expect(Self.refusal(path, .measure) == .holdsNeverTouched, "\(path)")
    }

    @Test("Measuring reads nowhere else", arguments: [
        "/", "/private", "/private/etc", "/etc", "/dev", "/home", "/System/Volumes/Data", "/System/Volumes/Preboot", "/net",
    ])
    func measureOutside(path: String) {
        let refusal = Self.refusal(path, .measure)
        #expect(refusal == .outsideAllowList || refusal == .neverTouched, "\(path): \(String(describing: refusal))")
    }
}
