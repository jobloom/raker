import Testing
@testable import SafetyPolicy

@Suite("PathCanonicalizer")
struct PathCanonicalizerTests {
    @Test("Resolves dot segments and repeated separators without touching the disk")
    func lexicalResolution() {
        #expect(PathCanonicalizer.canonicalize("/Users/alex/../alex/./Library//Caches/") == "/Users/alex/Library/Caches")
        #expect(PathCanonicalizer.canonicalize("/../..") == "/")
        #expect(PathCanonicalizer.canonicalize("relative/path") == nil)
    }

    @Test("Maps /var, /tmp, /etc and Data-volume paths to one spelling")
    func aliases() {
        #expect(PathCanonicalizer.canonicalize("/var/folders/x") == "/private/var/folders/x")
        #expect(PathCanonicalizer.canonicalize("/tmp") == "/private/tmp")
        #expect(PathCanonicalizer.canonicalize("/System/Volumes/Data/Users/alex") == "/Users/alex")
        #expect(PathCanonicalizer.canonicalize("/System/Volumes/Data") == "/")
    }

    @Test("Comparison keys ignore case and Unicode normalization")
    func comparisonKey() {
        #expect(PathCanonicalizer.comparisonKey(for: "/SYSTEM/Library") == PathCanonicalizer.comparisonKey(for: "/System/Library"))
        let composed = "/Users/alex/R\u{E9}sum\u{E9}s"
        let decomposed = "/Users/alex/Re\u{301}sume\u{301}s"
        #expect(PathCanonicalizer.comparisonKey(for: composed) == PathCanonicalizer.comparisonKey(for: decomposed))
    }
}

@Suite("SafetyPolicy")
struct SafetyPolicyTests {
    let policy = SafetyPolicy(
        homeDirectory: "/Users/alex",
        exclusions: ["/Users/alex/Library/Caches/Keep Me"],
        lockedOriginals: ["/Users/alex/Pictures/Originals"]
    )

    @Test("Device backups, and the folders holding them, are only ever the person's choice, never a rule's", arguments: [
        "/Users/alex/Library/Application Support/MobileSync",
        "/Users/alex/Library/Application Support/MobileSync/Backup",
        "/Users/alex/Library/Application Support/MobileSync/Backup/00008120-000A1B2C3D4E5F60",
        "/Users/alex/Library/Application Support/MobileSync/Backup/00008120-000A1B2C3D4E5F60/Info.plist",
        "/Users/alex/Library/Application Support/MobileSync/Backup/00008120-000A1B2C3D4E5F60-20251010-101010/a0/a0cafe",
        "/USERS/ALEX/library/application support/mobilesync/BACKUP/x",
        "/System/Volumes/Data/Users/alex/Library/Application Support/MobileSync/Backup/x",
        "/Users/alex/Library/Application Support/MobileSync/Backup/../Backup/x",
    ])
    func deviceBackups(path: String) {
        #expect(policy.evaluate(path) == .selectionOnly(.deviceBackups), "\(path)")
        #expect(!policy.evaluate(path).permitsRules)
        #expect(policy.evaluate(path).permitsUserSelection)
    }

    @Test("Folders beside the device backups keep the Library's own verdict", arguments: [
        "/Users/alex/Library/Application Support/MobileSyncOld/Backup/x",
        "/Users/alex/Library/Application Support/MobileSync Extras",
        "/Users/alex/Library/Application Support/com.apple.MobileSync",
        "/Users/alex/Library/iTunes/iPhone Software Updates/iPhone15,2_17.1_21B74_Restore.ipsw",
    ])
    func besideDeviceBackups(path: String) {
        #expect(policy.evaluate(path) == .allowed, "\(path)")
    }

    @Test("System locations are never removable, however they're spelled", arguments: [
        "/System/Library/Fonts",
        "/SYSTEM/library",
        "/usr/bin/ls",
        "/bin",
        "/var/db/receipts",
        "/private/var/vm/swapfile0",
        "/Library/Caches/../../System/Library",
        "/Users/alex/Library/Caches/../../../../System",
        "/System/Volumes/Data/private/var/db",
    ])
    func systemLocations(path: String) {
        #expect(policy.evaluate(path) == .denied(.systemLocation))
    }

    @Test("The root's other folders are macOS's, as the whole-disk scan shows them, and nothing can choose them", arguments: [
        "/System/Volumes/Data/MobileSoftwareUpdate",
        "/System/Volumes/Data/mnt",
        "/System/Volumes/Data/sw",
        "/System/Volumes/Data/.PreviousSystemInformation/SystemVersion.plist",
        "/System/Volumes/Data/.TemporaryItems",
        "/System/Volumes/Data/.exclave/catalogue",
        "/System/Volumes/Data/home",
        "/mnt/disk",
        "/pkg",
        "/AppleInternal/Library",
        "/nix/store/abc-hello",
    ])
    func folderOfTheRoot(path: String) {
        #expect(policy.evaluate(path) == .denied(.systemLocation))
        #expect(!policy.evaluate(path).permitsUserSelection)
    }

    @Test("The root's folders people use stay as they were")
    func foldersPeopleUse() {
        #expect(policy.evaluate("/Library/Caches/com.example.App") == .allowed)
        #expect(policy.evaluate("/System/Volumes/Data/Library/Caches/com.example.App") == .allowed)
        #expect(policy.evaluate("/private/tmp/build") == .allowed)
        #expect(policy.evaluate("/tmp/build") == .allowed)
        #expect(policy.evaluate("/opt/homebrew/Cellar/old") == .allowed)
        #expect(policy.evaluate("/usr/local/Cellar/old") == .allowed)
        #expect(policy.evaluate("/Applications/Old.app") == .selectionOnly(.installedApps))
        #expect(policy.evaluate("/Users/Shared/Installers/old.dmg") == .selectionOnly(.personalFiles))
        #expect(policy.evaluate("/Volumes/Backup/old.dmg") == .selectionOnly(.personalFiles))
        // A home folder anywhere keeps its own rules.
        let networkHome = SafetyPolicy(homeDirectory: "/Network/Users/alex")
        #expect(networkHome.evaluate("/Network/Users/alex/Downloads/old.dmg") == .selectionOnly(.personalFiles))
        #expect(networkHome.evaluate("/Network/Users/alex/Library/Caches/com.example.App") == .allowed)
    }

    @Test("Roots and container folders can't be removed themselves", arguments: [
        ("/", SafetyPolicy.Reason.volumeRoot),
        ("/System/Volumes/Data", .volumeRoot),
        ("/Volumes/Backup", .volumeRoot),
        ("/Applications", .protectedFolder),
        ("/Users", .protectedFolder),
        ("/Users/alex", .protectedFolder),
        ("/Users/alex/Documents", .protectedFolder),
        ("/Users/alex/Library", .protectedFolder),
        ("/Users/alex/Library/Caches", .protectedFolder),
        ("/Users/alex/.Trash", .protectedFolder),
    ])
    func protectedFolders(path: String, reason: SafetyPolicy.Reason) {
        #expect(policy.evaluate(path) == .denied(reason))
    }

    @Test("Credentials, app databases and other users' data are never removable")
    func sensitiveData() {
        #expect(policy.evaluate("/Users/alex/Library/Keychains/login.keychain-db") == .denied(.credentials))
        #expect(policy.evaluate("/Users/alex/.ssh/id_ed25519") == .denied(.credentials))
        #expect(policy.evaluate("/Users/alex/Library/Messages/chat.db") == .denied(.appDatabases))
        #expect(policy.evaluate("/Users/alex/Library/Mail/V10/MailData") == .denied(.appDatabases))
        #expect(policy.evaluate("/Users/sam/Library/Caches/x") == .denied(.otherUserData))
        #expect(policy.evaluate("/Users/alex/Pictures/Photos Library.photoslibrary/database/Photos.sqlite")
            == .denied(.photosLibraryInternals))
    }

    @Test("Personal files need an explicit selection")
    func personalFiles() {
        #expect(policy.evaluate("/Users/alex/Documents/report.pdf") == .selectionOnly(.personalFiles))
        #expect(policy.evaluate("/Users/alex/Downloads/Installer.dmg") == .selectionOnly(.personalFiles))
        #expect(policy.evaluate("/Users/alex/.Trash/old.zip") == .selectionOnly(.personalFiles))
        #expect(policy.evaluate("/Users/alex/Pictures/Photos Library.photoslibrary") == .selectionOnly(.personalFiles))
        #expect(policy.evaluate("/Volumes/Backup/movie.mov") == .selectionOnly(.personalFiles))
        #expect(policy.evaluate("/Applications/Example.app") == .selectionOnly(.installedApps))
        #expect(policy.evaluate("/Users/alex/go/src/server/main.go") == .selectionOnly(.personalFiles))
        #expect(policy.evaluate("/Users/alex/go/pkg") == .selectionOnly(.personalFiles))
        #expect(policy.evaluate("/Users/alex/Library/Mobile Documents/com~apple~CloudDocs/a.txt")
            == .selectionOnly(.syncedFolder))
    }

    @Test("Default folders of sync clients count as synced", arguments: [
        "/Users/alex/Dropbox", "/Users/alex/Dropbox/Photos/a.jpg", "/Users/alex/Dropbox (Personal)/a.jpg",
        "/Users/alex/Dropbox (Acme Inc)/Plans/b.pdf", "/Users/alex/OneDrive/c.docx", "/Users/alex/OneDrive - Acme/d.xlsx",
        "/Users/alex/Google Drive/e.txt", "/Users/alex/DROPBOX/f.txt", "/Users/alex/Box/Shared/g.pdf",
        "/Users/alex/Box Sync/h.key", "/Users/alex/Creative Cloud Files/i.psd",
        "/Users/alex/Creative Cloud Files Personal Account alex@example.com 0123ABCD@AdobeID/j.ai",
    ])
    func legacySyncFolders(path: String) {
        #expect(policy.evaluate(path) == .selectionOnly(.syncedFolder))
    }

    @Test("Folders that only resemble sync folders stay personal", arguments: [
        "/Users/alex/Dropbox Backup/a.jpg", "/Users/alex/Documents/Dropbox/b.jpg", "/Users/alex/OneDriveOld/c.docx",
        "/Users/alex/Google Drive Export/d.txt", "/Users/alex/Boxes/e.txt", "/Users/alex/Box Office/f.mov",
        "/Users/alex/Creative Cloud/g.psd", "/Users/alex/Creative Cloud Files.zip",
    ])
    func lookalikeFolders(path: String) {
        #expect(policy.evaluate(path) == .selectionOnly(.personalFiles))
    }

    @Test("App caches and temporary folders may be targeted by rules")
    func ruleTargets() {
        #expect(policy.evaluate("/Users/alex/Library/Caches/com.example.app") == .allowed)
        #expect(policy.evaluate("/System/Volumes/Data/Users/alex/Library/Caches/com.example.app") == .allowed)
        #expect(policy.evaluate("/Users/alex/.npm/_cacache") == .allowed)
        #expect(policy.evaluate("/Users/alex/go/pkg/mod") == .allowed)
        #expect(policy.evaluate("/Users/alex/go/pkg/mod/github.com/x/y@v1.0.0") == .allowed)
        #expect(policy.evaluate("/var/folders/xy/abc/C/com.example.app") == .allowed)
        #expect(policy.evaluate("/Library/Caches/com.example.helper") == .allowed)
        #expect(policy.evaluate("/usr/local/Homebrew/Library/Taps/cache") == .allowed)
    }

    @Test("User exclusions and locked originals win over everything")
    func userRules() {
        #expect(policy.evaluate("/Users/alex/Library/Caches/Keep Me/data") == .denied(.userExcluded))
        #expect(policy.evaluate("/users/ALEX/library/caches/keep me") == .denied(.userExcluded))
        #expect(policy.evaluate("/Users/alex/Pictures/Originals/IMG_0001.HEIC") == .denied(.lockedOriginal))
    }

    @Test("Relative paths are refused")
    func relativePaths() {
        #expect(policy.evaluate("Library/Caches") == .denied(.notAbsolute))
        #expect(policy.evaluate("") == .denied(.notAbsolute))
    }

    @Test("Verdict helpers")
    func verdictHelpers() {
        #expect(SafetyPolicy.Verdict.allowed.permitsRules)
        #expect(!SafetyPolicy.Verdict.selectionOnly(.personalFiles).permitsRules)
        #expect(SafetyPolicy.Verdict.selectionOnly(.personalFiles).permitsUserSelection)
        #expect(!SafetyPolicy.Verdict.denied(.credentials).permitsUserSelection)
    }
}
