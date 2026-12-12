import Darwin
import FileSystemKit
import Foundation
import PDFKit
import Persistence
import RakerFoundation
import RakerModel
import Testing

@testable import AppShell

private struct TimedOut: Error {}

@MainActor
private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw TimedOut() }
        try await Task.sleep(for: .milliseconds(20))
    }
}

/// Free space as the emptying reads it: 100 GB before, then a gigabyte more each time.
private final class SpaceReadings: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0

    func read() -> VolumeSpace {
        lock.lock()
        defer { lock.unlock() }
        let free = UInt64(100 + reads) * 1_000_000_000
        reads += 1
        return VolumeSpace(total: 1_000_000_000_000, free: free, availableIncludingPurgeable: free)
    }
}

/// A throwaway folder that plays a home folder with its `.Trash` and Mail's data, a mounted
/// volume with its `.Trashes/<uid>`, and a folder outside both. The app model's Trash is
/// pointed at these folders, so nothing here reads or changes the real Trash or the real Mail.
@MainActor
private struct TrashWorkspace {
    let root: String
    let app: AppModel
    let database: AppDatabase
    let trash: TrashModel

    var home: String { root + "/home" }
    var homeTrash: String { home + "/.Trash" }
    var volume: String { root + "/Volumes/Backup" }
    var volumeTrash: String { volume + "/.Trashes/\(getuid())" }
    var outside: String { root + "/outside" }
    var locations: [TrashLocation] {
        TrashLocations.locations(homeDirectory: home, volumes: [.init(path: volume, name: "Backup")])
    }

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-trash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        // Trash folders are opened one component at a time and never through a symlink, as /var is.
        let root = try FileStatus.resolvedPath(base.path)
        for folder in [root + "/home/.Trash", root + "/Volumes/Backup/.Trashes/\(getuid())", root + "/outside"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        let database = try AppDatabase.inMemory()
        let app = AppModel(database: database)
        let home = root + "/home"
        let locations = TrashLocations.locations(homeDirectory: home, volumes: [.init(path: root + "/Volumes/Backup", name: "Backup")])
        let spaces = SpaceReadings()
        // Made before anything asks for the app's Trash, so the app uses this one.
        let trash = app.featureModel {
            TrashModel(journal: database.journal, locations: { locations }, mailHome: home, readSpace: { _ in spaces.read() })
        }
        #expect(app.trash === trash)
        self.root = root
        self.database = database
        self.app = app
        self.trash = trash
    }

    @discardableResult
    func file(_ path: String, bytes: Int = 10_000, byte: UInt8 = 0x5A) throws -> String {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: byte, count: bytes).write(to: URL(fileURLWithPath: path))
        return path
    }

    func contents(of folder: String) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
    }

    func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    func bytes(_ path: String) -> Data? {
        FileManager.default.contents(atPath: path)
    }

    /// A finished cleanup that moved these files of the home folder to its Trash, as the
    /// executor would have: each item's path in the Trash, with its device and inode there.
    func cleanup(_ relatives: [String], bytes: Int = 10_000, startedAt: Date = Date()) throws -> CleanupReceipt {
        let items = try relatives.map { relative -> ExecutedItem in
            let path = try file(home + "/" + relative, bytes: bytes)
            let trashed = homeTrash + "/" + String(UUID().uuidString.prefix(8)) + " " + (relative as NSString).lastPathComponent
            try FileManager.default.moveItem(atPath: path, toPath: trashed)
            let status = try FileStatus.of(trashed)
            return ExecutedItem(
                findingID: "test:" + path, path: path, destination: .trash,
                size: SizeEstimate(logical: UInt64(bytes), allocated: status.allocatedSize, reclaimable: status.allocatedSize),
                outcome: .movedToTrash(trashPath: trashed),
                trashedIdentity: ItemIdentity(device: status.device, inode: status.inode))
        }
        let space = VolumeSpace(total: 1_000_000_000_000, free: 99_000_000_000, availableIncludingPurgeable: 99_000_000_000)
        let receipt = CleanupReceipt(id: UUID(), startedAt: startedAt, finishedAt: startedAt.addingTimeInterval(2), items: items,
                                     spaceBefore: space, spaceAfter: space)
        try database.journal.save(receipt)
        try database.journal.finish(receipt)
        return try #require(try database.journal.receipt(id: receipt.id))
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: root)
    }
}

@Suite("The Trash in the app", .serialized)
@MainActor
struct TrashModelTests {
    @Test("Clean › Trash lists every disk's Trash with its size, and Mail's Trash for information only")
    func listsEveryTrash() async throws {
        let workspace = try TrashWorkspace()
        defer { workspace.remove() }
        try workspace.file(workspace.homeTrash + "/old download.dmg", bytes: 50_000)
        try workspace.file(workspace.homeTrash + "/project/notes.txt", bytes: 4_000)
        try workspace.file(workspace.homeTrash + "/project/data.bin", bytes: 6_000)
        try workspace.file(workspace.volumeTrash + "/footage.mov", bytes: 30_000)
        try workspace.file(workspace.home + "/Library/Mail/V10/ACCOUNT/Deleted Messages.mbox/7F2C/Data/1.emlx", bytes: 20_000)

        #expect(SidebarGroup.all.first { $0.heading == "Clean" }?.sections == [.cleanup, .trash, .deviceBackups])
        #expect(AppModel.Section.trash.title == "Trash" && !AppModel.Section.trash.screen.stagesItems)

        await workspace.app.refreshTrash()
        let trash = workspace.trash
        #expect(trash.rows.map(\.location.path) == [workspace.homeTrash, workspace.volumeTrash])
        #expect(trash.rows.map(\.location.volumeName).last == "Backup")
        #expect(trash.rows.map(\.itemCount) == [2, 1])
        #expect(trash.rows[0].listing?.totalItemCount == 4)
        #expect(trash.rows.allSatisfy { $0.problem == nil && $0.bytes > 0 })
        #expect(trash.totalItemCount == 3 && trash.totalBytes == trash.rows[0].bytes + trash.rows[1].bytes)
        guard case .measured(let mail) = trash.mail else {
            Issue.record("Mail's Trash wasn't measured: \(trash.mail)")
            return
        }
        #expect(mail.mailboxes.map(\.name) == ["Deleted Messages"])
        // Listing changes nothing.
        #expect(workspace.contents(of: workspace.homeTrash) == ["old download.dmg", "project"])
        #expect(workspace.contents(of: workspace.volumeTrash) == ["footage.mov"])
        #expect(trash.request == nil)
    }

    @Test("Emptying one disk's Trash asks first, saying it's permanent, then deletes only what it counted there")
    func emptiesOneTrashAfterAsking() async throws {
        let workspace = try TrashWorkspace()
        defer { workspace.remove() }
        try workspace.file(workspace.homeTrash + "/keep.txt")
        try workspace.file(workspace.volumeTrash + "/footage.mov", bytes: 30_000)
        try workspace.file(workspace.volumeTrash + "/clip.mov", bytes: 20_000)
        let app = workspace.app
        let trash = workspace.trash
        await app.refreshTrash(includingMail: false)
        let backup = try #require(trash.rows.last?.location)

        await app.askToEmptyTrash([backup], from: .trashScreen)
        let request = try #require(trash.request)
        #expect(request.origin == .trashScreen && request.itemCount == 2)
        #expect(request.title == "Empty the Trash on “Backup” permanently?")
        #expect(request.message.contains("2 items") && request.message.contains("deleted permanently"))
        #expect(request.message.contains("can't be put back"))
        // Asking deletes nothing, and no answer deletes nothing.
        #expect(workspace.contents(of: workspace.volumeTrash) == ["footage.mov", "clip.mov"])
        trash.cancel()
        #expect(trash.request == nil)
        // A question answered no can't be answered yes afterwards.
        #expect(app.emptyTrash(request) == nil)
        #expect(workspace.contents(of: workspace.volumeTrash) == ["footage.mov", "clip.mov"])

        await app.askToEmptyTrash([backup], from: .trashScreen)
        let asked = try #require(trash.request)
        // Trashed after the question was asked: not what the person was told, so it stays.
        try workspace.file(workspace.volumeTrash + "/later.txt")
        // A dialog closing as its yes is clicked hides the question; the yes still counts.
        trash.hideQuestion(from: .trashScreen)
        let emptying = try #require(app.emptyTrash(asked))
        #expect(trash.isEmptying && trash.emptyingOrigin == .trashScreen)
        // Answered once only.
        #expect(app.emptyTrash(asked) == nil)
        await emptying.value

        #expect(workspace.contents(of: workspace.volumeTrash) == ["later.txt"])
        #expect(workspace.contents(of: workspace.homeTrash) == ["keep.txt"])
        let outcome = try #require(trash.lastOutcome)
        #expect(outcome.origin == .trashScreen && outcome.reports.count == 1)
        let report = try #require(outcome.reports.first)
        #expect(report.refusal == nil && report.deletedCount == 2 && outcome.freedBytes >= 50_000)
        #expect(TrashText.summary(of: report).hasPrefix("Emptied the Trash on Backup: 2 items deleted permanently"))
        #expect(TrashText.observed(report)?.contains("(+\(ByteCount(1_000_000_000).formatted) observed)") == true)
        #expect(!trash.isEmptying && trash.progress == nil)
        // Listed again afterwards, and recorded as a Trash other than the home folder's.
        #expect(trash.rows.last?.itemCount == 1)
        let recorded = try #require(try workspace.database.journal.trashEmptyings().first)
        #expect(recorded.trashPath == workspace.volumeTrash && !recorded.isHomeTrash && recorded.removedItemCount == 2)
    }

    @Test("Nothing is emptied while a cleanup runs, and an empty or unreadable Trash asks nothing")
    func refusals() async throws {
        let workspace = try TrashWorkspace()
        defer { workspace.remove() }
        let app = workspace.app
        let trash = workspace.trash

        await app.askToEmptyTrash(from: .menuBar)
        #expect(trash.request == nil && trash.notice == TrashModel.Notice(origin: .menuBar, text: "The Trash is empty."))

        try workspace.file(workspace.homeTrash + "/report.pdf")
        // A cleanup running in this app: refused before anything is opened.
        await app.askToEmptyTrash(from: .trashScreen)
        #expect(trash.start(try #require(trash.request), whileCleaning: true) == nil)
        #expect(trash.notice?.text.hasPrefix("A cleanup is running") == true && !trash.isEmptying)
        #expect(workspace.contents(of: workspace.homeTrash) == ["report.pdf"])

        // A cleanup running in another process, as the journal records it: the engine refuses.
        let started = Date()
        let running = CleanupReceipt(id: UUID(), startedAt: started, finishedAt: started, items: [], spaceBefore: nil, spaceAfter: nil)
        try workspace.database.journal.save(running)
        defer { try? workspace.database.journal.finish(running) }
        await app.askToEmptyTrash(from: .trashScreen)
        await app.emptyTrash(try #require(trash.request))?.value
        #expect(trash.lastOutcome?.reports.first?.refusal == .cleanupRunning)
        #expect(TrashText.briefly(try #require(trash.lastOutcome)).hasSuffix("Nothing was deleted."))
        #expect(workspace.contents(of: workspace.homeTrash) == ["report.pdf"])
        try workspace.database.journal.finish(running)

        // A Trash Raker can't read stays out of the question, which says so.
        try workspace.file(workspace.volumeTrash + "/footage.mov")
        chmod(workspace.volumeTrash, 0o000)
        defer { chmod(workspace.volumeTrash, 0o755) }
        await app.askToEmptyTrash(from: .menuBar)
        let request = try #require(trash.request)
        #expect(request.listings.map(\.location.path) == [workspace.homeTrash])
        #expect(request.message.contains("Raker can't read the Trash on Backup, so it stays as it is."))
        // The panel closing answers no.
        trash.dismissMessages(for: .menuBar)
        #expect(trash.request == nil)
        chmod(workspace.volumeTrash, 0o755)
        #expect(workspace.contents(of: workspace.volumeTrash) == ["footage.mov"])
    }

    @Test("The receipt empties the Trash holding its items, then shows the free space after, labeled observed")
    func receiptEmptiesTheTrash() async throws {
        let workspace = try TrashWorkspace()
        defer { workspace.remove() }
        let app = workspace.app
        let receipt = try workspace.cleanup(["Library/Caches/com.example/a.bin", "Library/Caches/com.example/b.bin"])
        // Trashed in Finder, and on another disk: the question names the first, and the other
        // disk's Trash isn't the receipt's.
        try workspace.file(workspace.homeTrash + "/old download.dmg")
        try workspace.file(workspace.volumeTrash + "/footage.mov")
        app.refreshHistory()
        app.lastReceipt = receipt
        #expect(app.trashPaths(stillHeldBy: receipt).count == 2)

        await app.askToEmptyTrash(holding: receipt)
        let request = try #require(workspace.trash.request)
        #expect(request.origin == .receipt(receipt.id))
        #expect(request.listings.map(\.location.path) == [workspace.homeTrash] && request.itemCount == 3)
        #expect(request.title == "Empty the Trash permanently?")
        #expect(request.message.contains("3 items") && request.message.contains("deleted permanently"))
        #expect(request.message.contains("2 items are from this cleanup; the other 1 item went to the Trash some other way."))
        #expect(workspace.contents(of: workspace.homeTrash).count == 3)

        await app.emptyTrash(request)?.value

        #expect(workspace.contents(of: workspace.homeTrash).isEmpty)
        #expect(workspace.contents(of: workspace.volumeTrash) == ["footage.mov"])
        let shown = try #require(app.lastReceipt)
        #expect(shown.items.allSatisfy { $0.wasEmptiedFromTrash && !$0.isRestorable })
        #expect(shown.emptiedFromTrash.count == 2)
        // The second reading: the free space read right after emptying, against before the cleanup.
        #expect(shown.spaceAfterEmptyingTrash?.free == 101_000_000_000)
        #expect(shown.observedChangeAfterEmptyingTrash == 2_000_000_000)
        let gained = ByteCount(2_000_000_000).formatted
        #expect(ReceiptSummary.signed(try #require(shown.observedChangeAfterEmptyingTrash)) == "+" + gained)
        #expect(shown.exportedText().contains(
            "Free space after emptying the Trash: \(ByteCount(101_000_000_000).formatted) (observed +\(gained) since before the cleanup"))
        #expect(app.trashPaths(stillHeldBy: shown).isEmpty)
        #expect(app.receipts.first { $0.id == receipt.id }?.emptiedFromTrash.count == 2)
    }

    @Test("Export saves the receipt as its text, or as a PDF of the same text")
    func export() async throws {
        let workspace = try TrashWorkspace()
        defer { workspace.remove() }
        let names = (1 ... 120).map { "Library/Caches/com.example/item-\($0).bin" }
        let receipt = try workspace.cleanup(names, bytes: 1_000, startedAt: Date(timeIntervalSince1970: 1_796_560_200))
        let text = receipt.exportedText()

        #expect(ReceiptExport.data(text, format: .text, title: "Raker cleanup receipt") == Data(text.utf8))
        let utc = try #require(TimeZone(identifier: "UTC"))
        #expect(ReceiptExport.fileName(for: receipt, format: .text, timeZone: utc) == "Raker receipt 2026-12-06 12.30.txt")
        #expect(ReceiptExport.fileName(for: receipt, format: .pdf, timeZone: utc) == "Raker receipt 2026-12-06 12.30.pdf")

        let pdf = ReceiptExport.data(text, format: .pdf, title: "Raker cleanup receipt")
        #expect(pdf.starts(with: Data("%PDF".utf8)))
        let document = try #require(PDFDocument(data: pdf))
        // 120 items with their paths and outcomes take more than one page.
        #expect(document.pageCount > 1)
        let extracted = try #require(document.string)
        #expect(extracted.contains("Raker cleanup receipt"))
        #expect(extracted.contains("item-1.bin") && extracted.contains("item-120.bin"))
        #expect(extracted.contains("observed"))
        #expect(document.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String == "Raker cleanup receipt")
    }

    @Test("Put Back asks for another name or folder when an item's place is taken, and never replaces anything")
    func putBackAsks() async throws {
        let workspace = try TrashWorkspace()
        defer { workspace.remove() }
        let app = workspace.app
        let folder = workspace.home + "/Documents"
        let receipt = try workspace.cleanup(["Documents/a.txt", "Documents/b.txt", "Documents/c.txt"])
        // Something new took b's and c's places.
        try workspace.file(folder + "/b.txt", bytes: 3, byte: 0x42)
        try workspace.file(folder + "/c.txt", bytes: 3, byte: 0x43)
        app.lastReceipt = receipt
        let putBack = app.putBack

        app.restore(receipt)
        #expect(app.isRestoring)
        try await waitUntil { putBack.question != nil }
        // a went back where it was; b is asked about, with a free name in its own folder.
        #expect(workspace.bytes(folder + "/a.txt")?.count == 10_000)
        var question = try #require(putBack.question)
        #expect(question.originalName == "b.txt" && question.isOriginalFolder && question.folder == folder)
        #expect(putBack.name == "b 2.txt" && question.remaining == 1 && question.problem == nil)

        // A name that's taken there asks again, and what's there stays.
        putBack.name = "b.txt"
        await putBack.putBack()
        question = try #require(putBack.question)
        #expect(question.originalName == "b.txt" && question.problem?.contains("already has the name “b.txt”") == true)
        #expect(workspace.bytes(folder + "/b.txt") == Data(repeating: 0x42, count: 3))
        putBack.name = "b from the Trash.txt"
        await putBack.putBack()
        #expect(workspace.bytes(folder + "/b from the Trash.txt")?.count == 10_000)

        // c goes in another folder the person chose, under its own name, which is free there.
        question = try #require(putBack.question)
        #expect(question.originalName == "c.txt" && question.remaining == 0)
        await putBack.choose(folder: workspace.outside)
        question = try #require(putBack.question)
        #expect(!question.isOriginalFolder && question.folder == workspace.outside && putBack.name == "c.txt")
        await putBack.putBack()

        #expect(putBack.question == nil && !putBack.isRunning && !app.isRestoring)
        #expect(workspace.bytes(workspace.outside + "/c.txt")?.count == 10_000)
        #expect(workspace.bytes(folder + "/c.txt") == Data(repeating: 0x43, count: 3))
        #expect(workspace.contents(of: workspace.homeTrash).isEmpty)
        #expect(app.restoreMessage == "3 items put back, 2 of them under another name or in another folder.")
        let saved = try #require(try workspace.database.journal.receipt(id: receipt.id))
        #expect(saved.items.map(\.restoredPath) == [nil, folder + "/b from the Trash.txt", workspace.outside + "/c.txt"])
        #expect(app.lastReceipt?.items.allSatisfy { $0.restoredAt != nil } == true)
    }

    @Test("Items can be left in the Trash one at a time or all at once")
    func putBackLeaves() async throws {
        let workspace = try TrashWorkspace()
        defer { workspace.remove() }
        let app = workspace.app
        let folder = workspace.home + "/Documents"
        let receipt = try workspace.cleanup(["Documents/a.txt", "Documents/b.txt", "Documents/c.txt"])
        for name in ["a.txt", "b.txt", "c.txt"] { try workspace.file(folder + "/" + name, bytes: 3) }
        let putBack = app.putBack

        app.restore(receipt)
        try await waitUntil { putBack.question != nil }
        #expect(putBack.question?.remaining == 2)
        await putBack.leave()
        #expect(putBack.question?.originalName == "b.txt")
        putBack.leaveAll()

        #expect(putBack.question == nil && !app.isRestoring)
        #expect(app.restoreMessage == "0 items put back. 3 left in the Trash, as you chose.")
        #expect(workspace.contents(of: workspace.homeTrash).count == 3)
        for name in ["a.txt", "b.txt", "c.txt"] { #expect(workspace.bytes(folder + "/" + name)?.count == 3) }
        let saved = try #require(try workspace.database.journal.receipt(id: receipt.id))
        #expect(saved.items.allSatisfy { $0.isRestorable })
    }

    @Test("The menu bar's Trash row shows every Trash's size, and Empty asks first, in the panel")
    func menuBarRow() async throws {
        let workspace = try TrashWorkspace()
        defer { workspace.remove() }
        let app = workspace.app
        let trash = workspace.trash
        try workspace.file(workspace.homeTrash + "/old download.dmg", bytes: 40_000)
        try workspace.file(workspace.homeTrash + "/notes.txt")
        try workspace.file(workspace.volumeTrash + "/footage.mov", bytes: 30_000)
        await app.refreshTrash(includingMail: false)
        #expect(trash.totalItemCount == 3 && trash.totalBytes >= 80_000 && trash.mail == .unknown)

        await app.askToEmptyTrash(from: .menuBar)
        var request = try #require(trash.request)
        #expect(request.title == "Empty the Trash on 2 disks permanently?")
        #expect(request.message.contains("3 items"))
        #expect(request.message.contains("That's the Trash on \(trash.rows[0].location.volumeName) and Backup."))
        // Closing the panel answers no.
        trash.dismissMessages(for: .menuBar)
        #expect(trash.request == nil && trash.totalItemCount == 3)
        #expect(app.emptyTrash(request) == nil)

        await app.askToEmptyTrash(from: .menuBar)
        request = try #require(trash.request)
        #expect(request.listings.count == 2)
        await app.emptyTrash(request)?.value
        #expect(workspace.contents(of: workspace.homeTrash).isEmpty && workspace.contents(of: workspace.volumeTrash).isEmpty)
        let outcome = try #require(trash.lastOutcome)
        #expect(outcome.origin == .menuBar && outcome.deletedCount == 3)
        #expect(TrashText.briefly(outcome).hasPrefix("Emptied: 3 items deleted permanently,"))
        #expect(trash.totalItemCount == 0)
        #expect(try workspace.database.journal.trashEmptyings().count == 2)
    }
}
