import Testing
@testable import SafetyPolicy

private let home = "/Users/alex"
private let triceLibrary = "/Users/alex/Library/Containers/com.jobloom.trice/Data/Library/Application Support/Trice"

private let list = [
    ManagedLocation(id: "trice.library", title: "Trice's library", app: "Trice", bundleIDs: ["com.jobloom.trice"],
                    paths: [triceLibrary], explanation: "Trice's videos and music."),
    ManagedLocation(id: "gosmos.progress", title: "Gosmos's learning progress", app: "Gosmos", bundleIDs: ["app.gosmos.Gosmos"],
                    paths: ["/Users/alex/Library/Application Support/Gosmos/learner.sqlite*"], explanation: "Progress."),
    ManagedLocation(id: "photos.library", title: "Photos library", app: "Photos", bundleIDs: ["com.apple.Photos"],
                    extensions: ["photoslibrary"], explanation: "Photos."),
    ManagedLocation(id: "logic.project", title: "Logic Pro project", app: "Logic Pro", bundleIDs: ["com.apple.logic10"],
                    extensions: ["logicx"], explanation: "A project."),
    ManagedLocation(id: "lightroom.catalog", title: "Lightroom Classic catalog", app: "Lightroom Classic",
                    extensions: [".lrcat", "lrdata"], explanation: "A catalog."),
    ManagedLocation(id: "mail.data", title: "Mail data", app: "Mail", bundleIDs: ["com.apple.mail"],
                    paths: ["/Users/alex/Library/Mail", "/Users/alex/Library/Containers/com.apple.mail"], explanation: "Mail."),
]

@Suite("Data apps manage")
struct ManagedDataTests {
    let policy = SafetyPolicy(homeDirectory: home, managedData: list)

    @Test("In a sandbox, only Library/Caches and tmp may count as cache or temporary")
    func sandboxes() throws {
        let container = "/Users/alex/Library/Containers/com.example.App"
        #expect(policy.evaluate(container + "/Data/Library/Caches") == .allowed)
        #expect(policy.evaluate(container + "/Data/Library/Caches/images/a.png") == .allowed)
        #expect(policy.evaluate(container + "/Data/tmp/upload.part") == .allowed)
        #expect(policy.evaluate("/Users/alex/Library/Group Containers/group.com.example/Library/Caches/x") == .allowed)
        for path in [
            container, container + "/Data", container + "/Data/Library",
            container + "/Data/Library/Application Support/library.sqlite",
            container + "/Data/Documents/notes.txt", container + "/Data/Library/Preferences/com.example.App.plist",
            container + "/Data/Library/CachesBackup/a", container + "/Data/tmpfiles/b",
            "/Users/alex/Library/Group Containers/group.com.example", "/Users/alex/Library/Group Containers/group.com.example/Shared/data.db",
        ] {
            #expect(policy.evaluate(path) == .selectionOnly(.managedByApp), "\(path)")
        }
        // The list isn't needed for that: sandboxes are known in code.
        #expect(SafetyPolicy(homeDirectory: home).evaluate(container + "/Data/Documents/notes.txt") == .selectionOnly(.managedByApp))

        let owner = try #require(policy.managedLocation(of: "/users/ALEX/library/containers/com.example.App/Data/Documents/notes.txt"))
        #expect(owner.app == "com.example.App")
        #expect(owner.bundleIDs == ["com.example.App"])
        #expect(owner.paths == ["/users/ALEX/library/containers/com.example.App"])
        #expect(policy.managedLocation(of: container + "/Data/Library/Caches/images") == nil)
        let group = try #require(policy.managedLocation(of: "/Users/alex/Library/Group Containers/group.com.example/Shared/data.db"))
        #expect(group.app == "group.com.example")
        #expect(group.bundleIDs.isEmpty)
    }

    @Test("Listed locations, what's inside them, and folders that hold them")
    func listed() {
        #expect(policy.managedLocation(of: triceLibrary + "/Media/clip.mp4")?.id == "trice.library")
        #expect(policy.managedLocation(of: triceLibrary + "/library.json")?.id == "trice.library")
        // The container holds the library, so it's named after it.
        #expect(policy.managedLocation(of: "/Users/alex/Library/Containers/com.jobloom.trice")?.id == "trice.library")
        // The container's caches are cache, the library's neighbors sandbox data.
        #expect(policy.managedLocation(of: "/Users/alex/Library/Containers/com.jobloom.trice/Data/Library/Caches/t.jpg") == nil)
        #expect(policy.managedLocation(of: "/Users/alex/Library/Containers/com.jobloom.trice/Data/Library/Preferences/p.plist")?.app
            == "com.jobloom.trice")

        let gosmos = "/Users/alex/Library/Application Support/Gosmos"
        for path in [gosmos + "/learner.sqlite", gosmos + "/learner.sqlite-wal", gosmos + "/LEARNER.sqlite-shm", gosmos] {
            #expect(policy.evaluate(path) == .selectionOnly(.managedByApp), "\(path)")
            #expect(policy.managedLocation(of: path)?.id == "gosmos.progress", "\(path)")
        }
        #expect(policy.evaluate(gosmos + "/Logs/today.log") == .allowed)
        #expect(policy.managedLocation(of: gosmos + "/Logs/today.log") == nil)
    }

    @Test("A library package is one item: what's inside never goes on its own")
    func packages() {
        #expect(policy.evaluate("/Users/alex/Music/Song.logicx") == .selectionOnly(.managedByApp))
        #expect(policy.evaluate("/Users/alex/Music/Song.logicx/Alternatives/000/ProjectData") == .denied(.insideAppLibrary))
        #expect(policy.managedLocation(of: "/Users/alex/Music/Song.logicx/Media/take1.wav")?.id == "logic.project")
        #expect(policy.evaluate("/Volumes/Work/Lightroom/Catalog.lrcat") == .selectionOnly(.managedByApp))
        #expect(policy.evaluate("/Volumes/Work/Lightroom/Catalog Previews.lrdata/0/A/x.lrprev") == .denied(.insideAppLibrary))
        #expect(policy.evaluate("/Users/Shared/Family.photoslibrary") == .selectionOnly(.managedByApp))
        #expect(policy.evaluate("/Users/alex/Pictures/Photos Library.photoslibrary") == .selectionOnly(.managedByApp))
        #expect(policy.evaluate("/Users/alex/Pictures/Photos Library.photoslibrary/originals/A/IMG_0001.heic")
            == .denied(.photosLibraryInternals))
        #expect(policy.isLibraryPackage(named: "Song.LOGICX"))
        #expect(policy.isLibraryPackage(named: "Catalog.lrcat"))
        #expect(!policy.isLibraryPackage(named: "Song.aif"))
        #expect(!policy.isLibraryPackage(named: "logicx"))
        // Rules never reach a package or what's in it.
        #expect(!policy.evaluate("/Users/alex/Library/Caches/Old.photoslibrary").permitsRules)
    }

    @Test("Stronger protections still win over app data")
    func precedence() {
        let strict = SafetyPolicy(homeDirectory: home, exclusions: [triceLibrary + "/Media"],
                                  lockedOriginals: ["/Users/alex/Music/Keep.logicx"], managedData: list)
        #expect(strict.evaluate(triceLibrary + "/Media/clip.mp4") == .denied(.userExcluded))
        #expect(strict.evaluate("/Users/alex/Music/Keep.logicx") == .denied(.lockedOriginal))
        #expect(strict.evaluate("/Users/alex/Library/Mail/V10/MailData/Envelope Index") == .denied(.appDatabases))
        #expect(strict.evaluate("/Users/alex/Library/Mobile Documents/com~apple~CloudDocs/Song.logicx") == .selectionOnly(.syncedFolder))
        #expect(strict.evaluate("/Users/alex/.Trash/Old.photoslibrary") == .selectionOnly(.personalFiles))
        #expect(strict.evaluate("/Users/sam/Pictures/Photos Library.photoslibrary") == .denied(.otherUserData))
        #expect(strict.evaluate("/Users/alex/Library/Containers") == .denied(.protectedFolder))
    }
}
