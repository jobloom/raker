import CryptoKit
import FileSystemKit
import Foundation
import GRDB
import RakerModel
import ScanEngine
import SpaceIndex
import Testing

@testable import AppShell
@testable import Persistence

private struct TimedOut: Error {}

@MainActor
private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw TimedOut() }
        try await Task.sleep(for: .milliseconds(20))
    }
}

/// A scanned folder and Raker's own state, in separate folders under the temporary directory.
private struct Workspace {
    let scanned: String
    let state: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-grew-\(UUID().uuidString)")
        for folder in ["folder/docs", "state"] {
            try FileManager.default.createDirectory(
                at: base.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        scanned = try FileStatus.resolvedPath(base.appendingPathComponent("folder").path)
        state = base.appendingPathComponent("state")
    }

    var snapshots: URL { state.appendingPathComponent("Snapshots") }

    func write(_ name: String, bytes: Int, value: UInt8 = 1) throws {
        try Data(repeating: value, count: bytes).write(to: URL(fileURLWithPath: scanned + "/" + name))
    }

    /// Every item in the scanned folder with its contents' SHA-256.
    func inventory() throws -> [String] {
        let enumerator = FileManager.default.enumerator(atPath: scanned)
        return try (enumerator?.allObjects as? [String] ?? []).sorted().map { path in
            var isFolder: ObjCBool = false
            FileManager.default.fileExists(atPath: scanned + "/" + path, isDirectory: &isFolder)
            guard !isFolder.boolValue else { return path + "/" }
            let data = try Data(contentsOf: URL(fileURLWithPath: scanned + "/" + path))
            return path + " " + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    }

    func remove() { try? FileManager.default.removeItem(at: state.deletingLastPathComponent()) }
}

@Suite("Saved scans in the app", .serialized)
@MainActor
struct SavedScansModelTests {
    private func scan(_ app: AppModel, _ folder: String) async throws -> ScanReport {
        app.scope = .folder(URL(fileURLWithPath: folder))
        let previous = app.report?.finishedAt
        app.startScan()
        try await waitUntil { app.phase == .finished && app.report?.finishedAt != previous }
        return try #require(app.report)
    }

    @Test("Saving and comparing scans leaves the scanned files, the live scan and the Tray alone")
    func saveAndCompare() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        try workspace.write("docs/report.bin", bytes: 50_000)
        try workspace.write("old.bin", bytes: 30_000)
        let app = AppModel(database: try AppDatabase.inMemory(), snapshotDirectory: workspace.snapshots)
        let model = app.savedScans
        model.minimumBytes = 1
        await model.refresh()
        #expect(model.hasLoaded && model.scans.isEmpty && model.problem == nil)

        let first = try await scan(app, workspace.scanned)
        await model.save(first)
        #expect(model.scans.count == 1 && model.isSaved(first))
        // The same scan isn't saved twice.
        await model.save(first)
        #expect(model.scans.count == 1)

        try workspace.write("docs/report.bin", bytes: 90_000, value: 2)
        try FileManager.default.removeItem(atPath: workspace.scanned + "/old.bin")
        let second = try await scan(app, workspace.scanned)
        let before = try workspace.inventory()
        await model.save(second)
        await model.comparisonFinished()
        #expect(model.scans.count == 2 && model.problem == nil && model.comparisonProblem == nil)
        #expect(model.folder == workspace.scanned)
        #expect(model.laterID == model.scans[0].id && model.earlierID == model.scans[1].id)
        let comparison = try #require(model.comparison)
        #expect(comparison.total.isExact)
        let grew = try #require(comparison.grew.first { $0.relativePath == "docs/report.bin" })
        #expect(grew.isExact && grew.bytes > 0)
        #expect(comparison.shrank.contains { $0.relativePath == "old.bin" && $0.after == .notRecorded(threshold: 1) })
        #expect(model.timeline.map(\.id) == [model.scans[1].id, model.scans[0].id])

        // History is never staged, and the live scan stays the one Raker made.
        #expect(app.tray.isEmpty)
        #expect(app.report?.finishedAt == second.finishedAt && app.report?.tree.count == second.tree.count)

        let newest = model.scans[0]
        await model.remove(.scan(newest))
        #expect(model.scans.count == 1 && model.isSaved(first) && !model.isSaved(second))
        #expect(model.laterID == model.scans.first?.id && model.earlierID == nil && model.comparison == nil)
        await model.remove(.all(count: 1))
        #expect(model.scans.isEmpty)
        let left = FileManager.default.enumerator(atPath: workspace.snapshots.path)?.allObjects as? [String] ?? []
        #expect(!left.contains { $0.hasSuffix(".rks") })
        #expect(try workspace.inventory() == before)
    }

    @Test("Without a folder for saved scans, nothing is saved and the screen says why")
    func unavailable() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        try workspace.write("a.bin", bytes: 20_000)
        let app = AppModel(database: try AppDatabase.inMemory())
        let model = app.savedScans
        #expect(!model.isAvailable)
        await model.refresh()
        #expect(model.problem != nil && model.scans.isEmpty)
        await model.save(try await scan(app, workspace.scanned))
        #expect(model.scans.isEmpty)
    }

    @Test("The store opens when What Grew first needs it, not when the app starts")
    func opensLazily() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        // A file no index lists, as a crash between a save's rename and its row can leave.
        let leftover = workspace.snapshots.appendingPathComponent("unknown/\(UUID().uuidString).rks")
        try FileManager.default.createDirectory(
            at: leftover.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: leftover)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -3_600)], ofItemAtPath: leftover.path)

        let app = AppModel(database: try AppDatabase.inMemory(), snapshotDirectory: workspace.snapshots)
        #expect(FileManager.default.fileExists(atPath: leftover.path))
        await app.savedScans.refresh()
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
    }

    @Test("Closing the window lets go of the comparison, and comparing again never reopens the store")
    func releaseComparison() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        try workspace.write("docs/report.bin", bytes: 50_000)
        let app = AppModel(database: try AppDatabase.inMemory(), snapshotDirectory: workspace.snapshots)
        let model = app.savedScans
        model.minimumBytes = 1
        await model.save(try await scan(app, workspace.scanned))
        try workspace.write("docs/report.bin", bytes: 90_000, value: 2)
        await model.save(try await scan(app, workspace.scanned))
        await model.comparisonFinished()
        let grew = try #require(model.comparison).grew
        let before = try workspace.inventory()
        // A file no index lists, old enough that opening the store again would remove it.
        let leftover = workspace.snapshots.appendingPathComponent("unknown/\(UUID().uuidString).rks")
        try FileManager.default.createDirectory(
            at: leftover.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: leftover)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -3_600)], ofItemAtPath: leftover.path)

        app.releaseIdleScanDetails()
        #expect(model.comparison == nil && !model.isComparing && app.report == nil)
        #expect(model.scans.count == 2 && model.laterID == model.scans[0].id && model.earlierID == model.scans[1].id)

        // What Grew appears again: the same pair is compared, with the store opened once.
        await model.refresh()
        await model.comparisonFinished()
        #expect(try #require(model.comparison).grew == grew)
        #expect(FileManager.default.fileExists(atPath: leftover.path))
        #expect(try workspace.inventory() == before)
        #expect(app.tray.isEmpty)
    }

    @Test("Saving removes the older scans retention no longer keeps, and says so")
    func retention() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        try workspace.write("a.bin", bytes: 20_000)
        let database = try AppDatabase.inMemory()
        let app = AppModel(database: database, snapshotDirectory: workspace.snapshots)
        let model = app.savedScans
        model.minimumBytes = 1
        // Opened now, so the scans below age out when the next one is saved, not on opening.
        await model.refresh()
        let report = try await scan(app, workspace.scanned)
        // Two scans from one day 40 days ago: only the newer of them stays.
        let day = Calendar.current.startOfDay(for: Date(timeIntervalSinceNow: -40 * 86_400))
            .addingTimeInterval(10 * 3_600)
        let store = database.snapshots(directory: workspace.snapshots)
        var old: [ScanSnapshotSummary] = []
        for offset in [0.0, 60] {
            let earlier = ScanReport(
                scope: report.scope, tree: report.tree, duration: report.duration, completed: true,
                finishedAt: day.addingTimeInterval(offset), volumeID: report.volumeID)
            old.append(try store.save(SnapshotCapture.make(earlier, minimumBytes: 1)))
        }
        await model.save(report)
        #expect(model.scans.count == 2)
        #expect(!model.scans.contains { $0.id == old[0].id } && model.scans.contains { $0.id == old[1].id })
        #expect(model.notice?.contains("Removed 1 older saved scan") == true)
    }

    @Test("Only scans of the same disk are offered for comparison, and records it can't read can be removed")
    func choices() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        let database = try AppDatabase.inMemory()
        let store = database.snapshots(directory: workspace.snapshots)
        let disk = "F2CE1DC1-307C-41A8-9B73-31444C2E4326"
        let now = Date().timeIntervalSince1970
        let older = Self.snapshot(at: now - 300, volume: disk, bytes: 100)
        let otherDisk = Self.snapshot(at: now - 200, volume: "11111111-2222-4333-8444-555555555555", bytes: 150)
        let noDisk = Self.snapshot(at: now - 150, volume: nil, bytes: 175)
        let newer = Self.snapshot(at: now - 100, volume: disk, bytes: 200)
        for scan in [older, otherDisk, noDisk, newer] { try store.save(scan) }
        let damaged = UUID().uuidString
        try await database.writer.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA ignore_check_constraints = ON")
            try db.execute(
                sql: """
                    INSERT INTO savedScan (id, rootPath, capturedAtMs, volumeId, requestedMinimumBytes, minimumBytes,
                        scannedItemCount, retainedItemCount, rootLogicalBytes, rootAllocatedBytes, rootReclaimableBytes,
                        crossesMountPoints, gapCount, unmeasuredCount)
                    VALUES (?, '/Users/example/Downloads', 0, NULL, 1, 1, -3, 1, 0, 0, NULL, 0, 0, 0)
                    """, arguments: [damaged])
            try db.execute(sql: "PRAGMA ignore_check_constraints = OFF")
        }

        let model = SavedScansModel(database: database, directory: workspace.snapshots)
        await model.refresh()
        await model.comparisonFinished()
        #expect(model.laterChoices.map(\.id) == [newer.summary.id, otherDisk.summary.id, older.summary.id])
        #expect(model.laterID == newer.summary.id && model.earlierID == older.summary.id)
        #expect(model.earlierChoices.map(\.id) == [older.summary.id])
        #expect(model.comparison?.total.after == 200 && model.comparison?.total.before == 100)
        #expect(model.timeline.map(\.id) == [older.summary.id, newer.summary.id])

        // A later scan with nothing earlier on its disk leaves nothing to compare.
        model.selectLater(otherDisk.summary.id)
        await model.comparisonFinished()
        #expect(model.earlierChoices.isEmpty && model.earlierID == nil && model.comparison == nil)

        #expect(model.unreadable.map(\.id) == [damaged])
        await model.remove(.unreadable(model.unreadable[0]))
        #expect(model.unreadable.isEmpty && model.scans.count == 4 && model.problem == nil)
    }

    @Test("The timeline marks cleanups that removed items from the folder, and sudden growth")
    func marks() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        let database = try AppDatabase.inMemory()
        let store = database.snapshots(directory: workspace.snapshots)
        let disk = "F2CE1DC1-307C-41A8-9B73-31444C2E4326"
        let gigabyte = SavedScansModel.suddenGrowthPerDay
        // One scan a day apart or more, so the standard retention keeps them all.
        let base = Calendar.current.startOfDay(for: Date(timeIntervalSinceNow: -20 * 86_400))
            .addingTimeInterval(9 * 3_600).timeIntervalSince1970
        let day = 86_400.0
        let scans = [
            Self.snapshot(at: base, volume: disk, bytes: gigabyte),
            // 900 MB in a day: not sudden.
            Self.snapshot(at: base + day, volume: disk, bytes: gigabyte * 19 / 10),
            // 3.1 GB in two days: sudden.
            Self.snapshot(at: base + 3 * day, volume: disk, bytes: gigabyte * 5),
            // 1 GB in a week: not sudden.
            Self.snapshot(at: base + 10 * day, volume: disk, bytes: gigabyte * 6),
        ]
        for scan in scans { try store.save(scan) }

        let journal = database.journal
        func item(_ path: String, _ bytes: UInt64, _ outcome: ItemOutcome, restored: Bool = false) -> ExecutedItem {
            ExecutedItem(
                findingID: UUID().uuidString, path: path, destination: .trash,
                size: SizeEstimate(logical: bytes, allocated: bytes, reclaimable: nil), outcome: outcome,
                restoredAt: restored ? Date(timeIntervalSince1970: base + 2 * day + 60) : nil)
        }
        func receipt(at time: TimeInterval, _ items: [ExecutedItem]) -> CleanupReceipt {
            CleanupReceipt(
                id: UUID(), startedAt: Date(timeIntervalSince1970: time), finishedAt: Date(timeIntervalSince1970: time),
                items: items, spaceBefore: nil, spaceAfter: nil)
        }
        let folder = "/Users/example/Downloads"
        let between = receipt(
            at: base + 2 * day,
            [
                item(folder + "/a.dmg", 700, .movedToTrash(trashPath: "/Users/example/.Trash/a.dmg")),
                item(folder + "/cache", 300, .deleted),
                // Put back since, skipped, and next to the folder rather than in it: none of them count.
                item(folder + "/b.zip", 5_000, .movedToTrash(trashPath: "/Users/example/.Trash/b.zip"), restored: true),
                item(folder + "/c.zip", 5_000, .skipped(.missing)),
                item(folder + "x/d.zip", 5_000, .deleted),
            ])
        let beforeFirstScan = receipt(at: base - day, [item(folder + "/e.dmg", 100, .deleted)])
        let elsewhere = receipt(at: base + 5 * day, [item("/Users/example/Desktop/f.dmg", 100, .deleted)])
        for cleanup in [between, beforeFirstScan, elsewhere] {
            try journal.save(cleanup)
            try journal.finish(cleanup)
        }
        // Still running in this process: not marked until it's over.
        try journal.save(receipt(at: base + 4 * day, [item(folder + "/g.dmg", 100, .deleted)]))

        let model = SavedScansModel(database: database, directory: workspace.snapshots)
        await model.refresh()
        await model.comparisonFinished()
        #expect(model.timeline.map(\.id) == scans.map(\.summary.id))
        #expect(model.marks.map(\.date) == [between.finishedAt, scans[2].summary.capturedAt])
        #expect(model.marks.map(\.kind) == [
            .cleanup(bytes: 1_000, items: 2),
            .suddenGrowth(
                bytes: gigabyte * 31 / 10, size: gigabyte * 5, since: scans[1].summary.capturedAt, isExact: true),
        ])
    }

    @Test("Growth is sudden at 1 GB or more a day, counting at least one day, and as measured when a scan missed some")
    func suddenGrowth() throws {
        let gigabyte = SavedScansModel.suddenGrowthPerDay
        let disk = "F2CE1DC1-307C-41A8-9B73-31444C2E4326"
        let scans = [(0.0, gigabyte), (1, gigabyte * 3 / 2), (2, gigabyte * 5 / 2), (74, gigabyte * 4), (98, gigabyte)]
            .map { hours, bytes in Self.snapshot(at: 1_700_000_000 + hours * 3_600, volume: disk, bytes: bytes).summary }
        // 500 MB in an hour isn't, 1 GB in an hour is, 1.5 GB in three days isn't, and shrinking never is.
        let marks = SavedScansModel.suddenGrowth(in: scans)
        #expect(
            marks.map(\.kind) == [
                .suddenGrowth(bytes: gigabyte, size: gigabyte * 5 / 2, since: scans[1].capturedAt, isExact: true)
            ])
        // A scan that couldn't read some locations still marks its growth, as measured.
        let incomplete = ScanSnapshotSummary(
            rootPath: scans[2].rootPath, capturedAt: scans[2].capturedAt, volumeID: disk, minimumBytes: 1,
            scannedItemCount: 2, retainedItemCount: 2, rootSize: scans[2].rootSize, gapCount: 1)
        let measured = SavedScansModel.suddenGrowth(in: [scans[1], incomplete])
        #expect(
            measured.map(\.kind) == [
                .suddenGrowth(bytes: gigabyte, size: gigabyte * 5 / 2, since: scans[1].capturedAt, isExact: false)
            ])
        let text = WhatGrewView.markText(try #require(measured.first))
        #expect(text.hasPrefix("Grew by "))
        #expect(text.hasSuffix(", as measured: one of these scans couldn't read some locations"))
        #expect(SavedScansModel.isInside(Array("/a/b".utf8), Array("/".utf8)))
        #expect(SavedScansModel.isInside(Array("/a".utf8), Array("/a".utf8)))
        #expect(!SavedScansModel.isInside(Array("/ab".utf8), Array("/a".utf8)))
    }

    @Test("The timeline's size axis fits the folder's sizes, at least 5% of the largest high and never below zero")
    func sizeDomain() {
        let gigabyte = 1_000_000_000.0
        let cases: [[UInt64]] = [
            [200_000_000_000, 209_000_000_000], [300_000_000_000, 300_000_000_000], [1_000_000, 100_000_000_000], [5],
        ]
        for sizes in cases {
            let domain = WhatGrewView.sizeDomain(sizes)
            let high = Double(sizes.max() ?? 0)
            #expect(sizes.allSatisfy { domain.contains(Double($0)) })
            #expect(domain.lowerBound >= 0 && domain.upperBound - domain.lowerBound >= high * 0.05)
        }
        // A large folder that grew by 9 GB fills most of the chart instead of a sliver above zero.
        let grown = WhatGrewView.sizeDomain([200_000_000_000, 209_000_000_000])
        #expect(grown.lowerBound > 190 * gigabyte && grown.upperBound < 220 * gigabyte)
        // Unchanged: a band around the size, wide enough for distinct labels.
        let unchanged = WhatGrewView.sizeDomain([300_000_000_000, 300_000_000_000])
        #expect(abs(unchanged.lowerBound - 291 * gigabyte) < 1 && abs(unchanged.upperBound - 309 * gigabyte) < 1)
        #expect(WhatGrewView.sizeDomain([]) == 0...1 && WhatGrewView.sizeDomain([0, 0]) == 0...1)
    }

    @Test("Retention periods are kept with the saved scans, and periods that would remove some ask first")
    func changeRetention() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        let database = try AppDatabase.inMemory()
        let store = database.snapshots(directory: workspace.snapshots)
        let disk = "F2CE1DC1-307C-41A8-9B73-31444C2E4326"
        // Two scans of one day, ten days ago: the standard periods would keep only the newer.
        let morning = Calendar.current.startOfDay(for: Date(timeIntervalSinceNow: -10 * 86_400))
            .addingTimeInterval(9 * 3_600).timeIntervalSince1970
        let older = Self.snapshot(at: morning, volume: disk, bytes: 100)
        let newer = Self.snapshot(at: morning + 3_600, volume: disk, bytes: 200)
        let fortnight = SnapshotRetention(everyScanDays: 14)
        try store.setRetention(fortnight)
        for scan in [older, newer] { try store.save(scan) }

        let model = SavedScansModel(database: database, directory: workspace.snapshots)
        await model.refresh()
        #expect(model.retention == fortnight && model.scans.count == 2)

        // Longer periods remove nothing, so they apply at once.
        let longer = SnapshotRetention(everyScanDays: 14, dailyDays: 90)
        await model.changeRetention(longer)
        #expect(model.pendingRemoval == nil && model.retention == longer)
        #expect(try store.retention() == longer)

        // Another process, such as raker snapshots capture, saves a scan of the same day meanwhile.
        let between = Self.snapshot(at: morning + 60, volume: disk, bytes: 150)
        try store.save(between)

        // Shorter periods would remove the two older scans of that day, counted afresh: nothing
        // changes until the person agrees, and the question names both.
        let shorter = SnapshotRetention(everyScanDays: 1, dailyDays: 90)
        await model.changeRetention(shorter)
        #expect(model.pendingRemoval == .expired(shorter, count: 2))
        #expect(model.retention == longer && model.scans.count == 3)
        #expect(try store.retention() == longer && store.list().count == 3)
        let question = WhatGrewView.removalMessage(try #require(model.pendingRemoval))
        #expect(question.hasPrefix(shorter.summary) && question.contains("forgets the 2 saved scans"))
        // Saying no, as the dialog's Cancel does, keeps everything.
        model.pendingRemoval = nil
        #expect(try store.retention() == longer && store.list().count == 3)

        await model.changeRetention(shorter)
        await model.remove(try #require(model.pendingRemoval))
        #expect(model.retention == shorter && model.scans.map(\.id) == [newer.summary.id])
        #expect(try store.retention() == shorter)
        #expect(model.notice?.contains("Removed 2 older saved scans") == true)

        // Another model, as after a relaunch, reads the same periods.
        let reopened = SavedScansModel(database: database, directory: workspace.snapshots)
        await reopened.refresh()
        #expect(reopened.retention == shorter)
    }

    @Test("Each listed folder gets its size at every saved scan of the timeline, with gaps where it wasn't saved")
    func history() async throws {
        let workspace = try Workspace()
        defer { workspace.remove() }
        let database = try AppDatabase.inMemory()
        let store = database.snapshots(directory: workspace.snapshots)
        let disk = "F2CE1DC1-307C-41A8-9B73-31444C2E4326"
        let start = Calendar.current.startOfDay(for: Date(timeIntervalSinceNow: -5 * 86_400))
            .addingTimeInterval(9 * 3_600).timeIntervalSince1970
        func scan(day: Double, movies: UInt64?) -> ScanSnapshot {
            let date = Date(timeIntervalSince1970: 1_700_000_000)
            func entry(_ path: String, _ bytes: UInt64, items: Int) -> SnapshotEntry {
                SnapshotEntry(
                    relativePath: path, kind: .folder, size: SizeEstimate(logical: bytes, allocated: bytes, reclaimable: nil),
                    modificationDate: date, itemCount: items)
            }
            let total = 1_000 + (movies ?? 0)
            let entries = [entry("", total, items: 1)] + (movies.map { [entry("Movies", $0, items: 0)] } ?? [])
            let summary = ScanSnapshotSummary(
                rootPath: "/Users/example/Downloads", capturedAt: Date(timeIntervalSince1970: start + day * 86_400),
                volumeID: disk, minimumBytes: 10, scannedItemCount: entries.count, retainedItemCount: entries.count,
                rootSize: SizeEstimate(logical: total, allocated: total, reclaimable: nil))
            return ScanSnapshot(summary: summary, entries: entries)
        }
        let scans = [scan(day: 0, movies: 100), scan(day: 1, movies: nil), scan(day: 2, movies: 300)]
        for scan in scans { try store.save(scan) }

        let model = SavedScansModel(database: database, directory: workspace.snapshots)
        await model.refresh()
        await model.comparisonFinished()
        await model.historyLoaded()
        let movies = try #require(model.comparison?.grew.first { $0.relativePath == "Movies" })
        let history = try #require(model.history)
        #expect(history.dates == scans.map(\.summary.capturedAt))
        #expect(history.sizes[movies.id] == [100, nil, 300])

        model.releaseComparison()
        #expect(model.history == nil)
    }

    @Test("A long timeline is read for the sparklines at most 40 times, spread over it from the first scan to the last")
    func sparklineSpread() {
        let long = Array(0..<200)
        let spread = SavedScansModel.spread(long, count: SavedScansModel.sparklineScans)
        #expect(spread.count == 40 && spread.first == 0 && spread.last == 199)
        #expect(zip(spread, spread.dropFirst()).allSatisfy { $0 < $1 && $1 - $0 <= 6 })
        #expect(SavedScansModel.spread(Array(0..<41), count: 40).count == 40)
        #expect(SavedScansModel.spread(Array(0..<40), count: 40) == Array(0..<40))
        #expect(SavedScansModel.spread([7], count: 40) == [7])
    }

    /// A saved scan of /Users/example/Downloads holding one file.
    static func snapshot(at time: TimeInterval, volume: String?, bytes: UInt64) -> ScanSnapshot {
        let size = SizeEstimate(logical: bytes, allocated: bytes, reclaimable: nil)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let entries = [
            SnapshotEntry(relativePath: "", kind: .folder, size: size, modificationDate: date, itemCount: 1),
            SnapshotEntry(relativePath: "clip.mov", kind: .file, size: size, modificationDate: date, itemCount: 0),
        ]
        let summary = ScanSnapshotSummary(
            rootPath: "/Users/example/Downloads",
            capturedAt: Date(timeIntervalSince1970: (time * 1_000).rounded() / 1_000),
            volumeID: volume, minimumBytes: 1, scannedItemCount: 2, retainedItemCount: 2, rootSize: size)
        return ScanSnapshot(summary: summary, entries: entries)
    }
}
