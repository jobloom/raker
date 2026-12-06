import Foundation
import RakerModel
import Testing
@testable import CleanEngine

/// The folder these tests were built into, which holds the `raker` command built with them.
private final class BuiltProducts {
    static var raker: URL {
        Bundle(for: BuiltProducts.self).bundleURL.deletingLastPathComponent().appendingPathComponent("raker")
    }
}

/// Runs the `raker` command built with these tests. Only for arguments that never scan or
/// clean anything, such as `--help`.
private func raker(_ arguments: String...) throws -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = BuiltProducts.raker
    process.arguments = arguments
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

@Suite("raker clean")
struct CleanCommandTests {
    @Test("Without --permanently-delete-rebuildable everything goes to the Trash")
    func trashByDefault() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let cache = try sandbox.finding(try sandbox.file("Library/Caches/com.example.App/data.bin"))
        let review = try sandbox.finding(try sandbox.file("Library/Caches/ms-playwright/chromium.bin"), safety: .review)

        for includeReview in [false, true] {
            let plan = CleanCommandOptions(includeReview: includeReview).plan(for: [cache, review], spaceBefore: nil)
            #expect(plan.items.map(\.finding.id) == (includeReview ? [cache.id, review.id] : [cache.id]))
            #expect(plan.items.allSatisfy { $0.destination == .trash })
        }
        let receipt = await sandbox.executor().execute(CleanCommandOptions().plan(for: [cache, review], spaceBefore: nil))
        #expect(receipt.items.map(\.outcomeDescription) == [CleanupReceipt.movedToTrashTitle])
        #expect(receipt.items.allSatisfy { $0.isRestorable })
    }

    @Test("--permanently-delete-rebuildable deletes exactly what the app's setting deletes")
    func flagMatchesTheApp() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let cachePath = try sandbox.file("Library/Caches/com.example.App/data.bin")
        let reviewPath = try sandbox.file("Library/Caches/ms-playwright/chromium.bin")
        let cache = try sandbox.finding(cachePath)
        let review = try sandbox.finding(reviewPath, safety: .review)

        for permanent in [false, true] {
            for includeReview in [false, true] {
                let options = CleanCommandOptions(includeReview: includeReview, permanentlyDeleteRebuildable: permanent)
                let command = options.plan(for: [cache, review], spaceBefore: nil)
                // The app plans whatever is in the Tray; give it the same items.
                let app = PlanBuilder.plan(for: command.items.map(\.finding), permanentlyDeleteRebuildable: permanent,
                                           spaceBefore: nil)
                #expect(command.items == app.items, "permanent: \(permanent), review: \(includeReview)")
                #expect(command.deletedPermanently.map(\.finding.id) == (permanent ? [cache.id] : []))
            }
        }

        let options = CleanCommandOptions(includeReview: true, permanentlyDeleteRebuildable: true)
        let receipt = await sandbox.executor().execute(options.plan(for: [cache, review], spaceBefore: nil))
        #expect(receipt.items.map(\.outcomeDescription) == [CleanupReceipt.deletedPermanentlyTitle, CleanupReceipt.movedToTrashTitle])
        #expect(!sandbox.exists(cachePath))
        #expect(try FileManager.default.contentsOfDirectory(atPath: sandbox.trash).count == 1)
    }

    @Test("raker clean's help explains the flag, and no other flag skips the Trash")
    func help() throws {
        let help = try raker("clean", "--help")
        #expect(help.status == 0)
        // Help wraps to the terminal's width; compare words, not lines.
        let text = help.output.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(text.contains("--permanently-delete-rebuildable"))
        #expect(text.contains("Everything goes to the Trash"))
        #expect(text.contains("can't be restored. Nothing else is ever deleted permanently."))
        #expect(!text.contains("--to-trash"))

        // The old flag for the opposite default is gone, so a script that passes it stops.
        #expect(try raker("clean", "--to-trash").status != 0)
    }
}
