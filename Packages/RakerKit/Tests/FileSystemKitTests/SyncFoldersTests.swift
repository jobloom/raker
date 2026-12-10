import Foundation
import SQLite3
import Testing
@testable import FileSystemKit

/// A fake home folder and Library for all users inside a fixture. Nothing counts as a temporary
/// folder, so the fixture, which is in one, is checked like any other place.
private struct SyncHome {
    let tree: FixtureTree

    init() throws {
        tree = try FixtureTree()
        try tree.directory("home")
    }

    var home: String { tree.path + "/home" }

    func path(_ relative: String) -> String { tree.absolute(relative) }

    func folders(temporary: [String] = []) -> SyncFolders {
        SyncFolders(home: home, systemLibrary: tree.path + "/Library", temporaryFolders: temporary)
    }

    func status(_ relative: String, _ folders: SyncFolders? = nil) -> CloudStatus {
        CloudFileProbe(syncFolders: folders ?? self.folders()).status(of: path(relative))
    }

    func write(_ relative: String, _ text: String) throws {
        let url = tree.url(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    func files(_ relatives: String...) throws {
        for relative in relatives { try tree.file(relative, bytes: 100) }
    }
}

private func execute(_ database: OpaquePointer?, _ sql: String) {
    #expect(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK, "\(sql)")
}

@Suite("Sync folders")
struct SyncFoldersTests {
    @Test("Dropbox's folders, wherever info.json puts them, are synced, and so is a folder that holds one")
    func dropbox() throws {
        let fake = try SyncHome()
        defer { fake.tree.remove() }
        try fake.files("Work/Dropbox (Personal)/Plans/a.pdf", "Work/notes.txt", "Archive/Dropbox (Acme)/b.pdf")
        try fake.write("home/.dropbox/info.json", """
            {"personal": {"path": "\(fake.path("Work/Dropbox (Personal)"))", "host": 1, "is_team": false, "subscription_type": "Basic"},
             "business": {"path": "\(fake.path("Archive/Dropbox (Acme)"))", "host": 2, "is_team": true, "subscription_type": "Business"}}
            """)
        #expect(fake.status("Work/Dropbox (Personal)/Plans/a.pdf") == .synced)
        #expect(fake.status("Archive/Dropbox (Acme)/b.pdf") == .synced)
        #expect(fake.status("Work/Dropbox (Personal)") == .synced)
        // Removing the folder Dropbox's folder is in would remove that too.
        #expect(fake.status("Work") == .synced)
        #expect(fake.status("Work/notes.txt") == .local)
        #expect(fake.folders().listing().folders.map(\.client) == [.dropbox, .dropbox])
    }

    @Test("Syncthing's folders, from its settings or its marker, are synced; its template for new folders isn't a folder")
    func syncthing() throws {
        let fake = try SyncHome()
        defer { fake.tree.remove() }
        try fake.files("home/Sync/a.txt", "Shared/Photos/b.jpg", "home/Documents/c.txt", "Other/d.txt",
                       "Elsewhere/Notes/e.md", "Old/f.md", "Plain/g.md")
        try fake.write("home/Library/Application Support/Syncthing/config.xml", """
            <configuration version="37">
                <folder id="default" label="Default Folder" path="~/Sync" type="sendreceive"><device id="ABC"></device></folder>
                <folder id="photos" label="Photos" path="\(fake.path("Shared/Photos"))/" type="sendonly"></folder>
                <defaults><folder id="" label="" path="~" type="sendreceive"></folder></defaults>
            </configuration>
            """)
        try fake.write("home/.config/syncthing/config.xml",
                       #"<configuration><folder id="o" path="\#(fake.path("Other"))"/></configuration>"#)
        try fake.tree.directory("Elsewhere/Notes/.stfolder")
        // Older versions marked a folder with a file.
        try fake.files("Old/.stfolder")

        for synced in ["home/Sync/a.txt", "Shared/Photos/b.jpg", "Other/d.txt", "Elsewhere/Notes/e.md", "Old/f.md", "Elsewhere/Notes"] {
            #expect(fake.status(synced) == .synced, "\(synced)")
        }
        #expect(fake.status("home/Documents/c.txt") == .local)
        #expect(fake.status("Plain/g.md") == .local)
    }

    @Test("Google Drive's folders come from its settings database, a change still in its log included")
    func googleDrive() throws {
        let fake = try SyncHome()
        defer { fake.tree.remove() }
        try fake.files("Projects/Thesis/draft.docx", "Projects/Other/notes.txt", "Mounted/GoogleDrive/My Drive/x.txt", "Later/y.txt")
        try fake.tree.directory("home/Library/Application Support/Google/DriveFS")
        let databasePath = fake.path("home/Library/Application Support/Google/DriveFS/root_preference_sqlite.db")
        var database: OpaquePointer?
        #expect(sqlite3_open(databasePath, &database) == SQLITE_OK)
        // Kept open, as Drive keeps it, so what's written stays in the write-ahead log.
        defer { sqlite3_close(database) }
        execute(database, "PRAGMA journal_mode=WAL")
        execute(database, "CREATE TABLE roots (root_id INTEGER PRIMARY KEY, title TEXT, last_seen_absolute_path TEXT)")
        execute(database, "CREATE TABLE media (media_id TEXT, name TEXT, last_mount_point TEXT)")
        execute(database, "INSERT INTO roots (title, last_seen_absolute_path) VALUES ('Thesis', '\(fake.path("Projects/Thesis"))')")
        execute(database, "INSERT INTO media VALUES ('m', 'Google Drive', '\(fake.path("Mounted/GoogleDrive"))')")

        let folders = fake.folders()
        #expect(fake.status("Projects/Thesis/draft.docx", folders) == .synced)
        #expect(fake.status("Mounted/GoogleDrive/My Drive/x.txt", folders) == .synced)
        #expect(fake.status("Projects/Other/notes.txt", folders) == .local)
        #expect(fake.status("Later/y.txt", folders) == .local)

        execute(database, "INSERT INTO roots (title, last_seen_absolute_path) VALUES ('Later', '\(fake.path("Later"))')")
        #expect(fake.status("Later/y.txt", folders) == .synced)
        #expect(folders.listing().unreadable.isEmpty)
    }

    @Test("Box Sync's folder, named in the person's or an administrator's preferences, is synced")
    func boxSync() throws {
        let fake = try SyncHome()
        defer { fake.tree.remove() }
        try fake.files("Desktop/Box Sync/a.key", "Team/Box/b.pdf", "Team/c.pdf")
        for (plist, folder) in [("home/Library/Preferences/com.box.sync.plist", "Desktop/Box Sync"),
                                ("Library/Preferences/com.box.sync.plist", "Team/Box")] {
            let data = try PropertyListSerialization.data(fromPropertyList: ["SyncRootFolder": fake.path(folder)],
                                                          format: .xml, options: 0)
            try fake.write(plist, String(decoding: data, as: UTF8.self))
        }
        #expect(fake.status("Desktop/Box Sync/a.key") == .synced)
        #expect(fake.status("Team/Box/b.pdf") == .synced)
        #expect(fake.status("Team/c.pdf") == .local)
    }

    @Test("Dropbox's cache folder and Creative Cloud's folder name mark the folders they sync")
    func markers() throws {
        let fake = try SyncHome()
        defer { fake.tree.remove() }
        let creativeCloud = "Design/Creative Cloud Files Personal Account alex@example.com 0123ABCD@AdobeID"
        try fake.files("Archive/Dropbox/a.txt", "Archive/b.txt", creativeCloud + "/logo.ai", "Design/Creative Cloud Files.zip",
                       "Clients/Creative Cloud Files/c.psd")
        try fake.tree.directory("Archive/Dropbox/.dropbox.cache")
        #expect(fake.status("Archive/Dropbox/a.txt") == .synced)
        #expect(fake.status("Archive/Dropbox") == .synced)
        #expect(fake.status("Archive/b.txt") == .local)
        #expect(fake.status(creativeCloud + "/logo.ai") == .synced)
        #expect(fake.status(creativeCloud) == .synced)
        #expect(fake.status("Clients/Creative Cloud Files/c.psd") == .synced)
        #expect(fake.status("Design/Creative Cloud Files.zip") == .local)
    }

    @Test("An item reached through a link into a cloud folder is synced; the link itself isn't")
    func links() throws {
        let fake = try SyncHome()
        defer { fake.tree.remove() }
        try fake.files("home/Library/CloudStorage/OneDrive-Personal/Report.docx",
                       "home/Library/Mobile Documents/com~apple~CloudDocs/a.txt")
        try fake.tree.directory("Elsewhere")
        // Where OneDrive's folder was before it moved to CloudStorage, OneDrive leaves a link.
        try fake.tree.symlink("Elsewhere/OneDrive", to: fake.path("home/Library/CloudStorage/OneDrive-Personal"))
        #expect(fake.status("Elsewhere/OneDrive/Report.docx") == .synced)
        #expect(fake.status("home/Library/Mobile Documents/com~apple~CloudDocs/a.txt") == .synced)
        #expect(fake.status("Elsewhere/OneDrive") == .local)
        #expect(fake.status("Elsewhere") == .local)
    }

    @Test("Settings that can't be read leave everything outside the temporary folders unknown, which counts as synced")
    func unreadableSettings() throws {
        let fake = try SyncHome()
        defer { fake.tree.remove() }
        try fake.files("Work/a.txt")
        try fake.write("home/.dropbox/info.json", "{\"personal\": ")
        let folders = fake.folders()
        #expect(fake.status("Work/a.txt", folders) == .unknown)
        #expect(CloudFileProbe(syncFolders: folders).mayBeSynced(fake.path("Work/a.txt")))
        #expect(folders.listing().unreadable == [.dropbox])
        // Temporary folders go by markers alone, so they need no settings.
        #expect(fake.status("Work/a.txt", fake.folders(temporary: [fake.tree.path])) == .local)

        try fake.write("home/.dropbox/info.json", #"{"personal": {"path": "/Volumes/Gone/Dropbox"}}"#)
        #expect(fake.status("Work/a.txt", folders) == .local)

        // A Google Drive database without the list of folders it syncs can't say where they are.
        try fake.tree.directory("home/Library/Application Support/Google/DriveFS")
        var database: OpaquePointer?
        let databasePath = fake.path("home/Library/Application Support/Google/DriveFS/root_preference_sqlite.db")
        #expect(sqlite3_open(databasePath, &database) == SQLITE_OK)
        execute(database, "CREATE TABLE renamed (path TEXT)")
        sqlite3_close(database)
        #expect(fake.status("Work/a.txt", folders) == .unknown)
        #expect(folders.listing().unreadable == [.googleDrive])
    }

    @Test("A setting that changes is read again")
    func changedSettings() throws {
        let fake = try SyncHome()
        defer { fake.tree.remove() }
        try fake.files("First/a.txt", "Second/b.txt")
        let folders = fake.folders()
        try fake.write("home/.dropbox/info.json", #"{"personal": {"path": "\#(fake.path("First"))"}}"#)
        #expect(fake.status("First/a.txt", folders) == .synced)
        #expect(fake.status("Second/b.txt", folders) == .local)
        try fake.write("home/.dropbox/info.json", #"{"personal": {"path": "\#(fake.path("Second"))"}}"#)
        #expect(fake.status("First/a.txt", folders) == .local)
        #expect(fake.status("Second/b.txt", folders) == .synced)
    }

    @Test("A folder that starts syncing is noticed within a second, however many items were checked before")
    func startsSyncing() throws {
        let fake = try SyncHome()
        defer { fake.tree.remove() }
        try fake.files("Notes/a.md", "Notes/b.md")
        let folders = fake.folders()
        #expect(fake.status("Notes/a.md", folders) == .local)
        try fake.tree.directory("Notes/.stfolder")
        #expect(fake.status("Notes/b.md", fake.folders()) == .synced)
        Thread.sleep(forTimeInterval: 1.2)
        #expect(fake.status("Notes/a.md", folders) == .synced)
    }

    @Test("Reading each client's settings")
    func parsing() throws {
        let home = "/Users/alex"
        #expect(try SyncFolders.dropboxFolders(infoJSON: Data(#"{"personal": {"path": "/a"}, "version": 2, "other": {}}"#.utf8)) == ["/a"])
        #expect(try SyncFolders.dropboxFolders(infoJSON: Data("{}".utf8)).isEmpty)
        #expect(throws: (any Error).self) { try SyncFolders.dropboxFolders(infoJSON: Data("[1]".utf8)) }

        let config = #"""
            <configuration>
                <folder id="a" path="~"/><folder id="b" path="~/Sync"/><folder id="c" path="/Volumes/X/Y"/><folder id="d" path=""/>
                <defaults><folder id="" path="~/Template"/></defaults>
                <device><folder path="/nested/is/not/a/folder"/></device>
            </configuration>
            """#
        #expect(try SyncFolders.syncthingFolders(config: Data(config.utf8), home: home)
            == ["/Users/alex", "/Users/alex/Sync", "/Volumes/X/Y"])
        #expect(throws: (any Error).self) { try SyncFolders.syncthingFolders(config: Data("<other/>".utf8), home: home) }
        #expect(throws: (any Error).self) { try SyncFolders.syncthingFolders(config: Data("<configuration>".utf8), home: home) }

        let preferences = try PropertyListSerialization.data(fromPropertyList: ["Other": 1], format: .binary, options: 0)
        #expect(try SyncFolders.boxSyncFolders(preferences: preferences).isEmpty)
        #expect(throws: (any Error).self) { try SyncFolders.boxSyncFolders(preferences: Data("nope".utf8)) }

        #expect(SyncFolders.isCreativeCloudFolder("Creative Cloud Files"))
        #expect(SyncFolders.isCreativeCloudFolder("creative cloud files Company Account x@AdobeID"))
        #expect(!SyncFolders.isCreativeCloudFolder("Creative Cloud Files.zip"))
        #expect(!SyncFolders.isCreativeCloudFolder("Creative Cloud"))
    }
}
