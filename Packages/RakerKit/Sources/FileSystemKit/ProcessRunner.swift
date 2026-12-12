import Darwin
import Foundation

/// Runs command-line tools, so engines that need one, such as the uninstaller asking Homebrew,
/// can be given a fake in tests.
public protocol ProcessRunning: Sendable {
    func run(_ command: ProcessRunner.Command) throws(ProcessRunner.Failure) -> ProcessRunner.Output
}

/// Runs a tool directly, never through a shell: by its absolute path, never looked up in PATH,
/// with each argument passed as it is, so nothing in one is split, expanded or run. It blocks
/// until the tool is done, so it's for threads other than the main one.
///
/// The tool gets no input, only its own output descriptors and default signal handling, and
/// runs in a process group of its own. When its time is up, it and anything it started are
/// asked to stop, then stopped. What it writes is captured up to a limit; the rest is read and
/// dropped, so a talkative tool never blocks. A process the tool leaves running doesn't hold
/// up the result.
public struct ProcessRunner: ProcessRunning {
    /// A tool and how to run it.
    public struct Command: Sendable, Hashable {
        /// The tool's absolute path, such as /usr/bin/tmutil.
        public var executable: String
        /// The tool's arguments, each passed to it as one argument, exactly as given.
        public var arguments: [String]
        /// How long the tool may run before it's stopped.
        public var timeout: Duration
        /// The tool's environment; nil gives it Raker's.
        public var environment: [String: String]?
        /// The folder the tool starts in; nil starts it in Raker's.
        public var currentDirectory: String?
        /// The most bytes kept of standard output, and of standard error.
        public var outputLimit: Int

        public init(_ executable: String, _ arguments: [String] = [], timeout: Duration = .seconds(30),
                    environment: [String: String]? = nil, currentDirectory: String? = nil, outputLimit: Int = 16_000_000) {
            self.executable = executable
            self.arguments = arguments
            self.timeout = timeout
            self.environment = environment
            self.currentDirectory = currentDirectory
            self.outputLimit = outputLimit
        }
    }

    /// How a tool ended and what it wrote.
    public struct Output: Sendable, Hashable {
        public enum Termination: Sendable, Hashable {
            /// It exited with this status.
            case exited(Int32)
            /// A signal ended it, such as the one that stops it when its time is up.
            case signaled(Int32)
        }

        public var termination: Termination
        public var standardOutput: Data
        public var standardError: Data
        /// It ran out of time and was stopped.
        public var timedOut: Bool
        /// It wrote more than the limit to standard output or standard error, and the rest was dropped.
        public var truncated: Bool

        /// What a tool did, as a fake runner in tests reports it.
        public init(termination: Termination, standardOutput: Data = Data(), standardError: Data = Data(),
                    timedOut: Bool = false, truncated: Bool = false) {
            self.termination = termination
            self.standardOutput = standardOutput
            self.standardError = standardError
            self.timedOut = timedOut
            self.truncated = truncated
        }

        /// Exited with status 0, in time.
        public var succeeded: Bool { termination == .exited(0) && !timedOut }

        /// Standard output as text, with anything that isn't UTF-8 replaced.
        public var text: String { String(decoding: standardOutput, as: UTF8.self) }
    }

    public enum Failure: Error, Hashable {
        /// The tool wasn't named by an absolute path, so nothing was run.
        case notAbsolute(String)
        /// The tool couldn't be started, such as when it isn't there, can't be run, or its folder doesn't exist.
        case couldNotStart(path: String, code: Int32)
    }

    /// How long a tool that was asked to stop gets before it's stopped.
    static let stopGrace: Duration = .seconds(1)
    /// How long output is still read after the tool exits, while something it started holds it open.
    static let drainGrace: Duration = .milliseconds(250)

    public init() {}

    public func run(_ command: Command) throws(Failure) -> Output {
        guard command.executable.hasPrefix("/") else { throw .notAbsolute(command.executable) }
        var output = [Int32](repeating: -1, count: 2)
        var errors = [Int32](repeating: -1, count: 2)
        guard pipe(&output) == 0 else { throw .couldNotStart(path: command.executable, code: errno) }
        guard pipe(&errors) == 0 else {
            let code = errno
            output.forEach { close($0) }
            throw .couldNotStart(path: command.executable, code: code)
        }
        // Raker's ends never reach another process it starts meanwhile.
        for descriptor in output + errors { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }

        let pid: pid_t
        do {
            pid = try Self.spawn(command, standardOutput: output[1], standardError: errors[1])
        } catch {
            close(output[0])
            close(errors[0])
            throw error
        }
        defer {
            close(output[0])
            close(errors[0])
        }
        return Self.collect(pid: pid, descriptors: [output[0], errors[0]], command: command)
    }

    private static func spawn(_ command: Command, standardOutput: Int32, standardError: Int32) throws(Failure) -> pid_t {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, standardOutput, 1)
        posix_spawn_file_actions_adddup2(&actions, standardError, 2)
        if let folder = command.currentDirectory { posix_spawn_file_actions_addchdir_np(&actions, folder) }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // A process group of its own, only the descriptors set up above, and signals as a new
        // process has them.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                     | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
        posix_spawnattr_setpgroup(&attributes, 0)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        var defaultSignals = sigset_t()
        sigfillset(&defaultSignals)
        sigdelset(&defaultSignals, SIGKILL)
        sigdelset(&defaultSignals, SIGSTOP)
        posix_spawnattr_setsigdefault(&attributes, &defaultSignals)

        let environment = (command.environment ?? ProcessInfo.processInfo.environment).map { "\($0.key)=\($0.value)" }
        var arguments = ([command.executable] + command.arguments).map { strdup($0) }
        var variables = environment.map { strdup($0) }
        defer {
            arguments.forEach { free($0) }
            variables.forEach { free($0) }
        }
        arguments.append(nil)
        variables.append(nil)

        var pid: pid_t = 0
        // posix_spawn, never posix_spawnp: the path is used as it is.
        let result = posix_spawn(&pid, command.executable, &actions, &attributes, arguments, variables)
        close(standardOutput)
        close(standardError)
        guard result == 0 else { throw .couldNotStart(path: command.executable, code: result) }
        return pid
    }

    /// Reads both outputs until the tool exits, then for a moment longer while something it
    /// started keeps them open; stops the tool when its time is up; and reaps it.
    private static func collect(pid: pid_t, descriptors: [Int32], command: Command) -> Output {
        let clock = ContinuousClock()
        let deadline = clock.now + command.timeout
        var reader = OutputReader(descriptors: descriptors, limit: max(0, command.outputLimit))
        var timedOut = false

        // While it runs, until its time is up.
        while !hasExited(pid), clock.now < deadline {
            reader.read(waiting: min(.milliseconds(50), deadline - clock.now))
        }
        if !hasExited(pid) {
            timedOut = true
            kill(-pid, SIGTERM)
            let grace = clock.now + stopGrace
            while !hasExited(pid), clock.now < grace {
                reader.read(waiting: .milliseconds(20))
            }
            // The tool hasn't been reaped yet, so its process group is still its own. The tool
            // itself goes too, should it have left the group.
            kill(-pid, SIGKILL)
            kill(pid, SIGKILL)
        }
        // What's left in the pipes, unless something it started holds them open.
        let drain = clock.now + drainGrace
        while !reader.isFinished, clock.now < drain {
            reader.read(waiting: min(.milliseconds(50), drain - clock.now))
        }

        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        let signal = status & 0x7F
        let termination: Output.Termination = signal == 0 ? .exited((status >> 8) & 0xFF) : .signaled(signal)
        return Output(termination: termination, standardOutput: reader.data[0], standardError: reader.data[1],
                      timedOut: timedOut, truncated: reader.truncated)
    }

    /// Whether the process exited, leaving it unreaped so its process group stays its own.
    private static func hasExited(_ pid: pid_t) -> Bool {
        var info = siginfo_t()
        while true {
            let result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
            if result == 0 { return info.si_pid == pid }
            if errno != EINTR { return true }
        }
    }
}

/// Reads a tool's outputs as they come, keeping up to a limit of each.
private struct OutputReader {
    private(set) var data: [Data]
    private(set) var truncated = false
    private var open: [Int32]
    private let descriptors: [Int32]
    private let limit: Int
    private var buffer = [UInt8](repeating: 0, count: 65_536)

    init(descriptors: [Int32], limit: Int) {
        self.descriptors = descriptors
        self.open = descriptors
        self.limit = limit
        self.data = descriptors.map { _ in Data() }
    }

    var isFinished: Bool { open.isEmpty }

    /// Waits up to `timeout` for output, and reads what's there.
    mutating func read(waiting timeout: Duration) {
        let milliseconds = Int32(clamping: max(0, timeout.components.seconds * 1_000
                                                   + timeout.components.attoseconds / 1_000_000_000_000_000))
        guard !open.isEmpty else {
            _ = poll(nil, 0, milliseconds)
            return
        }
        var requests = open.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        guard poll(&requests, nfds_t(requests.count), milliseconds) > 0 else { return }
        for request in requests where request.revents != 0 {
            guard let index = descriptors.firstIndex(of: request.fd) else { continue }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(request.fd, $0.baseAddress, $0.count) }
            if count > 0 {
                let room = max(0, limit - data[index].count)
                if count > room { truncated = true }
                data[index].append(contentsOf: buffer[..<min(count, room)])
            } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
                open.removeAll { $0 == request.fd }
            }
        }
    }
}
