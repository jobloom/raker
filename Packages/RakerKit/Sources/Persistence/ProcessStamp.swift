import Darwin

/// A process, identified by its ID and start time so that a reused ID never matches.
struct ProcessStamp: Equatable, Sendable {
    var pid: Int32
    /// Microseconds since 1970.
    var startedAt: Int64

    static let current = ProcessStamp.of(getpid())

    /// The running process with this ID, or nil when there is none.
    static func of(_ pid: Int32) -> ProcessStamp? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, u_int(name.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return ProcessStamp(pid: pid, startedAt: Int64(start.tv_sec) * 1_000_000 + Int64(start.tv_usec))
    }
}
