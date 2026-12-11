import Darwin
import Foundation
import RakerModel
import Testing
@testable import FileSystemKit

/// Mail's Trash, measured in a throwaway folder that plays a home folder with Mail's data.
/// Nothing reads the real Mail data, and nothing is ever removed.
@Suite("Mail's Trash")
struct MailTrashTests {
    private static let account = "DACF3BC2-0000-4000-8000-00000000A001"
    private static let gmail = "DACF3BC2-0000-4000-8000-00000000A002"

    /// A message in a mailbox of Mail's data, where Mail keeps it: `mailbox` is relative to
    /// `Library/Mail`.
    private func message(_ fixture: FixtureTree, _ mailbox: String, _ number: Int, bytes: Int) throws {
        try fixture.file("home/Library/Mail/\(mailbox)/7F2C/Data/Messages/\(number).emlx", bytes: bytes)
    }

    @Test("Measures the Trash mailboxes of the newest Mail data, in every account and On My Mac")
    func measuresTrashMailboxes() throws {
        let fixture = try FixtureTree()
        defer { fixture.remove() }
        try message(fixture, "V10/\(Self.account)/Deleted Messages.mbox", 1, bytes: 30_000)
        try message(fixture, "V10/\(Self.account)/Deleted Messages.mbox", 2, bytes: 20_000)
        try message(fixture, "V10/\(Self.account)/INBOX.mbox", 1, bytes: 90_000)
        try message(fixture, "V10/\(Self.gmail)/[Gmail].mbox/Trash.mbox", 1, bytes: 40_000)
        try message(fixture, "V10/\(Self.gmail)/[Gmail].mbox/All Mail.mbox", 1, bytes: 70_000)
        try message(fixture, "V10/Mailboxes/Deleted Items.mbox", 1, bytes: 10_000)
        // Not Trash mailboxes: a folder named like one, Mail's own records, and an older
        // version's data, which Mail no longer uses.
        try fixture.file("home/Library/Mail/V10/\(Self.account)/Trash/old.emlx", bytes: 50_000)
        try fixture.file("home/Library/Mail/V10/MailData/Trash.mbox/Envelope Index", bytes: 50_000)
        try message(fixture, "V9/\(Self.account)/Deleted Messages.mbox", 1, bytes: 80_000)

        let summary = try #require(try MailTrash.measure(homeDirectory: fixture.absolute("home")))

        // Largest first.
        #expect(summary.mailboxes.map(\.name) == ["Deleted Messages", "[Gmail]/Trash", "Deleted Items"])
        #expect(summary.mailboxes.map(\.account) == [Self.account, Self.gmail, "Mailboxes"])
        #expect(summary.mailboxes.map(\.size.logical) == [50_000, 40_000, 10_000])
        #expect(summary.mailboxes.map(\.isOnMyMac) == [false, false, true])
        #expect(summary.mailboxes[1].path
            == fixture.absolute("home/Library/Mail/V10/\(Self.gmail)/[Gmail].mbox/Trash.mbox"))
        #expect(summary.accountCount == 3)
        #expect(summary.isComplete)
        #expect(summary.allocatedBytes >= 100_000)
    }

    @Test("Without Mail's data there's nothing to measure, and names are matched as Mail's are")
    func notSetUp() throws {
        let fixture = try FixtureTree()
        defer { fixture.remove() }
        try fixture.directory("home/Library")
        #expect(try MailTrash.measure(homeDirectory: fixture.absolute("home")) == nil)
        try fixture.directory("home/Library/Mail/Downloads")
        #expect(try MailTrash.measure(homeDirectory: fixture.absolute("home")) == nil)
        try fixture.directory("home/Library/Mail/V10/\(Self.account)/INBOX.mbox")
        #expect(try MailTrash.measure(homeDirectory: fixture.absolute("home"))?.mailboxes.isEmpty == true)

        for name in ["Trash", "TRASH", "Deleted Messages", "deleted items", "Bin", "Deleted"] {
            #expect(MailTrash.isTrashName(name))
        }
        for name in ["INBOX", "Junk", "Sent Messages", "Trash 2", "Archive"] {
            #expect(!MailTrash.isTrashName(name))
        }
    }

    @Test("Never follows a symlink: a linked Mail folder, account or mailbox counts for nothing")
    func symlinks() throws {
        let fixture = try FixtureTree()
        defer { fixture.remove() }
        try fixture.file("elsewhere/Deleted Messages.mbox/1.emlx", bytes: 60_000)
        try fixture.file("elsewhere/inside/Data/1.emlx", bytes: 60_000)
        try fixture.directory("home/Library/Mail/V10/\(Self.account)")
        try fixture.symlink("home/Library/Mail/V10/\(Self.account)/Trash.mbox", to: fixture.absolute("elsewhere/Deleted Messages.mbox"))
        try fixture.symlink("home/Library/Mail/V10/\(Self.gmail)", to: fixture.absolute("elsewhere"))
        try message(fixture, "V10/Mailboxes/Bin.mbox", 1, bytes: 5_000)
        try fixture.symlink("home/Library/Mail/V10/Mailboxes/Bin.mbox/7F2C/Data/link", to: fixture.absolute("elsewhere/inside"))

        let summary = try #require(try MailTrash.measure(homeDirectory: fixture.absolute("home")))
        #expect(summary.mailboxes.map(\.name) == ["Bin"])
        // The link inside counts as itself, never as what it points to.
        #expect(try #require(summary.mailboxes.first).size.logical < 60_000)

        let linkedHome = try FixtureTree()
        defer { linkedHome.remove() }
        try linkedHome.directory("home/Library")
        try linkedHome.symlink("home/Library/Mail", to: fixture.absolute("home/Library/Mail"))
        #expect(try MailTrash.measure(homeDirectory: linkedHome.absolute("home")) == nil)
    }

    @Test("Mail's data that can't be read says so, instead of counting as empty")
    func unreadable() throws {
        let fixture = try FixtureTree()
        defer { fixture.remove() }
        try message(fixture, "V10/\(Self.account)/Trash.mbox", 1, bytes: 1_000)
        fixture.setPermissions("home/Library/Mail", 0o000)
        defer { fixture.setPermissions("home/Library/Mail", 0o755) }
        #expect(throws: MailTrash.Failure.accessDenied) { try MailTrash.measure(homeDirectory: fixture.absolute("home")) }
    }
}
