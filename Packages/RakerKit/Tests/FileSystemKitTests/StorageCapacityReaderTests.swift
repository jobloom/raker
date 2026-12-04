import FileSystemKit
import Foundation
import RakerModel
import Testing

@Suite("Capacity metadata")
struct StorageCapacityReaderTests {
    @Test("Reads a real local volume without enumerating its contents")
    func realVolume() throws {
        let sample = try StorageCapacityReader.read(containing: FileManager.default.temporaryDirectory.path)
        #expect(sample.isValid)
        #expect(sample.space.total > 0)
        #expect(sample.date.timeIntervalSinceNow > -10)
    }
}
