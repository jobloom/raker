import Foundation
import RakerModel
import Testing

private func finding(safety: SafetyLevel, evidence: [Evidence]) -> Finding {
    let identity = FileIdentity(device: 1, inode: 2, size: 10, modificationTime: 0)
    return Finding(
        id: "test:/tmp/item", subject: .file(FileRef(path: "/tmp/item", identity: identity)), category: "test",
        safety: safety, size: SizeEstimate(logical: 10, allocated: 10, reclaimable: 10), evidence: evidence,
        explanation: "A test item."
    )
}

@Suite("Finding")
struct FindingTests {
    @Test("Only a rule can mark an item as rebuilding itself")
    func ruleMarkedRebuildable() {
        #expect(finding(safety: .regenerable, evidence: [.rule(id: "apps.caches")]).isRuleMarkedRebuildable)
        #expect(finding(safety: .regenerable, evidence: [.owner(name: "Example", bundleID: nil), .rule(id: "apps.caches")])
            .isRuleMarkedRebuildable)
        // A rule that says the item needs review, and a rebuildable item no rule found.
        #expect(!finding(safety: .review, evidence: [.rule(id: "dev.archives")]).isRuleMarkedRebuildable)
        #expect(!finding(safety: .expert, evidence: [.rule(id: "system")]).isRuleMarkedRebuildable)
        #expect(!finding(safety: .regenerable, evidence: []).isRuleMarkedRebuildable)
        #expect(!finding(safety: .regenerable, evidence: [.downloadedFrom("example.com")]).isRuleMarkedRebuildable)
    }
}
