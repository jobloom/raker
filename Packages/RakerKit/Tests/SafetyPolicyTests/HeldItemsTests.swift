import Testing
@testable import SafetyPolicy

/// Folders holding what the person keeps: what they excluded, their locked originals, and the
/// data apps manage. Removing such a folder would remove what it holds, so the policy refuses the
/// folder itself, wherever the list asking found it.
@Suite("Folders holding what the person keeps")
struct HeldItemsTests {
    let home = "/Users/test"

    var managedData: [ManagedLocation] {
        [
            ManagedLocation(id: "trice.library", title: "Trice's library", app: "Trice", bundleIDs: ["com.jobloom.trice"],
                            paths: [home + "/Library/Containers/com.jobloom.trice/Data/Library/Application Support/Trice"],
                            explanation: "Trice's videos and music."),
            ManagedLocation(id: "gosmos.progress", title: "Gosmos's learning progress", app: "Gosmos",
                            bundleIDs: ["app.gosmos.Gosmos"], paths: [home + "/Library/Application Support/Gosmos/learner.sqlite*"],
                            explanation: "Gosmos's progress."),
            ManagedLocation(id: "music.library", title: "Music library", app: "Music", bundleIDs: ["com.apple.Music"],
                            paths: [home + "/Music/Music"], extensions: ["musiclibrary"], explanation: "Music."),
            ManagedLocation(id: "photos.library", title: "Photos library", app: "Photos", bundleIDs: ["com.apple.Photos"],
                            extensions: ["photoslibrary"], explanation: "Photos."),
        ]
    }

    @Test("A folder holding an excluded file can't be removed, nor any folder around it")
    func excludedFile() {
        let excluded = home + "/Projects/site/.env"
        let policy = SafetyPolicy(homeDirectory: home, exclusions: [excluded])

        #expect(policy.evaluate(excluded) == .denied(.userExcluded))
        #expect(policy.evaluate(home + "/Projects/site") == .denied(.holdsExcludedItem))
        // Nested: every folder on the way holds it.
        #expect(policy.evaluate(home + "/Projects") == .denied(.holdsExcludedItem))
        // What's beside it stays the person's to choose.
        #expect(policy.evaluate(home + "/Projects/site/index.html") == .selectionOnly(.personalFiles))
        #expect(policy.evaluate(home + "/Projects/other") == .selectionOnly(.personalFiles))
        // A folder that only shares the start of the name doesn't hold it.
        #expect(policy.evaluate(home + "/Projects/si") == .selectionOnly(.personalFiles))
        #expect(policy.evaluate(home + "/Projects/site.old") == .selectionOnly(.personalFiles))

        #expect(policy.keptItem(inside: home + "/Projects") == SafetyPolicy.KeptItem(path: excluded, isLockedOriginal: false))
        #expect(policy.keptItem(inside: excluded) == nil)
        #expect(policy.keptItem(inside: home + "/Projects/other") == nil)
        #expect(policy.keptItem(affecting: excluded)?.path == excluded)
        #expect(policy.keptItem(affecting: excluded + "/inside")?.path == excluded)
        #expect(policy.keptItem(affecting: home + "/Projects")?.path == excluded)
        #expect(policy.keptItem(affecting: home + "/Projects/other") == nil)
    }

    @Test("A folder holding a locked original can't be removed either, and the original comes first")
    func lockedOriginal() {
        let original = home + "/Pictures/Scans/2019/receipt.pdf"
        let excluded = home + "/Pictures/Scans/2020"
        let policy = SafetyPolicy(homeDirectory: home, exclusions: [excluded], lockedOriginals: [original])

        #expect(policy.evaluate(original) == .denied(.lockedOriginal))
        #expect(policy.evaluate(home + "/Pictures/Scans/2019") == .denied(.holdsLockedOriginal))
        // A folder holding both is refused for the original, the stronger of the two.
        #expect(policy.evaluate(home + "/Pictures/Scans") == .denied(.holdsLockedOriginal))
        #expect(policy.keptItem(inside: home + "/Pictures/Scans")?.isLockedOriginal == true)
        #expect(policy.evaluate(home + "/Pictures/Scans/2021") == .selectionOnly(.personalFiles))
    }

    @Test("Any spelling of the folder holds what's kept: case, Unicode form, dot segments and the Data volume")
    func spellings() {
        let policy = SafetyPolicy(homeDirectory: home, lockedOriginals: [home + "/Documents/Caf\u{00E9}/menu.pdf"])
        for folder in [
            home + "/Documents/Caf\u{00E9}",
            home + "/Documents/Cafe\u{0301}",
            home + "/DOCUMENTS/CAF\u{00C9}",
            home + "/Documents/./Caf\u{00E9}/",
            home + "/Documents/Other/../Caf\u{00E9}",
            "/System/Volumes/Data" + home + "/Documents/Caf\u{00E9}",
        ] {
            #expect(policy.evaluate(folder) == .denied(.holdsLockedOriginal), "\(folder)")
        }
    }

    @Test("Folders that are refused for their place keep that reason; others that hold something are refused")
    func reasons() {
        let policy = SafetyPolicy(homeDirectory: home, exclusions: [home + "/Library/Caches/com.example.App/keep",
                                                                   home + "/Dropbox/Shared/keep.txt"])
        // The home folder, the Library and Caches are refused whatever they hold.
        #expect(policy.evaluate(home) == .denied(.protectedFolder))
        #expect(policy.evaluate(home + "/Library/Caches") == .denied(.protectedFolder))
        // A cache folder rules could otherwise find is refused for what it holds.
        #expect(policy.evaluate(home + "/Library/Caches/com.example.App") == .denied(.holdsExcludedItem))
        #expect(!policy.evaluate(home + "/Library/Caches/com.example.App").permitsUserSelection)
        #expect(policy.evaluate(home + "/Library/Caches/com.example.App/other").permitsRules)
        // A synced folder holding one is refused outright too.
        #expect(policy.evaluate(home + "/Dropbox/Shared") == .denied(.holdsExcludedItem))
        #expect(policy.evaluate(home + "/Dropbox/Shared/other.txt") == .selectionOnly(.syncedFolder))
    }

    @Test("Without rules, nothing is held")
    func noRules() {
        let policy = SafetyPolicy(homeDirectory: home)
        #expect(policy.keptItems.isEmpty)
        #expect(policy.keptItem(inside: home + "/Projects") == nil)
        #expect(policy.evaluate(home + "/Projects") == .selectionOnly(.personalFiles))
    }

    @Test("A folder holding data an app manages is that app's data, at any depth")
    func heldAppData() {
        let policy = SafetyPolicy(homeDirectory: home, managedData: managedData)
        let trice = home + "/Library/Containers/com.jobloom.trice/Data/Library/Application Support/Trice"
        // Trice's library and every folder on the way to it.
        #expect(policy.managedLocation(of: trice)?.id == "trice.library")
        #expect(policy.managedLocation(of: home + "/Library/Containers/com.jobloom.trice/Data/Library/Application Support")?.id
            == "trice.library")
        // Gosmos's learner.sqlite, and the folder holding it.
        #expect(policy.managedLocation(of: home + "/Library/Application Support/Gosmos/learner.sqlite")?.id == "gosmos.progress")
        #expect(policy.managedLocation(of: home + "/Library/Application Support/Gosmos/learner.sqlite-wal")?.id == "gosmos.progress")
        #expect(policy.managedLocation(of: home + "/Library/Application Support/Gosmos")?.id == "gosmos.progress")
        #expect(policy.evaluate(home + "/Library/Application Support/Gosmos") == .selectionOnly(.managedByApp))
        #expect(!policy.evaluate(home + "/Library/Application Support/Gosmos").permitsRules)
        // The Music library, and Music around it.
        #expect(policy.evaluate(home + "/Music") == .denied(.protectedFolder))
        #expect(policy.evaluate(home + "/Music/Music") == .selectionOnly(.managedByApp))
        #expect(policy.evaluate(home + "/Music/Music/Media/song.m4a") == .selectionOnly(.managedByApp))
        // A Photos or Music library package is one item, wherever it is; inside it, nothing goes alone.
        #expect(policy.evaluate(home + "/Pictures/Old/Family.photoslibrary") == .selectionOnly(.managedByApp))
        #expect(policy.evaluate(home + "/Pictures/Old/Family.photoslibrary/database/Photos.sqlite") == .denied(.photosLibraryInternals))
        #expect(policy.evaluate(home + "/Desktop/Old.musiclibrary/Library.musicdb") == .denied(.insideAppLibrary))
        // Only a folder's contents tell that it holds a library package: the executor and the
        // finders look inside, by name.
        #expect(policy.managedLocation(of: home + "/Pictures/Old") == nil)
        #expect(policy.isLibraryPackage(named: "Family.photoslibrary"))
        #expect(!policy.isLibraryPackage(named: ".photoslibrary"))
    }
}
