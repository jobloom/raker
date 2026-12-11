import Foundation
import Testing

/// The folder these tests were built into, which holds the `raker` command built with them.
private final class BuiltCommand {
    static var raker: URL {
        Bundle(for: BuiltCommand.self).bundleURL.deletingLastPathComponent().appendingPathComponent("raker")
    }
}

/// Runs the built `raker` with arguments that only print help: `raker trash` without `--help`
/// would list the real Trash, so it's never run here.
private func rakerHelp(_ arguments: String...) throws -> (status: Int32, text: String) {
    #expect(arguments.last == "--help")
    let process = Process()
    process.executableURL = BuiltCommand.raker
    process.arguments = arguments
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    // Help wraps to the terminal's width; compare words, not lines.
    let text = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return (process.terminationStatus, text)
}

@Suite("raker trash")
struct TrashCommandTests {
    @Test("raker trash is one of the Clean area's commands")
    func registered() throws {
        let help = try rakerHelp("--help")
        #expect(help.status == 0)
        let clean = try #require(help.text.range(of: "CLEAN SUBCOMMANDS:"))
        let apps = try #require(help.text.range(of: "APPS SUBCOMMANDS:"))
        let cleanCommands = help.text[clean.upperBound ..< apps.lowerBound]
        #expect(cleanCommands.contains("trash Show every Trash with its size, or empty one."))
    }

    @Test("Its help says emptying is permanent, asks first, and that Mail's Trash is information only")
    func help() throws {
        let trash = try rakerHelp("trash", "--help")
        #expect(trash.status == 0)
        #expect(trash.text.contains("list (default)") && trash.text.contains("empty"))

        let list = try rakerHelp("trash", "list", "--help")
        #expect(list.status == 0)
        #expect(list.text.contains("Nothing is changed."))
        #expect(list.text.contains("Mail's Trash is listed too, for information only: Raker never removes mail."))

        let empty = try rakerHelp("trash", "empty", "--help")
        #expect(empty.status == 0)
        #expect(empty.text.contains("Delete everything in one Trash permanently."))
        #expect(empty.text.contains("Nothing deleted this way can be put back."))
        #expect(empty.text.contains("--yes") && empty.text.contains("Don't ask for confirmation."))
    }
}
