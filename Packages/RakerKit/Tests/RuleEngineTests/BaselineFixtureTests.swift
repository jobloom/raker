import SafetyPolicy
import Testing
@testable import RuleEngine

private let environment = PathEnvironment(
    home: "/Users/alex",
    userRoot: "/private/var/folders/ab/cd",
    userDirectory: "/private/var/folders/ab/cd/0",
    userTemporary: "/private/var/folders/ab/cd/T",
    userCache: "/private/var/folders/ab/cd/C"
)

/// A file or folder as the rules see it: where it is, how many days since anything in it
/// changed, and whether the person owns it.
private struct Item: ExpressibleByStringLiteral, CustomStringConvertible {
    let path: String
    let untouched: Int
    let ownedByUser: Bool

    init(_ path: String, untouched days: Int = 400, ownedByUser: Bool = true) {
        self.path = path
        self.untouched = days
        self.ownedByUser = ownedByUser
    }

    init(stringLiteral path: String) {
        self.init(path)
    }

    var description: String { path }
}

/// For one rule of the baseline pack: items it lists, and items beside them it must leave
/// alone, either to no rule at all or to the rule named.
private struct RuleFixture {
    let rule: String
    /// Items the rule lists, or that are inside an item it lists.
    let claims: [Item]
    /// Items no rule may list, such as the settings and sign-in data kept next to a cache.
    let leaves: [Item]
    /// Items that belong to another rule, by path.
    let yields: [String: String]

    init(_ rule: String, claims: [Item], leaves: [Item] = [], yields: [String: String] = [:]) {
        self.rule = rule
        self.claims = claims
        self.leaves = leaves
        self.yields = yields
    }
}

/// One positive and at least one negative fixture for every rule, the negatives chosen where a
/// rule would most easily reach too far: credentials, settings and data apps keep beside their
/// caches, items too recent for an age limit, and folders an earlier rule claims.
private let fixtures: [RuleFixture] = [
    RuleFixture(
        "browser.chrome.cache",
        claims: [
            "~/Library/Caches/Google/Chrome/Default/Cache/Cache_Data/f_000001",
            "~/Library/Application Support/Google/Chrome/Profile 1/Code Cache/js/index",
            "~/Library/Application Support/Google/Chrome/Default/GPUCache/data_0",
            "~/Library/Application Support/Google/Chrome/GrShaderCache/data_1",
            "$DARWIN_USER_CACHE_DIR/com.google.Chrome.helper/cache.db",
        ],
        leaves: [
            "~/Library/Application Support/Google/Chrome/Default/Cookies",
            "~/Library/Application Support/Google/Chrome/Default/Login Data",
            "~/Library/Application Support/Google/Chrome/Default/History",
            "~/Library/Application Support/Google/Chrome/Default/Extensions/abc/1.0/manifest.json",
            "~/Library/Application Support/Google/Chrome/Local State",
        ],
        yields: ["~/Library/Caches/Google/Drive/cache.db": "apps.caches"]
    ),
    RuleFixture(
        "browser.chrome.codeSignClone",
        claims: ["$DARWIN_USER_ROOT/X/com.google.Chrome.code_sign_clone/code_sign_clone.abc/Google Chrome.app/Contents/Info.plist"],
        leaves: ["$DARWIN_USER_ROOT/X/com.apple.Safari.code_sign_clone/x", "$DARWIN_USER_ROOT/X/com.google.Chrome.code_sign_clone"]
    ),
    RuleFixture(
        "tools.vscode.cache",
        claims: [
            "~/Library/Application Support/Code/Cache/Cache_Data/f_000001",
            "~/Library/Application Support/Code/CachedData/1a2b3c/chrome/js/index.code",
            "~/Library/Application Support/Code/Partitions/abc/Code Cache/js/index",
            "$DARWIN_USER_CACHE_DIR/com.microsoft.VSCode.helper/cache.db",
        ],
        leaves: [
            "~/Library/Application Support/Code/User/settings.json",
            "~/Library/Application Support/Code/User/workspaceStorage/abc/state.vscdb",
            "~/Library/Application Support/Code/Backups/1712345678/file/untitled-1",
        ]
    ),
    RuleFixture(
        "apps.cursor.cache",
        claims: ["~/Library/Application Support/Cursor/Cache/Cache_Data/f_000001", "~/Library/Application Support/Cursor/GPUCache/data_0"],
        leaves: [
            "~/Library/Application Support/Cursor/User/settings.json",
            "~/Library/Application Support/Cursor/User/globalStorage/state.vscdb",
        ]
    ),
    RuleFixture(
        "apps.slack.cache",
        claims: [
            "~/Library/Application Support/Slack/Cache/Cache_Data/f_000001",
            "~/Library/Application Support/Slack/Service Worker/CacheStorage/abc/index",
        ],
        leaves: [
            "~/Library/Application Support/Slack/storage/root-state.json",
            "~/Library/Application Support/Slack/Local Storage/leveldb/000003.log",
            "~/Library/Application Support/Slack/Service Worker/Database/000001.log",
        ]
    ),
    RuleFixture(
        "apps.discord.cache",
        claims: ["~/Library/Application Support/discord/Cache/Cache_Data/f_000001", "~/Library/Application Support/discord/Code Cache/js/index"],
        leaves: ["~/Library/Application Support/discord/settings.json", "~/Library/Application Support/discord/Local Storage/leveldb/000003.log"]
    ),
    RuleFixture(
        "apps.notion.cache",
        claims: [
            "~/Library/Application Support/Notion/Cache/Cache_Data/f_000001",
            "~/Library/Application Support/Notion/Partitions/notion/GPUCache/data_0",
        ],
        leaves: ["~/Library/Application Support/Notion/notion.db", "~/Library/Application Support/Notion/Partitions/notion/IndexedDB/x.leveldb"]
    ),
    RuleFixture(
        "apps.docker.cache",
        claims: ["~/Library/Application Support/Docker Desktop/Cache/Cache_Data/f_000001"],
        leaves: [
            "~/Library/Application Support/Docker Desktop/settings-store.json",
            "~/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw",
        ]
    ),
    RuleFixture(
        "dev.xcode.derivedData",
        claims: ["~/Library/Developer/Xcode/DerivedData/Raker-abcdefgh/Build/Products/Debug/raker"],
        leaves: ["~/Library/Developer/Xcode/UserData/KeyBindings/Custom.idekeybindings", "~/Library/Developer/Xcode/DerivedData"]
    ),
    RuleFixture(
        "dev.xcode.deviceSupport",
        claims: [
            "~/Library/Developer/Xcode/iOS DeviceSupport/iPhone17,1 26.1 (23B85)/Symbols/usr/lib/dyld",
            "~/Library/Developer/Xcode/watchOS DeviceSupport/Watch7,1 11.1 (22R123)/Info.plist",
        ],
        yields: ["~/Library/Developer/Xcode/Archives/2026-12-01/Raker.xcarchive/Info.plist": "dev.xcode.archives"]
    ),
    RuleFixture(
        "dev.xcode.previews",
        claims: ["~/Library/Developer/Xcode/UserData/Previews/Simulator Devices/0123-ABCD/data/x"],
        leaves: [
            "~/Library/Developer/Xcode/UserData/FontAndColorThemes/Mine.xccolortheme",
            "~/Library/Developer/Xcode/UserData/CodeSnippets/snippet.codesnippet",
        ]
    ),
    RuleFixture(
        "dev.xcode.documentation",
        claims: ["~/Library/Developer/Xcode/DocumentationCache/v285/index.db"],
        leaves: ["~/Library/Developer/Xcode/UserData/IDEFindNavigatorScopes.plist"]
    ),
    RuleFixture(
        "dev.xcode.testDevices",
        claims: ["~/Library/Developer/XCTestDevices/0123-ABCD/device.plist"],
        leaves: ["~/Library/Developer/CoreSimulator/Devices/0123-ABCD/data/Containers/Data/Application/AB/Documents/notes.txt"]
    ),
    RuleFixture(
        "dev.simulator.caches",
        claims: ["~/Library/Developer/CoreSimulator/Caches/dyld/24A335/dyld_sim_shared_cache_arm64e"],
        leaves: ["~/Library/Developer/CoreSimulator/Devices/0123-ABCD/device.plist"]
    ),
    RuleFixture(
        "dev.xcode.archives",
        claims: ["~/Library/Developer/Xcode/Archives/2026-12-01/Raker 1.0.xcarchive/Info.plist"],
        leaves: ["~/Library/MobileDevice/Provisioning Profiles/abc.mobileprovision"]
    ),
    RuleFixture(
        "dev.clang.moduleCache",
        claims: ["$DARWIN_USER_CACHE_DIR/clang/ModuleCache/ABC/Foundation-XYZ.pcm"],
        leaves: ["$DARWIN_USER_CACHE_DIR/com.apple.dt.Xcode/Previews/x"]
    ),
    RuleFixture(
        "dev.go.buildCache",
        claims: ["~/Library/Caches/go-build/aa/aabbccdd-d"],
        leaves: ["~/go/src/server/main.go"]
    ),
    RuleFixture(
        "dev.go.moduleCache",
        claims: ["~/go/pkg/mod/github.com/x/y@v1.0.0/y.go", "~/go/pkg/mod/cache/download/x/@v/list"],
        leaves: ["~/go/src/server/main.go", "~/go/bin/gopls", "~/go/pkg/sumdb/sum.golang.org/latest"]
    ),
    RuleFixture(
        "dev.homebrew.downloads",
        claims: [
            "~/Library/Caches/Homebrew/downloads/abc--wget-1.24.5.arm64_sequoia.bottle.tar.gz",
            "~/Library/Caches/Homebrew/Cask/firefox--133.0.dmg",
        ],
        leaves: ["/opt/homebrew/Cellar/wget/1.24.5/bin/wget"],
        yields: ["~/Library/Logs/Homebrew/wget/01.configure": "logs.user"]
    ),
    RuleFixture(
        "dev.swiftpm.cache",
        claims: ["~/Library/Caches/org.swift.swiftpm/repositories/swift-argument-parser-abc/HEAD"],
        leaves: [
            "~/Library/org.swift.swiftpm/security/fingerprints/swift-argument-parser.json",
            "~/Library/org.swift.swiftpm/configuration/mirrors.json",
        ]
    ),
    RuleFixture(
        "dev.npm.cache",
        claims: ["~/.npm/_cacache/content-v2/sha512/ab/cd/ef"],
        leaves: ["~/.npmrc", "~/.npm/_npx/abc/package.json"],
        yields: ["~/.npm/_logs/2026-12-01T10_00_00_000Z-debug-0.log": "dev.npm.logs"]
    ),
    RuleFixture(
        "dev.yarn.cache",
        claims: ["~/Library/Caches/Yarn/v6/npm-left-pad-1.3.0-abc/node_modules/left-pad/package.json"],
        leaves: ["~/.yarnrc"]
    ),
    RuleFixture(
        "dev.pip.cache",
        claims: ["~/Library/Caches/pip/http-v2/a/b/c/abcdef.body"],
        leaves: ["~/Library/Application Support/pip/pip.conf", "~/.pip/pip.conf"]
    ),
    RuleFixture(
        "dev.cocoapods.cache",
        claims: ["~/Library/Caches/CocoaPods/Pods/Release/Alamofire/5.9.0-abc/Source/Session.swift"],
        leaves: ["~/.cocoapods/repos/trunk/Specs/a/b/c/Alamofire/5.9.0/Alamofire.podspec.json"]
    ),
    RuleFixture(
        "dev.pnpm.store",
        claims: ["~/Library/pnpm/store/v10/files/ab/cdef"],
        leaves: ["~/Library/pnpm/global/5/node_modules/typescript/package.json", "~/Library/pnpm/pnpm"]
    ),
    RuleFixture(
        "dev.yarn.berryCache",
        claims: ["~/.yarn/berry/cache/left-pad-npm-1.3.0-abc.zip"],
        leaves: ["~/.yarnrc.yml"]
    ),
    RuleFixture(
        "dev.bun.cache",
        claims: ["~/.bun/install/cache/react@19.0.0@@@1/package.json"],
        leaves: ["~/.bun/bin/bun", "~/.bun/install/global/node_modules/typescript/package.json"]
    ),
    RuleFixture(
        "dev.rust.cargoRegistry",
        claims: [
            "~/.cargo/registry/cache/index.crates.io-abc/serde-1.0.215.crate",
            "~/.cargo/registry/src/index.crates.io-abc/serde-1.0.215/src/lib.rs",
        ],
        leaves: ["~/.cargo/bin/cargo", "~/.cargo/credentials.toml", "~/.cargo/config.toml"]
    ),
    RuleFixture(
        "dev.gradle.caches",
        claims: [
            "~/.gradle/caches/modules-2/files-2.1/com.google.guava/guava/33.0/abc/guava-33.0.jar",
            "~/.gradle/wrapper/dists/gradle-8.10-bin/abc/gradle-8.10.zip",
        ],
        leaves: ["~/.gradle/gradle.properties", "~/.gradle/init.d/repositories.gradle"]
    ),
    RuleFixture(
        "dev.maven.repository",
        claims: ["~/.m2/repository/org/apache/commons/commons-lang3/3.14.0/commons-lang3-3.14.0.jar"],
        leaves: ["~/.m2/settings.xml", "~/.m2/settings-security.xml"]
    ),
    RuleFixture(
        "dev.android.systemImages",
        claims: ["~/Library/Android/sdk/system-images/android-35/google_apis/arm64-v8a/system.img"],
        leaves: ["~/.android/avd/Pixel_8.avd/userdata-qemu.img", "~/Library/Android/sdk/platform-tools/adb"]
    ),
    RuleFixture(
        "dev.playwright.browsers",
        claims: ["~/Library/Caches/ms-playwright/chromium-1148/chrome-mac/Chromium.app/Contents/Info.plist"],
        yields: ["~/Library/Caches/ms-playwright-go/1.50.0/package/cli.js": "apps.caches"]
    ),
    RuleFixture(
        "ai.huggingface.models",
        claims: [
            "~/.cache/huggingface/hub/models--meta-llama--Llama-3.2-1B/blobs/0123abcd",
            "~/.cache/huggingface/datasets/squad/plain_text/0.0.0/abc/squad-train.arrow",
            "~/.cache/huggingface/xet/https___cas_serv-abc/shard-cache/x.mdb",
        ],
        // The sign-in token and settings Hugging Face keeps in the same folder aren't models.
        leaves: [
            "~/.cache/huggingface/token",
            "~/.cache/huggingface/stored_tokens",
            "~/.cache/huggingface/accelerate/default_config.yaml",
        ]
    ),
    RuleFixture(
        "ai.ollama.models",
        claims: ["~/.ollama/models/blobs/sha256-abc", "~/.ollama/models/manifests/registry.ollama.ai/library/llama3.2/latest"],
        leaves: ["~/.ollama/id_ed25519", "~/.ollama/history"]
    ),
    RuleFixture(
        "apple.deviceUpdates",
        claims: ["~/Library/iTunes/iPhone Software Updates/iPhone17,1_26.1_23B85_Restore.ipsw"],
        leaves: ["~/Library/Application Support/MobileSync/Backup/00008140-000A/Info.plist"]
    ),
    RuleFixture(
        "tools.cache.hidden",
        claims: ["~/.cache/uv/archive-v0/abc/lib.py", "~/.cache/pre-commit/repo1234/.pre-commit-hooks.yaml"],
        leaves: ["~/.cache/huggingface/token", "~/.config/gh/hosts.yml"],
        yields: ["~/.cache/huggingface/hub/models--gpt2/blobs/abc": "ai.huggingface.models"]
    ),
    RuleFixture(
        "logs.user.crashReports",
        claims: [Item("~/Library/Logs/DiagnosticReports/Raker-2026-10-01-101010.ips", untouched: 60)],
        // A recent report is kept for troubleshooting, and the general log rule leaves the folder alone.
        leaves: [Item("~/Library/Logs/DiagnosticReports/Raker-2026-12-07-101010.ips", untouched: 2),
                 Item("~/Library/Logs/DiagnosticReports/Retired/Raker-2026-11-28-101010.ips", untouched: 10)]
    ),
    RuleFixture(
        "dev.npm.logs",
        claims: ["~/.npm/_logs/2026-12-01T10_00_00_000Z-debug-0.log"],
        leaves: ["~/.npmrc"]
    ),
    RuleFixture(
        "logs.user",
        claims: [Item("~/Library/Logs/com.example.App/app.log", untouched: 10)],
        leaves: [Item("~/Library/Logs/com.example.Active/app.log", untouched: 2)]
    ),
    RuleFixture(
        "temporary.user",
        claims: [Item("$DARWIN_USER_TEMP_DIR/download-abc.tmp", untouched: 4), Item("/private/tmp/build-123/main.o", untouched: 4)],
        leaves: [
            Item("$DARWIN_USER_TEMP_DIR/in-use.sock", untouched: 1),
            Item("/private/tmp/shared-by-another-user.txt", untouched: 30, ownedByUser: false),
        ]
    ),
    RuleFixture(
        "macos.caches",
        claims: ["~/Library/Caches/com.apple.Safari/WebKitCache/Version 16/Records/x"],
        yields: ["~/Library/Caches/com.example.App/data.bin": "apps.caches"]
    ),
    RuleFixture(
        "apps.caches",
        claims: ["~/Library/Caches/com.example.App/data.bin", "~/Library/Caches/com.spotify.client/Data/a/b.file"],
        // A Photos library someone moved into Caches is app data, never a cache.
        leaves: ["~/Library/Caches/Old.photoslibrary/database/Photos.sqlite"],
        yields: [
            "~/Library/Caches/com.apple.Safari/WebKitCache/x": "macos.caches",
            "~/Library/Caches/Google/Chrome/Default/Cache/Cache_Data/f_000002": "browser.chrome.cache",
            "~/Library/Caches/Homebrew/downloads/abc--git-2.47.0.bottle.tar.gz": "dev.homebrew.downloads",
        ]
    ),
]

/// The rule that lists `item`, worked out the way `RuleScanner` scans: rules in the pack's order,
/// and the first one that reaches the item takes it. A target reaches an item when the item is,
/// or is inside, what the target lists: the match itself for `item`, each thing inside the
/// matched folder for `contents`. That listed name must not be excluded, everything in it must
/// be older than the target's age limit, the person must own it when the target asks, and the
/// safety policy must let rules target it.
private func claimant(of item: Item, in pack: RulePack, policy: SafetyPolicy) -> String? {
    guard let path = PathPattern.expand(item.path, in: environment) else { return nil }
    let components = path.split(separator: "/")
    for rule in pack.activeRules {
        for target in rule.targets {
            guard let pattern = PathPattern.expand(target.path, in: environment)?.split(separator: "/") else { continue }
            let depth = pattern.count + (target.scope == .contents ? 1 : 0)
            guard components.count >= depth, depth > 0,
                  zip(pattern, components).allSatisfy({ PathPattern.matches($0, String($1)) })
            else { continue }
            let listed = components.prefix(depth)
            let name = String(components[depth - 1])
            if target.exclude.contains(where: { PathPattern.matches(Substring($0), name) }) { continue }
            if let days = target.olderThanDays, item.untouched <= days { continue }
            if target.onlyOwnedByUser, !item.ownedByUser { continue }
            guard policy.evaluate("/" + listed.joined(separator: "/")).permitsRules else { continue }
            return rule.id
        }
    }
    return nil
}

@Suite("Rule fixtures, in the baseline pack")
struct BaselineFixtureTests {
    private let pack: RulePack
    private let policy: SafetyPolicy

    init() throws {
        pack = try RulePackLoader.baseline()
        policy = SafetyPolicy(homeDirectory: environment.home, managedData: pack.managedData(in: environment))
    }

    @Test("Every rule has an item it lists and one beside it that it leaves, and every fixture names a rule")
    func everyRuleHasFixtures() {
        let ids = pack.rules.map(\.id)
        let named = fixtures.map(\.rule)
        #expect(Set(named).count == named.count, "a rule has two fixture entries")
        for id in ids where !named.contains(id) {
            Issue.record("Rule \(id) has no fixtures: add an item it lists and one beside it that it must leave")
        }
        for fixture in fixtures {
            #expect(ids.contains(fixture.rule), "\(fixture.rule) isn't a rule of the pack")
            #expect(!fixture.claims.isEmpty, "\(fixture.rule) needs an item it lists")
            #expect(!fixture.leaves.isEmpty || !fixture.yields.isEmpty, "\(fixture.rule) needs an item it leaves")
            for other in fixture.yields.values {
                #expect(ids.contains(other) && other != fixture.rule, "\(fixture.rule) yields to \(other)")
            }
        }
    }

    @Test("Each rule lists its fixtures, and leaves what's beside them to no rule or to the rule named")
    func fixturesMatch() {
        for fixture in fixtures {
            for item in fixture.claims {
                let found = claimant(of: item, in: pack, policy: policy)
                #expect(found == fixture.rule, "\(item) should be listed by \(fixture.rule), not \(found ?? "no rule")")
            }
            for item in fixture.leaves {
                let found = claimant(of: item, in: pack, policy: policy)
                #expect(found == nil, "\(item) must be left alone, but \(found ?? "") lists it")
            }
            for (path, other) in fixture.yields {
                let found = claimant(of: Item(path), in: pack, policy: policy)
                #expect(found == other, "\(path) belongs to \(other), not \(found ?? "no rule")")
            }
        }
    }

    @Test("Every target of every rule reaches something no earlier rule takes")
    func everyTargetReachesItsOwn() throws {
        for rule in pack.activeRules {
            for target in rule.targets {
                let expanded = try #require(PathPattern.expand(target.path, in: environment))
                var sample: [String] = []
                for component in expanded.split(separator: "/") {
                    let name = component.replacingOccurrences(of: "*", with: "raker-sample").replacingOccurrences(of: "?", with: "x")
                    #expect(PathPattern.matches(component, name), "\(rule.id): no sample name for \(component)")
                    sample.append(name)
                }
                if target.scope == .contents { sample.append("raker-sample") }
                let item = Item("/" + sample.joined(separator: "/"), untouched: (target.olderThanDays ?? 0) + 1)
                let found = claimant(of: item, in: pack, policy: policy)
                #expect(found == rule.id, "\(rule.id)'s target \(target.path) reaches \(item), which \(found ?? "no rule") lists")
            }
        }
    }
}
