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

/// For each entry of the baseline pack's list of data apps manage: paths it must protect, and
/// paths beside them it must leave alone. Every entry needs both.
private let fixtures: [String: (managed: [String], notManaged: [String])] = [
    "trice.library": (
        ["~/Library/Containers/com.jobloom.trice/Data/Library/Application Support/Trice/library.json",
         "~/Library/Containers/com.jobloom.trice/Data/Library/Application Support/Trice/Media/clip.mp4"],
        ["~/Library/Containers/com.jobloom.trice/Data/Library/Caches/thumbnails/a.jpg",
         "~/Library/Application Support/Trice/library.json"]
    ),
    "gosmos.progress": (
        ["~/Library/Application Support/Gosmos/learner.sqlite", "~/Library/Application Support/Gosmos/learner.sqlite-wal",
         "~/Library/Application Support/Gosmos/learner.sqlite-shm"],
        ["~/Library/Application Support/Gosmos/Logs/today.log", "~/Library/Application Support/Gosmos2/learner.sqlite"]
    ),
    "raker.history": (
        ["~/Library/Application Support/app.raker/raker.sqlite", "~/Library/Application Support/app.raker/Snapshots/a.rks"],
        ["~/Library/Application Support/app.rakers/raker.sqlite", "~/Library/Caches/app.raker.dev/x"]
    ),
    "photos.library": (
        ["~/Pictures/Photos Library.photoslibrary", "/Volumes/Archive/Family.photoslibrary"],
        ["~/Pictures/photoslibrary.jpg", "~/Pictures/Exports/IMG_0001.heic"]
    ),
    "music.library": (
        ["~/Music/Music/Media.localized/Music/Artist/Album/01 Song.m4a", "~/Music/Music/Music Library.musiclibrary",
         "~/Music/iTunes/iTunes Library.itl"],
        ["~/Music/Mixes/set.mp3", "~/Music/Musicals/cast.m4a"]
    ),
    "tv.library": (
        ["~/Movies/TV/Media.localized/Movies/Film.m4v", "~/Movies/TV/TV Library.tvlibrary"],
        ["~/Movies/Holiday.mov", "~/Movies/TV Shows Export/e1.mp4"]
    ),
    "imovie.library": (["~/Movies/iMovie Library.imovielibrary"], ["~/Movies/iMovie Export.mp4"]),
    "finalcut.library": (["~/Movies/Wedding.fcpbundle"], ["~/Movies/Wedding.mov"]),
    "logic.project": (["~/Music/Logic/Song.logicx"], ["~/Music/Logic/Song.aif"]),
    "lightroom.catalog": (
        ["~/Pictures/Lightroom/Catalog.lrcat", "~/Pictures/Lightroom/Catalog Previews.lrdata",
         "~/Pictures/Lightroom/Catalog.lrcat-data", "~/Pictures/Lightroom/Catalog.lrcat-wal"],
        ["~/Pictures/Lightroom/Export/IMG_1.jpg", "~/Pictures/Lightroom/Catalog.lrcat.zip"]
    ),
    "mail.data": (
        ["~/Library/Mail/V10/MailData/Envelope Index",
         "~/Library/Containers/com.apple.mail/Data/Library/Mail Downloads/a.pdf"],
        ["~/Library/Caches/com.apple.mail/x"]
    ),
    "messages.history": (
        ["~/Library/Messages/chat.db", "~/Library/Containers/com.apple.MobileSMS/Data/x"],
        ["~/Library/Caches/com.apple.Messages/x"]
    ),
]

@Suite("Data apps manage, in the baseline pack")
struct ManagedDataFixtureTests {
    private func expand(_ path: String) -> String {
        PathPattern.expand(path, in: environment) ?? path
    }

    @Test("Every entry has fixtures, and every fixture an entry")
    func everyEntryHasFixtures() throws {
        let pack = try RulePackLoader.baseline()
        #expect(Set(pack.managedData.map(\.id)) == Set(fixtures.keys))
        for (id, fixture) in fixtures {
            #expect(!fixture.managed.isEmpty && !fixture.notManaged.isEmpty, "\(id)")
        }
    }

    @Test("Each entry protects its fixtures, and nothing beside them")
    func fixturesMatch() throws {
        let pack = try RulePackLoader.baseline()
        let policy = SafetyPolicy(homeDirectory: environment.home, managedData: pack.managedData(in: environment))
        for (id, fixture) in fixtures {
            for path in fixture.managed.map(expand) {
                #expect(policy.managedLocation(of: path)?.id == id, "\(path) should be \(id)")
                #expect(!policy.evaluate(path).permitsRules, "\(path) must never be a rule's target")
            }
            for path in fixture.notManaged.map(expand) {
                #expect(policy.managedLocation(of: path) == nil, "\(path) isn't \(id)")
            }
        }
    }

    @Test("Every entry names its app, explains itself, and says how to tell when its app runs")
    func entriesExplainThemselves() throws {
        for entry in try RulePackLoader.baseline().managedData {
            #expect(!entry.title.isEmpty && !entry.app.isEmpty, "\(entry.id)")
            #expect(entry.explanation.hasSuffix("."), "\(entry.id)")
            #expect(!entry.bundleIDs.isEmpty, "\(entry.id) needs a bundle ID")
        }
    }

    @Test("Validation refuses a rule that could reach app data, and an entry that protects nothing")
    func validation() throws {
        let baseline = try RulePackLoader.baseline()
        let reaching = RulePack(version: "test", rules: [
            Rule(id: "too.wide", title: "t", explanation: "e", ifRemoved: "i", category: "caches", safety: .regenerable,
                 targets: [RuleTarget(path: "~/Library/Containers/*/Data/Library/Application Support", scope: .contents)]),
        ], managedData: baseline.managedData)
        #expect(throws: RulePackError.self) { try RulePackLoader.validate(reaching, environment: environment) }

        // A folder, or a wildcard, that holds a listed location could reach it too.
        for target in [RuleTarget(path: "~/Library/Application Support/Gosmos", scope: .contents),
                       RuleTarget(path: "~/Library/Application Support/*", scope: .item),
                       RuleTarget(path: "~/Music/*", scope: .item)] {
            let pack = RulePack(version: "test", rules: [
                Rule(id: "holder", title: "t", explanation: "e", ifRemoved: "i", category: "caches", safety: .regenerable,
                     targets: [target]),
            ], managedData: baseline.managedData)
            #expect(throws: RulePackError.self, "\(target.path)") { try RulePackLoader.validate(pack, environment: environment) }
        }

        for broken in [
            ManagedLocation(id: "empty", title: "t", app: "A", explanation: "e."),
            ManagedLocation(id: "dotted", title: "t", app: "A", extensions: ["photos.library"], explanation: "e."),
            ManagedLocation(id: "unknown", title: "t", app: "A", paths: ["$NOPE/x"], explanation: "e."),
        ] {
            let pack = RulePack(version: "test", rules: [], managedData: [broken])
            #expect(throws: RulePackError.self, "\(broken.id)") { try RulePackLoader.validate(pack, environment: environment) }
        }
    }

    @Test("Expanding the list resolves ~ for the policy")
    func expansion() throws {
        let trice = try #require(try RulePackLoader.baseline().managedData(in: environment).first { $0.id == "trice.library" })
        #expect(trice.paths == ["/Users/alex/Library/Containers/com.jobloom.trice/Data/Library/Application Support/Trice"])
    }
}
