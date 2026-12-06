import Foundation
import GRDB
import RakerModel
import Testing

@testable import Persistence

@Suite("Storage monitor readings")
struct StorageSampleStoreTests {
    private static let disk = "F2CE1DC1-307C-41A8-9B73-31444C2E4326"
    private static let otherDisk = "11111111-2222-4333-8444-555555555555"
    /// 2026-12-06 10:00:00 UTC, on the hour.
    private static let start = Date(timeIntervalSince1970: 1_796_551_200)

    private static func sample(
        _ volume: String = disk, minutes: Double, available: UInt64 = 40_000_000_000
    ) -> StorageSample {
        StorageSample(
            volumeID: volume, observedAt: start.addingTimeInterval(minutes * 60),
            space: VolumeSpace(total: 500_000_000_000, free: available / 2, availableIncludingPurgeable: available))
    }

    @Test("Keeps the first reading of each hour, per volume, oldest first")
    func oneAnHour() throws {
        let store = try AppDatabase.inMemory().storageSamples
        try store.record(Self.sample(minutes: 0, available: 1))
        try store.record(Self.sample(minutes: 5, available: 2))
        try store.record(Self.sample(minutes: 59, available: 3))
        try store.record(Self.sample(minutes: 61, available: 4))
        let kept = try store.record(Self.sample(Self.otherDisk, minutes: 62, available: 5))
        #expect(kept.map(\.space.availableIncludingPurgeable) == [5])
        let disk = try store.samples(volumeID: Self.disk)
        #expect(disk.map(\.space.availableIncludingPurgeable) == [1, 4])
        #expect(disk.first == Self.sample(minutes: 0, available: 1))
    }

    @Test("Keeps 7 days and drops what a clock set back left in the future")
    func retention() throws {
        let store = try AppDatabase.inMemory().storageSamples
        for hour in 0...200 { try store.record(Self.sample(minutes: Double(hour) * 60)) }
        let kept = try store.samples(volumeID: Self.disk)
        #expect(kept.count == 169)
        #expect(kept.first?.observedAt == Self.start.addingTimeInterval(32 * 3_600))
        #expect(kept.last?.observedAt == Self.start.addingTimeInterval(200 * 3_600))

        // The clock goes back a day: the readings dated after the new one go, the rest stay,
        // and the new one isn't kept because its hour already has a reading.
        let back = try store.record(Self.sample(minutes: 176 * 60 + 30))
        #expect(back.last?.observedAt == Self.start.addingTimeInterval(176 * 3_600))
        #expect(back.count == 169 - 24)
        // So does another volume's, since the time of a newer reading can't be trusted either.
        try store.record(Self.sample(Self.otherDisk, minutes: 180 * 60))
        try store.record(Self.sample(minutes: 177 * 60 + 1))
        #expect(try store.samples(volumeID: Self.otherDisk).isEmpty)
    }

    @Test("The table refuses readings that can't be true, and values of the wrong type")
    func constraints() throws {
        let database = try AppDatabase.inMemory()
        let insert = "INSERT INTO storageSample (volumeId, observedAtMs, totalBytes, freeBytes, availableBytes) VALUES "
        try database.writer.write { db in
            try db.execute(sql: insert + "('\(Self.disk)', 0, 100, 10, 20)")
            for values in [
                "('\(Self.disk.lowercased())', 1, 100, 10, 20)",  // a lowercase UUID
                "('not a uuid', 2, 100, 10, 20)",
                "('\(Self.disk)', -1, 100, 10, 20)",  // before 1970
                "('\(Self.disk)', 3, 0, 0, 0)",  // an empty disk
                "('\(Self.disk)', 4, 100, 110, 110)",  // more free than the disk holds
                "('\(Self.disk)', 5, 100, 10, 5)",  // less available than is free
                "('\(Self.disk)', 6, 100, 10, 120)",  // more available than the disk holds
                "('\(Self.disk)', 'today', 100, 10, 20)",  // text where a number goes
                "('\(Self.disk)', 8, 100.5, 10, 20)",  // a fraction of a byte
                "('\(Self.disk)', 9, 100, NULL, 20)",
                "('\(Self.disk)', 0, 100, 10, 20)",  // the same volume and time twice
            ] {
                #expect(throws: DatabaseError.self) { try db.execute(sql: insert + values) }
            }
        }
        #expect(try database.storageSamples.samples(volumeID: Self.disk).count == 1)
    }

    @Test("A reading the table can't hold is refused before anything is written")
    func unrepresentable() throws {
        let store = try AppDatabase.inMemory().storageSamples
        try store.record(Self.sample(minutes: 0))
        let before1970 = StorageSample(
            volumeID: Self.disk, observedAt: Date(timeIntervalSince1970: -1),
            space: VolumeSpace(total: 100, free: 10, availableIncludingPurgeable: 20))
        let huge = StorageSample(
            volumeID: Self.disk, observedAt: Self.start.addingTimeInterval(7_200),
            space: VolumeSpace(total: .max, free: 10, availableIncludingPurgeable: 20))
        #expect(throws: StorageMonitorError.incompleteReading) { try store.record(before1970) }
        #expect(throws: StorageMonitorError.incompleteReading) { try store.record(huge) }
        #expect(try store.samples(volumeID: Self.disk) == [Self.sample(minutes: 0)])
    }

    @Test("A write that fails leaves the readings kept before it")
    func failedWrite() throws {
        let database = try AppDatabase.inMemory()
        try database.storageSamples.record(Self.sample(minutes: 0))
        try database.writer.write { db in
            try db.execute(
                sql: "CREATE TRIGGER refuseSample BEFORE INSERT ON storageSample BEGIN SELECT RAISE(ABORT, 'test'); END")
        }
        #expect(throws: DatabaseError.self) { try database.storageSamples.record(Self.sample(minutes: 8 * 24 * 60)) }
        // The removal of the older reading went with the failed insert.
        #expect(try database.storageSamples.samples(volumeID: Self.disk) == [Self.sample(minutes: 0)])
    }
}
