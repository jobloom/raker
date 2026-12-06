import Foundation
import Testing
@testable import RakerFoundation

@Suite("ByteCount")
struct ByteCountTests {
    @Test("Formats with decimal units, like Finder")
    func decimalUnits() {
        // With binary units these would read 977 KB and 954 MB.
        #expect(ByteCount(1_000_000).formatted.hasPrefix("1"))
        #expect(ByteCount(1_000_000_000).formatted.hasPrefix("1"))
        #expect(ByteCount(999).formatted.contains("999"))
        #expect(ByteCount(0).formatted.contains("0"))
    }

    @Test("Formats memory with binary units, like Activity Monitor")
    func memoryUnits() {
        // A Mac with 16 GB of memory has 16 GiB; in decimal units it would read 17.18 GB.
        #expect(ByteCount(17_179_869_184).memoryFormatted.hasPrefix("16"))
        #expect(ByteCount(17_179_869_184).formatted.hasPrefix("17"))
        // The 1,309.38 MiB of swap `sysctl vm.swapusage` reports is 1.28 GB, not 1.37 GB.
        #expect(ByteCount(1_372_979_200).memoryFormatted.contains("28"))
        #expect(!ByteCount(1_372_979_200).memoryFormatted.contains("37"))
    }

    @Test("Addition saturates instead of overflowing")
    func saturatingAddition() {
        #expect(ByteCount(.max) + ByteCount(1) == ByteCount(.max))
        var total = ByteCount.zero
        total += 40
        total += 2
        #expect(total == 42)
    }

    @Test("Encodes as a bare number")
    func codable() throws {
        let data = try JSONEncoder().encode(ByteCount(4_096))
        #expect(String(decoding: data, as: UTF8.self) == "4096")
        #expect(try JSONDecoder().decode(ByteCount.self, from: data) == 4_096)
    }
}

@Suite("Paths")
struct PathsTests {
    @Test func join() {
        #expect(Paths.join("/Users/alex", "Library") == "/Users/alex/Library")
        #expect(Paths.join("/", "Users") == "/Users")
        #expect(Paths.join("/tmp/", "x") == "/tmp/x")
    }

    @Test func lastComponent() {
        #expect(Paths.lastComponent("/Users/alex/report.pdf") == "report.pdf")
        #expect(Paths.lastComponent("/") == "/")
        #expect(Paths.lastComponent("name") == "name")
    }

    @Test func pathExtension() {
        #expect(Paths.pathExtension("Installer.DMG") == "dmg")
        #expect(Paths.pathExtension("archive.tar.gz") == "gz")
        #expect(Paths.pathExtension(".zshrc") == "")
        #expect(Paths.pathExtension("README") == "")
    }
}
