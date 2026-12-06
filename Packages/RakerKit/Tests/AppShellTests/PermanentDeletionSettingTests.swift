import FileSystemKit
import Foundation
import Persistence
import RakerModel
import Testing
@testable import AppShell

/// Settings kept in memory, never in the Mac's preferences.
private final class MemoryPreferences: PreferenceStore {
    private(set) var values: [String: Any] = [:]

    func object(forKey defaultName: String) -> Any? { values[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
}

/// A Tray kept in a database in memory, holding a cache a rule marks as rebuilding itself, an
/// item a rule says needs review, and a file the person chose in Largest Items.
private struct StagedTray {
    let folder: String
    let database: AppDatabase
    let cache: Finding
    let review: Finding
    let own: Finding

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-consent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        folder = try FileStatus.resolvedPath(base.path)
        cache = try Self.finding(folder + "/cache.bin", safety: .regenerable, rule: "test.cache")
        review = try Self.finding(folder + "/browser.bin", safety: .review, rule: "test.browsers")
        own = try Self.finding(folder + "/report.pdf", safety: .review, rule: nil)
        database = try AppDatabase.inMemory()
        try database.tray.save([
            TrayItem(finding: cache, source: .cleanup), TrayItem(finding: review, source: .cleanup),
            TrayItem(finding: own, source: .largest),
        ])
    }

    private static func finding(_ path: String, safety: SafetyLevel, rule: String?) throws -> Finding {
        try Data(repeating: 0x2A, count: 300_000).write(to: URL(fileURLWithPath: path))
        let identity = try FileStatus.of(path).identity
        return Finding(
            id: "\(rule ?? "largest"):\(path)", subject: .file(FileRef(path: path, identity: identity)),
            category: rule == nil ? "explore" : "caches.apps", safety: safety,
            size: SizeEstimate(logical: identity.size, allocated: identity.size, reclaimable: identity.size),
            evidence: rule.map { [.rule(id: $0)] } ?? [], explanation: "Test item", preselected: rule != nil
        )
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: folder)
    }
}

@Suite("Permanent deletion in the app", .serialized)
@MainActor
struct PermanentDeletionSettingTests {
    @Test("Off until the person turns it on, then kept across launches")
    func settingIsKept() throws {
        let staged = try StagedTray()
        defer { staged.remove() }
        let preferences = MemoryPreferences()
        let model = AppModel(database: staged.database, preferences: preferences)
        #expect(!model.permanentlyDeleteRebuildable)

        model.permanentlyDeleteRebuildable = true
        #expect(preferences.values[AppModel.permanentDeletionKey] as? Bool == true)
        #expect(AppModel(database: staged.database, preferences: preferences).permanentlyDeleteRebuildable)

        model.permanentlyDeleteRebuildable = false
        #expect(!AppModel(database: staged.database, preferences: preferences).permanentlyDeleteRebuildable)
        // Anything but a stored yes leaves it off.
        preferences.set("yes", forKey: AppModel.permanentDeletionKey)
        #expect(!AppModel(database: staged.database, preferences: preferences).permanentlyDeleteRebuildable)
    }

    @Test("By default the whole Tray goes to the Trash, and nothing asks to delete permanently")
    func trashByDefault() throws {
        let staged = try StagedTray()
        defer { staged.remove() }
        let model = AppModel(database: staged.database, preferences: MemoryPreferences())
        #expect(model.tray.count == 3)
        #expect(model.tray.items.allSatisfy { model.destination(of: $0.finding) == .trash })
        #expect(model.permanentDeletionNotice == nil)
        #expect(model.trayPlan(permanentDeletionConfirmed: true).deletedPermanently.isEmpty)
    }

    @Test("With the setting on, only the rule-marked cache is deleted permanently, and only once confirmed")
    func consent() throws {
        let staged = try StagedTray()
        defer { staged.remove() }
        let model = AppModel(database: staged.database, preferences: MemoryPreferences())
        model.permanentlyDeleteRebuildable = true

        #expect(model.destination(of: staged.cache) == .delete)
        #expect(model.destination(of: staged.review) == .trash)
        #expect(model.destination(of: staged.own) == .trash)
        let notice = try #require(model.permanentDeletionNotice)
        #expect(notice.count == 1)
        #expect(notice.trashCount == 2)
        #expect(notice.bytesFreedAtOnce == staged.cache.size.reclaimable)
        #expect(notice.title == "Delete 1 item permanently?")
        #expect(notice.confirmTitle == "Delete 1 Permanently and Clean")

        // Without the answer to that question, cleaning moves everything to the Trash.
        #expect(model.trayPlan(permanentDeletionConfirmed: false).deletedPermanently.isEmpty)
        #expect(model.trayPlan(permanentDeletionConfirmed: true).deletedPermanently.map(\.finding.id) == [staged.cache.id])
    }
}
