import Foundation
import Testing
@testable import SystemKit

/// A script standing in for mdfind.
private struct FakeSearch {
    let folder: String
    let script: String

    init(_ body: String) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("raker-spotlight-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        script = folder + "/mdfind"
        try ("#!/bin/sh\n" + body + "\n").write(toFile: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
    }

    func search(timeout: Double = 10, limit: Int = 100) -> SpotlightAppSearch {
        SpotlightAppSearch(executable: script, timeout: timeout, limit: limit)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: folder)
    }
}

@Suite("SpotlightAppSearch")
struct SpotlightAppSearchTests {
    @Test("Reads paths separated by NUL, a line break inside a name included, and asks for app bundles")
    func readsPaths() throws {
        let fake = try FakeSearch(#"[ "$1" = "-0" ] && [ "$2" = "kMDItemContentType == 'com.apple.application-bundle'" ] || exit 3; printf '/Applications/One.app\0/Users/me/Down\nloads/Two.app\0'"#)
        defer { fake.remove() }
        #expect(fake.search().appBundlePaths() == ["/Applications/One.app", "/Users/me/Down\nloads/Two.app"])
    }

    @Test("An empty answer is an answer; a failure isn't")
    func emptyAndFailed() throws {
        let empty = try FakeSearch("exit 0")
        defer { empty.remove() }
        #expect(empty.search().appBundlePaths() == [])
        let failed = try FakeSearch("printf '/Applications/One.app\\0'; exit 1")
        defer { failed.remove() }
        #expect(failed.search().appBundlePaths() == nil)
        #expect(SpotlightAppSearch(executable: "/nonexistent/mdfind", timeout: 1, limit: 10).appBundlePaths() == nil)
    }

    @Test("Stops waiting when the time is up")
    func timesOut() throws {
        let slow = try FakeSearch("printf '/Applications/One.app\\0'; exec sleep 30")
        defer { slow.remove() }
        let started = ContinuousClock.now
        #expect(slow.search(timeout: 0.5).appBundlePaths() == nil)
        #expect(ContinuousClock.now - started < .seconds(10))
    }

    @Test("Keeps at most the limit")
    func limit() throws {
        let many = try FakeSearch("i=0; while [ $i -lt 50 ]; do printf '/Applications/App%d.app\\0' $i; i=$((i+1)); done")
        defer { many.remove() }
        let paths = try #require(many.search(limit: 5).appBundlePaths())
        #expect(paths == (0 ..< 5).map { "/Applications/App\($0).app" })
    }
}
