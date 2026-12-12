import Foundation
import Testing
@testable import FileSystemKit

@Suite("Finding a library package inside a folder")
struct NameSearchTests {
    let names = ExtensionMatcher(["photoslibrary", ".musiclibrary", "lrcat", ""])

    @Test("Names match by extension, in any ASCII case, never a name that's only the extension")
    func matching() {
        #expect(names.matches("Photos Library.photoslibrary"))
        #expect(names.matches("Old.PhotosLibrary"))
        #expect(names.matches("Music Library.musiclibrary"))
        #expect(names.matches("Catalog.lrcat"))
        #expect(names.matches("Caf\u{00E9}.photoslibrary"))
        #expect(!names.matches(".photoslibrary"))
        #expect(!names.matches("photoslibrary"))
        #expect(!names.matches("Photos.photoslibrary.zip"))
        #expect(!names.matches("Catalog.lrcat-data"))
        #expect(!names.matches("notes."))
        #expect(!ExtensionMatcher([]).matches("Photos Library.photoslibrary"))
        #expect(ExtensionMatcher(["", "."]).isEmpty)
    }

    @Test("Finds one at any depth, and nothing in a folder without one")
    func search() throws {
        let tree = try FixtureTree()
        defer { tree.remove() }
        try tree.file("Old Mac/notes.txt", bytes: 100)
        try tree.file("Old Mac/2019/Trip/Family.photoslibrary/database/Photos.sqlite", bytes: 100)
        try tree.file("Plain/a/b/c.txt", bytes: 100)

        let found = BulkWalker.firstItem(inside: tree.absolute("Old Mac"), named: names)
        #expect(found == tree.absolute("Old Mac/2019/Trip/Family.photoslibrary"))
        #expect(BulkWalker.firstItem(inside: tree.absolute("Plain"), named: names) == nil)
        // A file holds nothing, and neither does a folder reached through a symlink.
        #expect(BulkWalker.firstItem(inside: tree.absolute("Old Mac/notes.txt"), named: names) == nil)
        try tree.symlink("Link", to: tree.absolute("Old Mac"))
        #expect(BulkWalker.firstItem(inside: tree.absolute("Link"), named: names) == nil)
        #expect(BulkWalker.firstItem(inside: tree.absolute("Old Mac"), named: ExtensionMatcher([])) == nil)
    }
}
