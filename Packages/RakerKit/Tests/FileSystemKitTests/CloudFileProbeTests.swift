import Foundation
import Testing
@testable import FileSystemKit

@Suite("CloudFileProbe")
struct CloudFileProbeTests {
    @Test("Ordinary files and folders are local, and an item that can't be read is unknown")
    func localAndUnknown() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("raker-cloud-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let file = base.appendingPathComponent("file.bin")
        try Data(repeating: 1, count: 10).write(to: file)
        let probe = CloudFileProbe()
        // If ordinary items weren't local, nothing could ever be cleaned.
        #expect(probe.status(of: file.path) == .local)
        #expect(probe.status(of: base.path) == .local)
        #expect(probe.status(of: base.appendingPathComponent("missing").path) == .unknown)
        #expect(probe.mayBeSynced(base.appendingPathComponent("missing").path))
        #expect(!probe.mayBeSynced(file.path))
    }
}
