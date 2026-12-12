import FileSystemKit
import Foundation
import Persistence
import RakerModel
import Synchronization
import Testing
@testable import CleanEngine

/// What a list noted about an item beyond its device, inode, size and date (`ItemWitness`), checked
/// by the cleanup right before the item goes: a folder keeps its device and inode while what's in it
/// changes, so the witness is what tells. Everything runs in a temporary folder with a folder playing
/// the Trash.
@Suite("Witnesses, checked right before an item goes")
struct WitnessTests {
    static let kind = "test.witness"

    /// A folder with a file in it, staged by the person, with a witness noting `value`.
    private func folder(_ sandbox: Sandbox, witness value: String?) throws -> (path: String, finding: Finding) {
        let file = try sandbox.file("Library/Application Support/com.example.thing/data.bin")
        let path = (file as NSString).deletingLastPathComponent
        var evidence: [Evidence] = [.owner(name: "Thing", bundleID: nil)]
        if let value { evidence.append(.custom(kind: Self.kind, values: [value])) }
        let finding = Finding(
            id: "test:" + path, subject: .file(FileRef(path: path, identity: try FileStatus.of(path).identity)),
            category: "test", safety: .review, size: SizeEstimate(logical: 1, allocated: 1, reclaimable: 1),
            evidence: evidence, explanation: "Test folder")
        return (path, finding)
    }

    private func executor(_ sandbox: Sandbox, witnesses: [ItemWitness]) -> CleanupExecutor {
        CleanupExecutor(homeDirectory: sandbox.home, trash: FolderTrash(folder: sandbox.trash), apps: FakeApps(),
                        journal: try! JournalStore.inMemory(), volumePath: sandbox.root, witnesses: witnesses)
    }

    private func trashIsEmpty(_ sandbox: Sandbox) -> Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: sandbox.trash)) ?? []).isEmpty
    }

    @Test("A folder whose witness no longer holds stays, though its device and inode are the same; one that's gone is missing")
    func changedOrGone() async throws {
        for (verdict, outcome) in [(ItemWitness.Verdict.changed, ItemOutcome.skipped(.changedSinceScan)),
                                   (.gone, .skipped(.missing))] {
            let sandbox = try Sandbox()
            defer { sandbox.remove() }
            let (path, finding) = try folder(sandbox, witness: "listed")
            // What the check was given, each time it was asked.
            let asked = Mutex<[[String]?]>([])
            let witness = ItemWitness(kind: Self.kind) { checked in
                asked.withLock { $0.append(checked.witnessValues(Self.kind)) }
                return verdict
            }
            let executor = executor(sandbox, witnesses: [witness])
            let plan = PlanBuilder.plan(for: [finding], spaceBefore: nil)
            #expect(executor.preview(plan) == [outcome == .skipped(.missing) ? .missing : .changedSinceScan])
            let receipt = await executor.execute(plan)
            #expect(receipt.items.map(\.outcome) == [outcome])
            #expect(sandbox.exists(path) && trashIsEmpty(sandbox))
            #expect(asked.withLock { $0 } == [["listed"], ["listed"]])
        }
    }

    @Test("A folder whose witness holds goes to the Trash as any item does")
    func holds() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let (path, finding) = try folder(sandbox, witness: "listed")
        let receipt = await executor(sandbox, witnesses: [ItemWitness(kind: Self.kind) { _ in .holds }])
            .execute(PlanBuilder.plan(for: [finding], spaceBefore: nil))
        guard case .movedToTrash = receipt.items.first?.outcome else {
            Issue.record("\(String(describing: receipt.items.first?.outcome))")
            return
        }
        #expect(!sandbox.exists(path))
    }

    @Test("A witness the cleanup has no check for keeps the item where it is")
    func unknownWitness() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let (path, finding) = try folder(sandbox, witness: "listed")
        let other = ItemWitness(kind: "other.witness") { _ in .holds }
        for witnesses in [[], [other]] {
            let executor = executor(sandbox, witnesses: witnesses)
            let plan = PlanBuilder.plan(for: [finding], spaceBefore: nil)
            #expect(executor.preview(plan) == [.changedSinceScan])
            let receipt = await executor.execute(plan)
            #expect(receipt.items.map(\.outcome) == [.skipped(.changedSinceScan)])
            #expect(sandbox.exists(path) && trashIsEmpty(sandbox))
        }
    }

    @Test("Evidence that isn't a witness needs no check, and a finding names each witness it carries once")
    func notAWitness() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        var (path, finding) = try folder(sandbox, witness: nil)
        finding.evidence.append(.custom(kind: "homebrew.cask", values: ["thing"]))
        #expect(finding.witnessKinds.isEmpty)
        let receipt = await executor(sandbox, witnesses: []).execute(PlanBuilder.plan(for: [finding], spaceBefore: nil))
        guard case .movedToTrash = receipt.items.first?.outcome else {
            Issue.record("\(String(describing: receipt.items.first?.outcome))")
            return
        }
        #expect(!sandbox.exists(path))

        finding.evidence += [.custom(kind: Self.kind, values: ["a"]), .custom(kind: Self.kind, values: ["b"]),
                             .custom(kind: "b.witness", values: [])]
        #expect(finding.witnessKinds == [Self.kind, "b.witness"])
        #expect(finding.witnessValues(Self.kind) == ["a"])
        #expect(finding.witnessValues("missing.witness") == nil)
    }
}
