import Foundation
import Testing

/// The folder these tests were built into, which holds the `raker` command built with them.
private final class BuiltCommand {
    static var raker: URL {
        Bundle(for: BuiltCommand.self).bundleURL.deletingLastPathComponent().appendingPathComponent("raker")
    }
}

/// Runs the built `raker`. Only `--help`, or commands pointed at a fixture home folder with
/// `--home`, which read nothing else: no real backups, media or Raker database.
private func raker(_ arguments: [String]) throws -> (status: Int32, output: Data) {
    let process = Process()
    process.executableURL = BuiltCommand.raker
    process.arguments = arguments
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, data)
}

/// Help wraps to the terminal's width; compare words, not lines.
private func words(_ data: Data) -> String {
    String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

private func json(_ data: Data) throws -> Any {
    try JSONSerialization.jsonObject(with: data)
}

@Suite("raker screenshots, media and device-backups")
struct MediaAndBackupCommandTests {
    @Test("screenshots and media are Explore's commands, device-backups Clean's, and each says it changes nothing")
    func registered() throws {
        let help = try raker(["--help"])
        #expect(help.status == 0)
        let text = words(help.output)
        let explore = try #require(text.range(of: "EXPLORE SUBCOMMANDS:"))
        let clean = try #require(text.range(of: "CLEAN SUBCOMMANDS:"))
        let apps = try #require(text.range(of: "APPS SUBCOMMANDS:"))
        let exploreCommands = text[explore.upperBound ..< clean.lowerBound]
        let cleanCommands = text[clean.upperBound ..< apps.lowerBound]
        #expect(exploreCommands.contains("screenshots List screenshots and screen recordings by month. Nothing is changed."))
        #expect(exploreCommands.contains("media Show what Music, TV and Podcasts keep downloaded. Nothing is changed."))
        #expect(cleanCommands.contains(
            "device-backups List iPhone, iPad and iPod backups and the software Finder downloaded for them. Nothing is changed."))

        let backups = words(try raker(["device-backups", "--help"]).output)
        #expect(backups.contains("A backup may be the only copy of what was on a device"))
        #expect(backups.contains("asks first and moves it to the Trash"))
        let shots = words(try raker(["screenshots", "--help"]).output)
        #expect(shots.contains("--no-spotlight") && shots.contains("moves them to the Trash"))
    }

    @Test("raker device-backups --json lists a fixture backup with its device, model, version and date, and the iOS Files total")
    func deviceBackupsJSON() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let backup = "Library/Application Support/MobileSync/Backup/00008120-000A1B2C3D4E5F60"
        try fixture.file(backup + "/a0/a0cafe", bytes: 50_000)
        let info: [String: Any] = [
            "Device Name": "Alex’s iPhone", "Product Name": "iPhone 14 Pro", "Product Type": "iPhone15,2",
            "Product Version": "17.1", "Last Backup Date": Date(timeIntervalSince1970: 1_764_000_000),
            "Serial Number": "FAKESERIAL01",
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: fixture.path + "/" + backup + "/Info.plist"))
        try fixture.file("Library/iTunes/iPad Software Updates/iPad13,4_18.2_22C152_Restore.ipsw", bytes: 40_000)

        let run = try raker(["device-backups", "--home", fixture.path, "--json"])
        #expect(run.status == 0)
        #expect(!String(decoding: run.output, as: UTF8.self).contains("FAKESERIAL01"))
        let listing = try #require(try json(run.output) as? [String: Any])
        #expect(listing["backupFolder"] as? String == "readable")
        let backups = try #require(listing["backups"] as? [[String: Any]])
        #expect(backups.count == 1)
        #expect(backups[0]["deviceName"] as? String == "Alex’s iPhone")
        #expect(backups[0]["model"] as? String == "iPhone 14 Pro")
        #expect(backups[0]["systemVersion"] as? String == "17.1")
        #expect(backups[0]["lastBackupDate"] as? String == "2025-11-24T16:00:00Z")
        #expect(backups[0]["onlyBackupOfDevice"] as? Bool == true)
        let firmware = try #require(listing["firmware"] as? [[String: Any]])
        #expect(firmware.first?["models"] as? [String] == ["iPad13,4"])
        let total = try #require(listing["iOSFilesBytes"] as? Int)
        let folders = try #require(listing["folders"] as? [[String: Any]])
        #expect(total == folders.compactMap { $0["allocatedBytes"] as? Int }.reduce(0, +))
        #expect(total >= 90_000)
    }

    @Test("raker media --json measures a fixture home's Music, TV and Podcasts folders")
    func mediaJSON() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.file("Movies/TV/Media.localized/TV Shows/Show/Season 1/01 Pilot.m4v", bytes: 120_000)
        let run = try raker(["media", "--home", fixture.path, "--json"])
        #expect(run.status == 0)
        let apps = try #require(try json(run.output) as? [[String: Any]])
        #expect(apps.compactMap { $0["app"] as? String } == ["Music", "TV", "Podcasts"])
        #expect((apps[1]["allocatedBytes"] as? Int ?? 0) >= 120_000)
        #expect((apps[1]["parts"] as? [[String: Any]])?.first?["name"] as? String == "TV Shows")
        #expect(apps[0]["allocatedBytes"] as? Int == 0 && apps[2]["allocatedBytes"] as? Int == 0)
        #expect((apps[1]["howToRemove"] as? String)?.contains("Remove Download") == true)
    }
}
