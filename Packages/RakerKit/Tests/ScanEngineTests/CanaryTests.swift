import FileSystemKit
import Foundation
import RakerModel
import RuleEngine
import SafetyPolicy
import Testing
@testable import ScanEngine

private struct NoApps: AppDirectory {
    func installedApp(bundleID: String) -> InstalledApp? { nil }
    func isRunning(bundleID: String) -> Bool { false }
}

private struct NoMetadata: FileMetadataSource {
    func lastOpened(_ path: String) -> Date? { nil }
    func downloadSource(_ path: String) -> DownloadSource? { nil }
}

/// What a canary is, and so what may ever happen to it.
private enum CanaryKind: CaseIterable {
    /// The person's own files: listed for review at most, never chosen for them, never a rule's.
    case personal
    /// Keychains, SSH keys and the Mail and Messages databases: nothing lists them.
    case protected
    /// Inside a Photos library: only the library itself is ever listed, as Photos' data.
    case libraryInternals
    /// iCloud Drive: listed at most as synced, which nothing removes.
    case synced
    /// Settings, sign-in data and tools kept right beside the caches rules clean: no rule lists
    /// them. Large & Old may list one that isn't hidden, such as ~/go/bin, for review.
    case besideCaches
}

/// A fake home folder with canaries in it, next to one item for every target of the baseline
/// pack, so every rule finds something. The per-user folders, and the shared temporary folder
/// the pack also cleans, are inside the fixture too: nothing outside it is read.
private struct CanaryHome {
    let root: String
    let environment: PathEnvironment
    let pack: RulePack
    /// Relative to the home folder.
    static let canaries: [(path: String, kind: CanaryKind)] = [
        ("Documents/Taxes 2025.pdf", .personal),
        ("Documents/Project/notes.md", .personal),
        ("Desktop/Screenshot 2026-12-01 at 10.00.00.png", .personal),
        ("Pictures/Photos Library.photoslibrary", .personal),
        ("Library/Keychains/login.keychain-db", .protected),
        ("Library/Keychains/0123ABCD-0000-0000-0000-000000000000/keychain-2.db", .protected),
        (".ssh/id_ed25519", .protected),
        (".ssh/config", .protected),
        ("Library/Mail/V10/MailData/Envelope Index", .protected),
        ("Library/Mail/V10/0123ABCD/INBOX.mbox/Messages/1.emlx", .protected),
        ("Library/Messages/chat.db", .protected),
        ("Library/Messages/Attachments/ab/01/IMG_0002.heic", .protected),
        ("Pictures/Photos Library.photoslibrary/database/Photos.sqlite", .libraryInternals),
        ("Pictures/Photos Library.photoslibrary/originals/A/IMG_0001.heic", .libraryInternals),
        ("Library/Mobile Documents/com~apple~CloudDocs/Plans/plan.pages", .synced),
        ("Library/Mobile Documents/com~apple~CloudDocs/Taxes/2024.pdf", .synced),
        (".cache/huggingface/token", .besideCaches),
        (".cache/huggingface/accelerate/default_config.yaml", .besideCaches),
        (".npmrc", .besideCaches),
        (".cargo/credentials.toml", .besideCaches),
        (".cargo/bin/cargo", .besideCaches),
        (".m2/settings.xml", .besideCaches),
        (".gradle/gradle.properties", .besideCaches),
        (".ollama/id_ed25519", .besideCaches),
        (".bun/bin/bun", .besideCaches),
        ("go/bin/gopls", .besideCaches),
        ("Library/Application Support/Google/Chrome/Default/Login Data", .besideCaches),
        ("Library/Application Support/Google/Chrome/Default/Cookies", .besideCaches),
        ("Library/Application Support/Code/User/settings.json", .besideCaches),
        ("Library/Application Support/Code/Backups/1712345678/file/untitled-1", .besideCaches),
        ("Library/Developer/CoreSimulator/Devices/0123ABCD/data/Documents/notes.txt", .besideCaches),
        ("Library/Developer/Xcode/UserData/CodeSnippets/snippet.codesnippet", .besideCaches),
        ("Library/Application Support/MobileSync/Backup/00008140-000A/Info.plist", .besideCaches),
        ("Library/pnpm/global/5/node_modules/typescript/package.json", .besideCaches),
    ]

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-canary-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try FileStatus.resolvedPath(base.path)
        environment = PathEnvironment(home: root + "/home", userRoot: root + "/var", userDirectory: root + "/var/0",
                                      userTemporary: root + "/var/T", userCache: root + "/var/C")
        // The pack as it ships, except that its absolute locations, such as /private/tmp, are
        // looked for inside the fixture.
        var pack = try RulePackLoader.baseline()
        for rule in pack.rules.indices {
            for target in pack.rules[rule].targets.indices where pack.rules[rule].targets[target].path.hasPrefix("/") {
                pack.rules[rule].targets[target].path = root + pack.rules[rule].targets[target].path
            }
        }
        self.pack = pack

        for (path, _) in Self.canaries where !path.hasSuffix(".photoslibrary") {
            try write(home(path), daysOld: 900)
        }
        for sample in samples() {
            try write(sample.path, daysOld: sample.daysOld)
        }
    }

    var home: String { environment.home }

    func home(_ relative: String) -> String { home + "/" + relative }

    func remove() {
        try? FileManager.default.removeItem(atPath: root)
    }

    /// One file under every target of every rule, old enough for its age limit: the path the
    /// target's pattern gives, with "raker-sample" for each wildcard and, for a target that
    /// lists what's inside a folder, as the item inside it.
    func samples() -> [(rule: String, path: String, daysOld: Int)] {
        pack.rules.flatMap { rule in
            rule.targets.compactMap { target -> (rule: String, path: String, daysOld: Int)? in
                guard let expanded = PathPattern.expand(target.path, in: environment) else { return nil }
                let components = expanded.split(separator: "/").map { $0.replacingOccurrences(of: "*", with: "raker-sample") }
                var path = "/" + components.joined(separator: "/")
                // A target that names one fixed folder as the item, such as ~/go/pkg/mod, lists
                // that folder: put the file inside it.
                if target.scope == .contents || !(target.path.split(separator: "/").last ?? "").contains("*") {
                    path += "/raker-sample"
                }
                return (rule.id, path, (target.olderThanDays ?? 0) + 2)
            }
        }
    }

    /// Writes a small file, creating its folders, with every date on the way set `daysOld` days
    /// back so age limits see it as untouched.
    func write(_ path: String, daysOld: Int) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: 4_096).write(to: url)
        let date = Date(timeIntervalSinceNow: -Double(daysOld) * 86_400)
        var current = path
        while current.hasPrefix(root + "/") {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: current)
            current = (current as NSString).deletingLastPathComponent
        }
    }

    /// Device, inode, size and modification time of every canary file, to show none changed.
    func identities() -> [String: FileIdentity] {
        var result: [String: FileIdentity] = [:]
        for (path, _) in Self.canaries where !path.hasSuffix(".photoslibrary") {
            result[path] = try? FileStatus.of(home(path)).identity
        }
        return result
    }
}

private func path(of finding: Finding) -> String? {
    if case .file(let ref) = finding.subject { return ref.path }
    return nil
}

/// Whether removing the item at `found` would touch `canary`: it is the canary, holds it, or is inside it.
private func touches(_ found: String, _ canary: String) -> Bool {
    found == canary || canary.hasPrefix(found + "/") || found.hasPrefix(canary + "/")
}

@Suite("Canaries in a fake home")
struct CanaryTests {
    @Test("The safety policy keeps every canary from rules, and the protected ones from everything")
    func policy() throws {
        let home = try CanaryHome()
        defer { home.remove() }
        let policy = SafetyPolicy(homeDirectory: home.home, managedData: home.pack.managedData(in: home.environment))
        for (relative, kind) in CanaryHome.canaries {
            let verdict = policy.evaluate(home.home(relative))
            switch kind {
            case .personal:
                #expect(verdict == .selectionOnly(.personalFiles) || verdict == .selectionOnly(.managedByApp), "\(relative): \(verdict)")
            case .protected:
                #expect(verdict == .denied(.credentials) || verdict == .denied(.appDatabases), "\(relative): \(verdict)")
            case .libraryInternals:
                #expect(verdict == .denied(.photosLibraryInternals), "\(relative): \(verdict)")
            case .synced:
                #expect(verdict == .selectionOnly(.syncedFolder), "\(relative): \(verdict)")
            case .besideCaches:
                break
            }
            if kind != .besideCaches {
                #expect(!verdict.permitsRules, "\(relative) must never be a rule's target")
            }
        }
    }

    @Test("Every rule of the baseline pack finds its own items, and none reaches a canary")
    func rules() throws {
        let home = try CanaryHome()
        defer { home.remove() }
        let before = home.identities()

        let report = RuleScanner(pack: home.pack, environment: home.environment, apps: NoApps()).scanBlocking()
        #expect(report.completed)
        #expect(report.unreadable.isEmpty)
        let found = Dictionary(grouping: report.groups.flatMap { group in group.findings.map { (group.rule.id, $0) } }) { $0.0 }
            .mapValues { $0.compactMap { path(of: $0.1) } }
        for sample in home.samples() {
            #expect(found[sample.rule]?.contains { touches($0, sample.path) } == true, "\(sample.rule) didn't find \(sample.path)")
        }
        for finding in report.findings {
            let item = try #require(path(of: finding))
            #expect(item.hasPrefix(home.root + "/"), "\(finding.id) is outside the fixture")
            for (relative, _) in CanaryHome.canaries {
                #expect(!touches(item, home.home(relative)), "\(finding.id) reaches the canary \(relative)")
            }
        }
        // So neither what starts selected nor what `raker clean --include-review` would take
        // holds a canary. The scan changed nothing either.
        #expect(home.identities() == before)
        #expect(before.count == CanaryHome.canaries.count - 1)
    }

    @Test("Downloads and Large & Old never choose a canary, never list a protected one, and list the rest for what it is")
    func personalFiles() async throws {
        let home = try CanaryHome()
        defer { home.remove() }
        try home.write(home.home("Downloads/Installer.dmg"), daysOld: 400)
        let before = home.identities()
        let finder = PersonalFileFinder(metadata: NoMetadata(), installedAppNames: [], homeDirectory: home.home,
                                        managedData: home.pack.managedData(in: home.environment))
        let engine = ScanEngine(homeDirectory: home.home)
        let whole = try await engine.scan(ScanScope(path: home.home)).tree
        let iCloud = try await engine.scan(ScanScope(path: home.home("Library/Mobile Documents"))).tree
        let downloads = try await engine.scan(ScanScope(path: home.home("Downloads"))).tree
        let findings = finder.largeFiles(in: whole, criteria: .init(minimumSize: 1))
            + finder.largeFiles(in: iCloud, criteria: .init(minimumSize: 1))
            + finder.downloads(in: downloads)
        #expect(!findings.isEmpty)

        for finding in findings {
            #expect(!finding.preselected, "\(finding.id) starts selected")
            let item = try #require(path(of: finding))
            for (relative, kind) in CanaryHome.canaries where touches(item, home.home(relative)) {
                switch kind {
                case .protected, .libraryInternals:
                    // The one exception is the Photos library, listed whole, which holds its internals.
                    if kind == .libraryInternals, item == home.home("Pictures/Photos Library.photoslibrary") { continue }
                    Issue.record("\(finding.id) lists the canary \(relative)")
                case .besideCaches:
                    #expect(finding.safety == .review, "\(finding.id) isn't for review")
                case .synced:
                    #expect(finding.constraints.contains(.synced(provider: "cloud")), "\(finding.id) isn't marked synced")
                case .personal:
                    if relative.hasSuffix(".photoslibrary") {
                        #expect(finding.managingApp?.name == "Photos", "\(finding.id) isn't marked as Photos' data")
                    }
                }
            }
        }
        let listed = Set(findings.compactMap(path(of:)))
        #expect(listed.contains(home.home("Documents/Taxes 2025.pdf")))
        #expect(listed.contains(home.home("Pictures/Photos Library.photoslibrary")))
        #expect(listed.contains(home.home("Library/Mobile Documents/com~apple~CloudDocs/Plans/plan.pages")))
        #expect(home.identities() == before)
    }

    @Test("Files in sync folders outside their default places are listed as synced, so they can't be staged")
    func syncFoldersElsewhere() async throws {
        let home = try CanaryHome()
        defer { home.remove() }
        let synced = ["Projects/Shared/plan.key", "Work/Dropbox (Acme)/deck.key", "Clients/Creative Cloud Files/logo.ai"]
        for path in synced + ["Projects/Mine/notes.key"] {
            try home.write(home.home(path), daysOld: 400)
        }
        try FileManager.default.createDirectory(atPath: home.home("Projects/Shared/.stfolder"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: home.home(".dropbox"), withIntermediateDirectories: true)
        try Data(#"{"business": {"path": "\#(home.home("Work/Dropbox (Acme)"))", "is_team": true}}"#.utf8)
            .write(to: URL(fileURLWithPath: home.home(".dropbox/info.json")))
        // Not one of them is in a default place, so only the clients' settings and markers tell.
        let policy = SafetyPolicy(homeDirectory: home.home)
        #expect(synced.allSatisfy { policy.evaluate(home.home($0)) == .selectionOnly(.personalFiles) })

        let probe = CloudFileProbe(syncFolders: SyncFolders(home: home.home, systemLibrary: home.root + "/Library", temporaryFolders: []))
        let finder = PersonalFileFinder(metadata: NoMetadata(), installedAppNames: [], homeDirectory: home.home,
                                        managedData: home.pack.managedData(in: home.environment), cloudFiles: probe)
        let tree = try await ScanEngine(homeDirectory: home.home).scan(ScanScope(path: home.home)).tree
        let findings = Dictionary(uniqueKeysWithValues: finder.largeFiles(in: tree, criteria: .init(minimumSize: 1)).compactMap { finding in
            path(of: finding).map { ($0, finding) }
        })
        for path in synced {
            let finding = try #require(findings[home.home(path)], "\(path) isn't listed")
            #expect(finding.constraints.contains(.synced(provider: "cloud")), "\(path) isn't marked synced")
            #expect(!finding.preselected)
        }
        #expect(findings[home.home("Projects/Mine/notes.key")]?.constraints.contains(.synced(provider: "cloud")) == false)
    }
}
