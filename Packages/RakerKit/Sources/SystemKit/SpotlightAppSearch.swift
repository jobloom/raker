import Darwin
import Foundation
import RakerModel

/// Finds app bundles through Spotlight by running `mdfind`, with a time limit and a cap on
/// what it reads, so a busy or broken index can't hold up the apps list.
public struct SpotlightAppSearch: AppBundleSearch {
    /// Every app bundle Spotlight has indexed, on every volume it indexes.
    public static let query = "kMDItemContentType == 'com.apple.application-bundle'"

    /// How long Spotlight has to answer, in seconds.
    public var timeout: Double
    /// The most paths taken from its answer.
    public var limit: Int
    private let executable: String

    public init(timeout: Double = 10, limit: Int = 20_000) {
        self.init(executable: "/usr/bin/mdfind", timeout: timeout, limit: limit)
    }

    /// Runs another program in mdfind's place, such as a test's script.
    init(executable: String, timeout: Double, limit: Int) {
        self.executable = executable
        self.timeout = timeout
        self.limit = limit
    }

    /// The paths Spotlight returns, or nil when mdfind can't start, fails or doesn't finish in
    /// time. When its answer is longer than the cap, the first `limit` paths count.
    public func appBundlePaths() -> [String]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        // Separated by NUL, because a path can hold a line break.
        process.arguments = ["-0", Self.query]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }

        let (data, ending) = read(output.fileHandleForReading.fileDescriptor, cap: limit * Int(PATH_MAX))
        if ending != .endOfOutput {
            process.terminate()
        }
        if exited.wait(timeout: .now() + 2) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            exited.wait()
        }
        switch ending {
        case .endOfOutput:
            guard process.terminationReason == .exit, process.terminationStatus == 0 else { return nil }
            return paths(in: data)
        case .full:
            // Only paths that ended before the cap.
            guard let last = data.lastIndex(of: 0) else { return [] }
            return paths(in: data[...last])
        case .timedOut, .failed:
            return nil
        }
    }

    private enum Ending {
        case endOfOutput
        case full
        case timedOut
        case failed
    }

    /// Reads until the output ends, `cap` bytes arrive or the time is up.
    private func read(_ descriptor: Int32, cap: Int) -> (Data, Ending) {
        let deadline = ContinuousClock.now + .milliseconds(Int(timeout * 1_000))
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            let left = deadline - ContinuousClock.now
            guard left > .zero else { return (data, .timedOut) }
            var request = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let milliseconds = left.components.seconds * 1_000 + left.components.attoseconds / 1_000_000_000_000_000
            let ready = poll(&request, 1, Int32(clamping: max(1, milliseconds)))
            if ready < 0 {
                if errno == EINTR { continue }
                return (data, .failed)
            }
            guard ready > 0 else { continue }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                data.append(contentsOf: buffer[..<count])
                if data.count >= cap { return (data, .full) }
            } else if count == 0 {
                return (data, .endOfOutput)
            } else if errno != EINTR && errno != EAGAIN {
                return (data, .failed)
            }
        }
    }

    private func paths(in data: Data) -> [String] {
        data.split(separator: 0).prefix(limit).compactMap { String(bytes: $0, encoding: .utf8) }
    }
}
