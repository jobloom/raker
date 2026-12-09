import Darwin
import Foundation
import RakerModel
import Testing
@testable import FileSystemKit

/// Every test here works in a throwaway folder that plays a home folder and mounted volumes.
/// Nothing reads or changes the real Trash.
@Suite("Trash locations and listings")
struct TrashLocationsTests {
    private let user = String(getuid())

    private func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    private func home(_ fixture: FixtureTree) -> TrashLocation {
        TrashLocations.locations(homeDirectory: fixture.absolute("home"), volumes: [])[0]
    }

    @Test("Finds the home folder's Trash and each volume's own Trash, only where it's a real folder")
    func locations() throws {
        let fixture = try FixtureTree()
        defer { fixture.remove() }
        try fixture.directory("home")
        try fixture.directory("Volumes/Backup/.Trashes/\(user)")
        try fixture.directory("Volumes/Empty")
        try fixture.directory("Volumes/Linked/.Trashes")
        try fixture.directory("elsewhere")
        try fixture.symlink("Volumes/Linked/.Trashes/\(user)", to: fixture.absolute("elsewhere"))
        try fixture.directory("Volumes/Detour/real/\(user)")
        try fixture.symlink("Volumes/Detour/.Trashes", to: fixture.absolute("Volumes/Detour/real"))
        try fixture.file("Volumes/File/.Trashes/\(user)", bytes: 10)
        try fixture.directory("Volumes/Other user/.Trashes/\(getuid() + 1)")
        // As on a real volume, `.Trashes` can be written and searched but not read.
        fixture.setPermissions("Volumes/Backup/.Trashes", 0o333)
        defer { fixture.setPermissions("Volumes/Backup/.Trashes", 0o755) }

        let volumes = ["Backup", "Empty", "Linked", "Detour", "File", "Other user"].map {
            TrashLocations.Volume(path: fixture.absolute("Volumes/\($0)"), name: $0)
        }
        let found = TrashLocations.locations(homeDirectory: fixture.absolute("home"), volumes: volumes)

        #expect(found.map(\.path) == [fixture.absolute("home/.Trash"), fixture.absolute("Volumes/Backup/.Trashes/\(user)")])
        #expect(found.map(\.kind) == [.home, .volume])
        #expect(found.map(\.root) == [fixture.absolute("home"), fixture.absolute("Volumes/Backup")])
        #expect(found[1].volumeName == "Backup")
        #expect(found.allSatisfy { $0.isTrashFolderPath })
        // The home Trash is listed before it exists: it's simply empty.
        let listing = try found[0].list()
        #expect(listing.folderIdentity == nil && listing.items.isEmpty && listing.size == .zero)
    }

    @Test("Only paths that end the way a Trash folder's does count as one")
    func trashFolderPaths() {
        func location(_ kind: TrashLocation.Kind, _ path: String) -> TrashLocation {
            TrashLocation(kind: kind, path: path, volumeName: "Test", root: "/")
        }
        #expect(location(.home, "/Users/alex/.Trash").isTrashFolderPath)
        #expect(location(.volume, "/Volumes/Backup/.Trashes/501").isTrashFolderPath)
        #expect(!location(.home, "/Users/alex/Documents").isTrashFolderPath)
        #expect(!location(.home, "/Users/alex/.Trashes/501").isTrashFolderPath)
        #expect(!location(.volume, "/Volumes/Backup/.Trashes").isTrashFolderPath)
        #expect(!location(.volume, "/Volumes/Backup/.Trashes/alex").isTrashFolderPath)
        #expect(!location(.volume, "/Volumes/Backup/Documents/501").isTrashFolderPath)
        #expect(!location(.volume, "/Volumes/Backup/.Trashes/５０１").isTrashFolderPath)
    }

    @Test("Lists each item at the top of the Trash with its identity and size, never following symlinks")
    func listing() throws {
        let fixture = try FixtureTree()
        defer { fixture.remove() }
        try fixture.file("home/.Trash/report.pdf", bytes: 100_000)
        try fixture.file("home/.Trash/project/a.bin", bytes: 40_000)
        try fixture.file("home/.Trash/project/nested/b.bin", bytes: 20_000)
        try fixture.file("outside/huge.bin", bytes: 1_000_000)
        try fixture.symlink("home/.Trash/project/link-to-huge", to: fixture.absolute("outside/huge.bin"))
        try fixture.symlink("home/.Trash/link-to-outside", to: fixture.absolute("outside"))
        // The same file twice, once at the top and once inside a folder: counted once.
        try fixture.file("home/.Trash/shared.bin", bytes: 30_000)
        try fixture.hardLink("home/.Trash/project/shared-again.bin", to: "home/.Trash/shared.bin")

        let listing = try home(fixture).list()

        let names = listing.items.map(\.name)
        #expect(Set(names) == ["report.pdf", "project", "link-to-outside", "shared.bin"])
        #expect(names.first == "report.pdf")
        for item in listing.items {
            #expect(item.identity == (try FileStatus.of(fixture.absolute("home/.Trash/" + item.name)).identity), "\(item.name)")
        }
        let byName = Dictionary(uniqueKeysWithValues: listing.items.map { ($0.name, $0) })
        let project = try #require(byName["project"])
        #expect(project.kind == .directory)
        #expect(project.contentCount == 5)  // a.bin, nested, nested/b.bin, the link, the second link to shared.bin
        #expect(project.size.logical >= 60_000 && project.size.logical < 100_000)
        #expect(project.size.allocated >= 60_000 && project.size.allocated < 1_000_000)
        #expect(project.isComplete)
        let link = try #require(byName["link-to-outside"])
        #expect(link.kind == .symlink && link.contentCount == 0 && link.size.allocated < 10_000)
        let shared = try #require(byName["shared.bin"])
        // Its space goes only with its last link, so nothing of it counts as freed at once.
        #expect(shared.size.reclaimable == 0)
        // Whichever link is read first carries the shared file's size, once.
        #expect(listing.size.logical >= 190_000 && listing.size.logical < 200_000)
        #expect(listing.size.allocated == listing.items.reduce(0) { $0 + $1.size.allocated })
        #expect(listing.size.allocated < 1_000_000)
        #expect(listing.totalItemCount == 4 + 5)
        #expect(listing.isComplete)
        let folder = try FileStatus.of(fixture.absolute("home/.Trash"))
        #expect(listing.folderIdentity == ItemIdentity(device: folder.device, inode: folder.inode))
    }

    @Test("A Trash that is a symlink, or is reached through one, isn't listed")
    func symlinkedTrash() throws {
        let fixture = try FixtureTree()
        defer { fixture.remove() }
        try fixture.file("outside/keep.txt", bytes: 10)
        try fixture.directory("home")
        try fixture.symlink("home/.Trash", to: fixture.absolute("outside"))
        #expect(throws: TrashListingError.notAFolder) { try home(fixture).list() }

        try fixture.file("real-home/.Trash/item.txt", bytes: 10)
        try fixture.symlink("alias-home", to: fixture.absolute("real-home"))
        let throughLink = TrashLocations.locations(homeDirectory: fixture.absolute("alias-home"), volumes: [])[0]
        #expect(throws: TrashListingError.notAFolder) { try throughLink.list() }
    }

    @Test("A Trash Raker may not read says so")
    func unreadableTrash() throws {
        let fixture = try FixtureTree()
        defer { fixture.remove() }
        try fixture.file("home/.Trash/item.txt", bytes: 10)
        fixture.setPermissions("home/.Trash", 0)
        defer { fixture.setPermissions("home/.Trash", 0o755) }
        #expect(throws: TrashListingError.accessDenied) { try home(fixture).list() }
    }

    // MARK: Holding a Trash open

    @Test("Removes a listed item only while the entry with its name is still that item")
    func removesOnlyListedItems() throws {
        let fixture = try FixtureTree()
        defer { fixture.remove() }
        try fixture.file("home/.Trash/gone.bin", bytes: 1_000)
        try fixture.file("home/.Trash/swapped.bin", bytes: 1_000)
        try fixture.file("home/.Trash/rewritten.bin", bytes: 1_000)
        try fixture.file("home/.Trash/folder/inside.bin", bytes: 1_000)
        let listing = try home(fixture).list()
        let items = Dictionary(uniqueKeysWithValues: listing.items.map { ($0.name, $0) })

        // After the listing: one item is put back, another takes a listed item's name, and a
        // listed file changes in place.
        try FileManager.default.moveItem(atPath: fixture.absolute("home/.Trash/gone.bin"), toPath: fixture.absolute("put-back.bin"))
        try fixture.file("newcomer.bin", bytes: 2_000)
        #expect(rename(fixture.absolute("newcomer.bin"), fixture.absolute("home/.Trash/swapped.bin")) == 0)
        let handle = try FileHandle(forWritingTo: fixture.url("home/.Trash/rewritten.bin"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([1, 2, 3]))
        try handle.close()

        let trash = try OpenTrashFolder.open(listing).get()
        #expect(trash.removePermanently(try #require(items["gone.bin"])) == .gone)
        #expect(trash.removePermanently(try #require(items["swapped.bin"])) == .changed)
        #expect(trash.removePermanently(try #require(items["rewritten.bin"])) == .changed)
        guard case .removed(let count, let bytes) = trash.removePermanently(try #require(items["folder"])) else {
            Issue.record("The folder should go")
            return
        }
        #expect(count == 2 && bytes >= 1_000)
        // Only a name at the top of the Trash, never a path through it.
        let inside = try #require(items["folder"])
        let crafted = TrashItem(name: "../outside.bin", identity: inside.identity, kind: .file, size: .zero, contentCount: 0,
                                isComplete: true)
        try fixture.file("outside.bin", bytes: 10)
        #expect(trash.removePermanently(crafted) == .failed(.invalidPath, removedItems: 0, removedBytes: 0))
        #expect(exists(fixture.absolute("outside.bin")))
        #expect(exists(fixture.absolute("put-back.bin")))
        #expect(exists(fixture.absolute("home/.Trash/swapped.bin")))
        #expect(exists(fixture.absolute("home/.Trash/rewritten.bin")))
        #expect(!exists(fixture.absolute("home/.Trash/folder")))
    }

    @Test("Removing never follows a symlink out of the Trash")
    func symlinksStayLinks() throws {
        let fixture = try FixtureTree()
        defer { fixture.remove() }
        try fixture.file("outside/keep/important.txt", bytes: 100)
        try fixture.file("home/.Trash/folder/data.bin", bytes: 100)
        try fixture.symlink("home/.Trash/link-to-folder", to: fixture.absolute("outside/keep"))
        try fixture.symlink("home/.Trash/folder/link-to-file", to: fixture.absolute("outside/keep/important.txt"))
        try fixture.symlink("home/.Trash/folder/link-to-folder", to: fixture.absolute("outside/keep"))
        let listing = try home(fixture).list()
        let trash = try OpenTrashFolder.open(listing).get()

        for item in listing.items {
            guard case .removed = trash.removePermanently(item) else {
                Issue.record("\(item.name) should go")
                continue
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.absolute("home/.Trash")).isEmpty)
        #expect(exists(fixture.absolute("outside/keep/important.txt")))
    }

    @Test("Opens only the Trash folder that was listed, a real one, and one task at a time")
    func openingTheTrash() throws {
        let fixture = try FixtureTree()
        defer { fixture.remove() }
        try fixture.file("home/.Trash/item.bin", bytes: 100)
        let listing = try home(fixture).list()

        // Two at once: the second waits for nothing and says the Trash is busy.
        let first = try OpenTrashFolder.open(listing).get()
        withExtendedLifetime(first) {
            #expect(throws: OpenTrashFolder.Failure.busy) { try OpenTrashFolder.open(listing).get() }
        }

        // A Trash folder put in place of the one listed.
        try FileManager.default.moveItem(atPath: fixture.absolute("home/.Trash"), toPath: fixture.absolute("old-trash"))
        try fixture.file("home/.Trash/item.bin", bytes: 100)
        #expect(throws: OpenTrashFolder.Failure.changed) { try OpenTrashFolder.open(listing).get() }

        // A symlink in its place, even to the folder that was listed.
        try FileManager.default.removeItem(atPath: fixture.absolute("home/.Trash"))
        try fixture.symlink("home/.Trash", to: fixture.absolute("old-trash"))
        #expect(throws: OpenTrashFolder.Failure.notAFolder) { try OpenTrashFolder.open(listing).get() }

        // A listing of something that isn't a Trash folder is never opened for emptying.
        try fixture.file("home/Documents/report.pdf", bytes: 100)
        let documents = TrashLocation(kind: .home, path: fixture.absolute("home/Documents"), volumeName: "Test",
                                      root: fixture.absolute("home"))
        let notTrash = try documents.list()
        #expect(!notTrash.items.isEmpty)
        #expect(throws: OpenTrashFolder.Failure.notAFolder) { try OpenTrashFolder.open(notTrash).get() }
        #expect(exists(fixture.absolute("home/Documents/report.pdf")))
    }

    @Test("Removing from an open folder stops at once when told to, and checks the item and its name")
    func removeNamedStops() throws {
        let fixture = try FixtureTree()
        defer { fixture.remove() }
        for index in 0 ..< 5 { try fixture.file("trash/folder/\(index).bin", bytes: 100) }
        try fixture.file("trash/other.bin", bytes: 100)
        let folder = open(fixture.absolute("trash"), O_RDONLY | O_DIRECTORY)
        try #require(folder >= 0)
        defer { close(folder) }
        let status = try FileStatus.of(fixture.absolute("trash/folder"))
        let identity = ItemIdentity(device: status.device, inode: status.inode)

        var allowed = 2
        let stopped = SafeRemover.remove(named: "folder", in: folder, expecting: identity, path: fixture.absolute("trash/folder")) {
            allowed -= 1
            return allowed >= 0
        }
        #expect(stopped.items == 2)
        if case .changedDuringRemoval = stopped.error {} else { Issue.record("Expected a stop, got \(String(describing: stopped.error))") }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.absolute("trash/folder")).count == 3)

        let other = try FileStatus.of(fixture.absolute("trash/other.bin"))
        #expect(SafeRemover.remove(named: "folder", in: folder, expecting: ItemIdentity(device: other.device, inode: other.inode),
                                   path: "").error == .changedDuringRemoval(path: ""))
        for name in ["", ".", "..", "folder/0.bin"] {
            #expect(SafeRemover.remove(named: name, in: folder, expecting: identity, path: name).error == .invalidPath)
        }
        #expect(SafeRemover.remove(named: "folder", in: folder, expecting: identity, path: "folder").error == nil)
        #expect(!exists(fixture.absolute("trash/folder")) && exists(fixture.absolute("trash/other.bin")))
    }
}
