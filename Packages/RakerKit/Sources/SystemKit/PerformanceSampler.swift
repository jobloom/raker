import Darwin
import Foundation
import IOKit
import IOKit.ps
import RakerModel

public protocol PerformanceSampling: Sendable {
    func sample() async -> PerformanceSnapshot
}

/// Reads counters directly from macOS, with no subprocesses, elevated access or file scans.
/// Each monitor session owns a sampler so an initial reading never spans a paused interval.
public actor PerformanceSampler: PerformanceSampling {
    private var previousCPU: CPUTicks?
    private var previousNetwork: [String: NetworkCounters]?
    private var previousTime: TimeInterval?
    /// The battery's health, read once per sampler: it changes over weeks, not seconds.
    private var health: BatteryHealth?

    public init() {}

    public func sample() -> PerformanceSnapshot {
        let now = ProcessInfo.processInfo.systemUptime
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let cpu = readCPU(host)
        let interfaces = readNetwork()
        let elapsed = previousTime.map { now - $0 }
        let snapshot = PerformanceSnapshot(
            cpuUsage: cpu.flatMap { $0.usage(since: previousCPU) },
            memory: readMemory(host),
            network: interfaces.flatMap { NetworkCounters.rate(current: $0, previous: previousNetwork, elapsed: elapsed) },
            battery: readBattery(health: &health),
            processes: readProcesses()
        )
        previousCPU = cpu
        previousNetwork = interfaces
        previousTime = now
        return snapshot
    }
}

/// Host CPU ticks are 32-bit cumulative counters. Subtract before widening to handle wrap.
struct CPUTicks: Sendable {
    var user: UInt32
    var system: UInt32
    var idle: UInt32
    var nice: UInt32

    func usage(since previous: Self?) -> Double? {
        guard let previous else { return nil }
        let busy = UInt64(user &- previous.user) + UInt64(system &- previous.system) + UInt64(nice &- previous.nice)
        let total = busy + UInt64(idle &- previous.idle)
        return total > 0 ? Double(busy) / Double(total) : nil
    }
}

struct NetworkCounters: Sendable {
    var received: UInt32
    var sent: UInt32

    static func rate(current: [String: Self], previous: [String: Self]?, elapsed: TimeInterval?) -> NetworkRate? {
        guard let previous, let elapsed, elapsed > 0 else { return nil }
        var received: UInt64 = 0
        var sent: UInt64 = 0
        for (name, counters) in current {
            // New or reconnected interfaces need a baseline; their lifetime total is not a rate.
            guard let old = previous[name] else { continue }
            received += UInt64(counters.received &- old.received)
            sent += UInt64(counters.sent &- old.sent)
        }
        return NetworkRate(receivedBytesPerSecond: Double(received) / elapsed,
                           sentBytesPerSecond: Double(sent) / elapsed)
    }
}

private func readCPU(_ host: host_t) -> CPUTicks? {
    var info = host_cpu_load_info()
    var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
        }
    }
    guard result == KERN_SUCCESS else { return nil }
    return CPUTicks(user: info.cpu_ticks.0, system: info.cpu_ticks.1, idle: info.cpu_ticks.2, nice: info.cpu_ticks.3)
}

private func readMemory(_ host: host_t) -> MemoryUsage? {
    var info = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics64(host, HOST_VM_INFO64, $0, &count)
        }
    }
    var pageSize: vm_size_t = 0
    guard result == KERN_SUCCESS, host_page_size(host, &pageSize) == KERN_SUCCESS else { return nil }
    let pages = UInt64(info.internal_page_count) + UInt64(info.wire_count) + UInt64(info.compressor_page_count)
    let usedPages = pages - min(pages, UInt64(info.purgeable_count))
    var swap = xsw_usage()
    var swapSize = MemoryLayout<xsw_usage>.size
    let swapResult = sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0)
    var level: Int32 = 0
    var levelSize = MemoryLayout<Int32>.size
    let levelResult = sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &levelSize, nil, 0)
    // The sysctl exports dispatch pressure flags (1, 2, 4), not XNU's internal enum.
    let pressure: MemoryUsage.Pressure? = levelResult == 0 ? pressureLevel(level) : nil
    return MemoryUsage(total: ProcessInfo.processInfo.physicalMemory, used: usedPages * UInt64(pageSize),
                       compressed: UInt64(info.compressor_page_count) * UInt64(pageSize),
                       swapUsed: swapResult == 0 ? swap.xsu_used : nil, pressure: pressure)
}

func pressureLevel(_ flag: Int32) -> MemoryUsage.Pressure? {
    switch flag {
    case 1: .normal
    case 2: .warning
    case 4: .critical
    default: nil
    }
}

private func readNetwork() -> [String: NetworkCounters]? {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0 else { return nil }
    defer { freeifaddrs(first) }
    var result: [String: NetworkCounters] = [:]
    var cursor = first
    while let address = cursor {
        defer { cursor = address.pointee.ifa_next }
        let entry = address.pointee
        let name = String(cString: entry.ifa_name)
        // Ethernet and Wi-Fi only. Counting tunnels, bridges or loopback as well would
        // count the same traffic more than once. No IP addresses or destinations are read.
        guard name.hasPrefix("en"), entry.ifa_flags & UInt32(IFF_UP) != 0,
              entry.ifa_addr?.pointee.sa_family == UInt8(AF_LINK), let data = entry.ifa_data else { continue }
        let counters = data.assumingMemoryBound(to: if_data.self).pointee
        result[name] = NetworkCounters(received: counters.ifi_ibytes, sent: counters.ifi_obytes)
    }
    return result
}

private func readBattery(health: inout BatteryHealth?) -> BatteryStatus? {
    guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
    for source in sources {
        guard let values = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
              values[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
              let current = values[kIOPSCurrentCapacityKey] as? Int,
              let maximum = values[kIOPSMaxCapacityKey] as? Int, maximum > 0 else { continue }
        let battery = health ?? BatteryHealth(registry: smartBatteryProperties(), powerSource: values)
        health = battery
        return BatteryStatus(charge: Double(current) / Double(maximum),
                             isCharging: values[kIOPSIsChargingKey] as? Bool ?? false,
                             isOnACPower: values[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue,
                             cycleCount: battery.cycleCount, maximumCapacity: battery.maximumCapacity,
                             condition: battery.condition)
    }
    return nil
}

/// The battery's own counters, from its IOKit service. Only these two properties are read.
private func smartBatteryProperties() -> [String: Any] {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    guard service != 0 else { return [:] }
    defer { IOObjectRelease(service) }
    var properties: [String: Any] = [:]
    for key in ["CycleCount", "BatteryData"] {
        properties[key] = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
    return properties
}

/// Cycle count, maximum capacity and condition, worked out the way System Information shows
/// them: maximum capacity is the battery's nominal charge capacity against its design capacity,
/// at most 100 %. Newer macOS keeps the capacities in `BatteryData`, older versions at the top.
/// The condition is Normal unless macOS reports a health problem or failure.
struct BatteryHealth: Equatable, Sendable {
    var cycleCount: Int?
    var maximumCapacity: Double?
    var condition: BatteryCondition?

    init(registry: [String: Any], powerSource: [String: Any]) {
        let data = registry["BatteryData"] as? [String: Any] ?? [:]
        func number(_ key: String) -> Int? { (data[key] ?? registry[key]) as? Int }
        cycleCount = (registry["CycleCount"] as? Int).flatMap { $0 >= 0 ? $0 : nil }
        if let design = number("DesignCapacity"), design > 0,
           let nominal = number("NominalChargeCapacity") ?? number("AppleRawMaxCapacity"), nominal > 0 {
            maximumCapacity = min(1, Double(nominal) / Double(design))
        }
        let problem = (powerSource[kIOPSBatteryHealthConditionKey] as? String).map { !$0.isEmpty } == true
            || [kIOPSFairValue, kIOPSPoorValue].contains(powerSource[kIOPSBatteryHealthKey] as? String ?? "")
            || (powerSource[kIOPSBatteryFailureModesKey] as? [Any]).map { !$0.isEmpty } == true
        condition = problem ? .serviceRecommended : .normal
    }
}

private func readProcesses() -> [MemoryConsumer] {
    let capacity = Int(proc_listallpids(nil, 0)) + 128
    guard capacity > 128 else { return [] }
    var pids = [pid_t](repeating: 0, count: capacity)
    let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
    guard count > 0 else { return [] }
    var footprints: [ProcessFootprint] = []
    for pid in pids.prefix(min(Int(count), capacity)) where pid > 0 {
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        // Exited or inaccessible processes are omitted, never shown as using zero memory.
        guard result == 0, info.ri_phys_footprint > 0 else { continue }
        footprints.append(ProcessFootprint(pid: pid, bytes: info.ri_phys_footprint))
    }
    return largestConsumers(footprints, limit: 8, name: processName)
}

/// A process and its physical footprint, before it has a name.
struct ProcessFootprint: Sendable {
    var pid: pid_t
    var bytes: UInt64
}

/// The largest processes, named. Reading a name costs far more than reading a footprint,
/// so processes are ranked first and only as many are named as are shown. A process whose
/// name can't be read is left out, and the next one takes its place.
func largestConsumers(_ footprints: [ProcessFootprint], limit: Int, name: (pid_t) -> String?) -> [MemoryConsumer] {
    var consumers: [MemoryConsumer] = []
    for process in footprints.sorted(by: { $0.bytes == $1.bytes ? $0.pid < $1.pid : $0.bytes > $1.bytes }) {
        guard consumers.count < limit else { break }
        guard let title = name(process.pid) else { continue }
        consumers.append(MemoryConsumer(id: process.pid, name: title, bytes: process.bytes))
    }
    return consumers
}

/// The name Activity Monitor shows: the executable's file name, or the short name the
/// kernel keeps when the path can't be read.
private func processName(_ pid: pid_t) -> String? {
    // PROC_PIDPATHINFO_MAXSIZE is defined as 4 * MAXPATHLEN in proc_info.h;
    // that compound C macro is not imported by Swift.
    var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    let hasPath = proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0
    if !hasPath, proc_name(pid, &buffer, UInt32(buffer.count)) <= 0 { return nil }
    let text = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    return hasPath ? URL(fileURLWithPath: text).lastPathComponent : text
}
