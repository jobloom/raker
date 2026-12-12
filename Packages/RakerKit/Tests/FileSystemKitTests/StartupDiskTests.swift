import Darwin
import Foundation
import Testing
@testable import FileSystemKit

@Suite("The startup disk's layout")
struct StartupDiskTests {
    @Test("A Data volume folder is shown at the root only when the root's is the same folder, as a firmlink makes it")
    func shownAtRoot() throws {
        let fixture = try FixtureTree()
        defer { fixture.remove() }
        try fixture.directory("System/Volumes/Data/Users/alex")
        try fixture.directory("System/Volumes/Data/usr/local")
        try fixture.directory("System/Volumes/Data/.fseventsd")
        // The root's own usr, which isn't the Data volume's.
        try fixture.directory("usr/bin")
        try fixture.symlink("Users", to: "System/Volumes/Data/Users")
        let disk = StartupDisk(root: fixture.path, dataVolume: fixture.absolute("System/Volumes/Data"))

        #expect(disk.isShownAtRoot("Users"))
        #expect(!disk.isShownAtRoot("usr"))
        #expect(!disk.isShownAtRoot(".fseventsd"))
        #expect(!disk.isShownAtRoot(""))
        #expect(!disk.isShownAtRoot("Users/alex"))

        let shown: Set<String> = ["Users"]
        #expect(disk.pathShown(forWalkPath: disk.dataVolume + "/Users/alex", shownAtRoot: shown) == fixture.absolute("Users/alex"))
        #expect(disk.pathShown(forWalkPath: disk.dataVolume + "/usr/local", shownAtRoot: shown) == disk.dataVolume + "/usr/local")
        // A name that only starts like a shown folder's isn't in it.
        #expect(disk.pathShown(forWalkPath: disk.dataVolume + "/UsersOld", shownAtRoot: shown) == disk.dataVolume + "/UsersOld")
        #expect(disk.pathShown(forWalkPath: "/elsewhere/Users", shownAtRoot: shown) == "/elsewhere/Users")
    }

    @Test("Volumes belong to the container their device names")
    func containers() {
        #expect(Mount(path: "/", device: "/dev/disk3s1s1", type: "apfs").container == "disk3")
        #expect(Mount(path: "/System/Volumes/Data", device: "/dev/disk3s5", type: "apfs").container == "disk3")
        #expect(Mount(path: "/System/Volumes/xarts", device: "/dev/disk1s2", type: "apfs").container == "disk1")
        #expect(Mount(path: "/Volumes/Backup", device: "/dev/disk12s1", type: "apfs").container == "disk12")
        #expect(Mount(path: "/System/Volumes/Data/home", device: "map auto_home", type: "autofs").container == nil)
        #expect(Mount(path: "/dev", device: "devfs", type: "devfs").container == nil)
    }

    @Test("The volumes measured as one item each add up, and a measured disk keeps its numbers")
    func volumeTotals() {
        let volumes = StartupDisk.Volumes(diskName: "Test HD", system: 5_000, others: [
            .init(mountPath: "/System/Volumes/Preboot", usedBytes: 2_000), .init(mountPath: "/System/Volumes/VM", usedBytes: 1_000),
        ])
        #expect(volumes.bytes == 8_000)
        #expect(StartupDisk.Volumes(diskName: "Test HD", system: nil).bytes == 0)
        let disk = StartupDisk(root: "/", dataVolume: "/System/Volumes/Data", volumes: volumes)
        #expect(disk.measured() == disk)
    }

    @Test("This Mac's startup disk: the sealed system volume and the disk's other volumes report what they use")
    func thisMac() throws {
        // Asks only the volumes themselves; nothing on them is opened or listed.
        guard let disk = StartupDisk.current() else { return }
        #expect(disk.root == "/" && disk.dataVolume == "/System/Volumes/Data")
        let volumes = disk.measuredVolumes()
        #expect(!volumes.diskName.isEmpty)
        #expect((volumes.system ?? 0) > 0)
        #expect(!volumes.others.contains { $0.mountPath == "/" || $0.mountPath == "/System/Volumes/Data" })
        // Every other volume is in the startup disk's container.
        let container = try #require(Mount.of("/")?.container)
        #expect(volumes.others.allSatisfy { Mount.of($0.mountPath)?.container == container })
    }
}
