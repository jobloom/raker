import FileSystemKit
import Foundation
import RakerModel
import Testing

@Suite("Reading a volume's space")
struct VolumeReadingTests {
    @Test("Reads this Mac's volume: its identity in uppercase and a consistent size")
    func realVolume() throws {
        let now = Date()
        let reading = try VolumeInfo.reading(containing: FileManager.default.temporaryDirectory.path, at: now)
        #expect(UUID(uuidString: reading.volumeID)?.uuidString == reading.volumeID)
        #expect(reading.volumeID == VolumeInfo.identifier(containing: FileManager.default.temporaryDirectory.path))
        #expect(!reading.volumeName.isEmpty)
        #expect(reading.observedAt == now)
        let space = reading.space
        #expect(space.total > 0 && space.free <= space.availableIncludingPurgeable)
        #expect(space.availableIncludingPurgeable <= space.total)
    }

    @Test("A path that doesn't exist is an error, never a reading of zero bytes")
    func missingPath() {
        #expect(throws: (any Error).self) {
            try VolumeInfo.reading(containing: "/nonexistent-\(UUID().uuidString)/x")
        }
    }
}
