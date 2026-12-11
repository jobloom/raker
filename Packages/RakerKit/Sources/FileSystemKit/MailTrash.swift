import Darwin
import Foundation
import RakerFoundation
import RakerModel

/// Mail's Trash: the mailboxes where Mail keeps the messages you delete, measured for
/// information only. Raker never removes mail. Mail keeps its own index of every mailbox, so
/// its Trash is emptied in Mail (Mailbox › Erase Deleted Items), never by removing files.
///
/// Mail keeps each account's mailboxes in `~/Library/Mail/V<n>/<account>/` as `<name>.mbox`
/// folders, nested for mailboxes inside others (Gmail's `[Gmail].mbox/Trash.mbox`), and the
/// mailboxes "On My Mac" in `V<n>/Mailboxes/`. A Trash mailbox is one named as Mail or a mail
/// server names it: Deleted Messages, Deleted Items, Deleted, Trash or Bin. Everything is read
/// through open folders: symlinks are never followed, and nothing on another volume is counted.
public enum MailTrash {
    /// One Trash mailbox.
    public struct Mailbox: Sendable, Hashable, Identifiable {
        /// As Mail shows it, with the mailboxes above it: "Deleted Messages", "[Gmail]/Trash".
        public let name: String
        /// The folder of the account it belongs to, so two accounts' mailboxes of the same name
        /// stay apart; "Mailboxes" for those On My Mac.
        public let account: String
        public let path: String
        /// Everything in it, messages and their attachments.
        public let size: SizeEstimate
        /// False when part of it couldn't be read, so its size is a lower bound.
        public let isComplete: Bool

        public var id: String { path }
        /// Whether it's one of the mailboxes On My Mac rather than an account's.
        public var isOnMyMac: Bool { account == MailTrash.onMyMacFolder }
    }

    /// Mail's Trash mailboxes, largest first.
    public struct Summary: Sendable, Hashable {
        public let mailboxes: [Mailbox]

        public var allocatedBytes: UInt64 { mailboxes.reduce(0) { $0 &+ $1.size.allocated } }
        /// How many accounts (counting On My Mac as one) have a Trash mailbox.
        public var accountCount: Int { Set(mailboxes.map(\.account)).count }
        public var isComplete: Bool { mailboxes.allSatisfy(\.isComplete) }
    }

    public enum Failure: Error, Equatable, Sendable {
        /// macOS keeps Mail's data private: Raker needs Full Disk Access to measure it.
        case accessDenied
        case ioError(Int32)
    }

    /// Names Mail and mail servers give the Trash mailbox, compared ignoring case.
    static let trashNames: Set<String> = ["deleted messages", "deleted items", "deleted", "trash", "bin"]
    /// The folder of the mailboxes On My Mac.
    static let onMyMacFolder = "Mailboxes"
    /// How deep mailboxes inside mailboxes are searched.
    static let maximumDepth = 4

    /// Measures Mail's Trash mailboxes in the Mail data of `homeDirectory`, the newest
    /// `Library/Mail/V<n>` folder, which is the one Mail uses. Nil when Mail was never set up.
    /// Only sizes are read: nothing is opened for writing.
    public static func measure(homeDirectory: String) throws(Failure) -> Summary? {
        let mail = Paths.join(homeDirectory, "Library/Mail")
        let mailFolder: Int32
        switch FolderPath.open(mail, mode: .read) {
        case .success(let opened): mailFolder = opened
        case .failure(.missing), .failure(.notAFolder): return nil
        case .failure(.accessDenied): throw .accessDenied
        case .failure(.ioError(let code)): throw .ioError(code)
        }
        defer { close(mailFolder) }
        let reader = BulkDirectoryReader()
        let entries = try folders(in: mailFolder, reader: reader)
        let versions = entries.compactMap { name -> (Int, String)? in
            guard name.hasPrefix("V"), let number = Int(name.dropFirst()), number > 0 else { return nil }
            return (number, name)
        }
        guard let newest = versions.max(by: { $0.0 < $1.0 })?.1 else { return nil }
        let version = openat(mailFolder, newest, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard version >= 0 else { throw failure(errno) }
        defer { close(version) }
        var versionInfo = stat()
        guard fstat(version, &versionInfo) == 0 else { throw .ioError(errno) }

        var sizer = ContentSizer(device: versionInfo.st_dev, reader: reader)
        var mailboxes: [Mailbox] = []
        let versionPath = Paths.join(mail, newest)
        // Mail's own records sit beside the accounts; they hold no mailboxes.
        for account in try folders(in: version, reader: reader) where account != "MailData" && !account.hasPrefix(".") {
            let folder = openat(version, account, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            // An account folder that can't be opened has nothing Raker can measure.
            guard folder >= 0 else { continue }
            defer { close(folder) }
            collect(in: folder, path: Paths.join(versionPath, account), account: account, prefix: "", depth: 0,
                    sizer: &sizer, reader: reader, into: &mailboxes)
        }
        mailboxes.sort { ($0.size.allocated, $1.path) > ($1.size.allocated, $0.path) }
        return Summary(mailboxes: mailboxes)
    }

    /// Finds the Trash mailboxes among the `.mbox` folders in `folder`, and in the mailboxes
    /// inside those. Only `.mbox` folders are entered, never a mailbox's message data.
    private static func collect(
        in folder: Int32, path: String, account: String, prefix: String, depth: Int,
        sizer: inout ContentSizer, reader: BulkDirectoryReader, into mailboxes: inout [Mailbox]
    ) {
        guard depth < maximumDepth, let names = try? folders(in: folder, reader: reader) else { return }
        for name in names where name.hasSuffix(".mbox") && name.count > ".mbox".count {
            let mailboxName = prefix + name.dropLast(".mbox".count)
            let mailboxPath = Paths.join(path, name)
            var info = stat()
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
            if isTrashName(String(name.dropLast(".mbox".count))) {
                var totals = ContentSizer.Totals()
                sizer.measure(name, in: folder, expecting: info, into: &totals)
                mailboxes.append(Mailbox(
                    name: mailboxName, account: account, path: mailboxPath,
                    size: SizeEstimate(logical: totals.logical, allocated: totals.allocated, reclaimable: totals.reclaimable),
                    isComplete: totals.isComplete))
                continue
            }
            let child = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { continue }
            defer { close(child) }
            var opened = stat()
            guard fstat(child, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else { continue }
            collect(in: child, path: mailboxPath, account: account, prefix: mailboxName + "/", depth: depth + 1,
                    sizer: &sizer, reader: reader, into: &mailboxes)
        }
    }

    /// Whether Mail or a mail server would call a mailbox of this name the Trash.
    static func isTrashName(_ name: String) -> Bool {
        trashNames.contains(name.lowercased())
    }

    /// The names of the folders in an open folder, sorted, without following symlinks.
    private static func folders(in folder: Int32, reader: BulkDirectoryReader) throws(Failure) -> [String] {
        var batch = EntryBatch()
        let code = reader.read(directory: folder, into: &batch)
        guard code == 0 else { throw failure(code) }
        return (0 ..< batch.count).compactMap { batch.kinds[$0] == .directory ? batch.name(at: $0) : nil }.sorted()
    }

    private static func failure(_ code: Int32) -> Failure {
        code == EPERM || code == EACCES ? .accessDenied : .ioError(code)
    }
}
