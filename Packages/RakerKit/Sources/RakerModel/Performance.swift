import Foundation

/// One local reading. Missing values mean macOS could not provide that measurement.
public struct PerformanceSnapshot: Sendable, Codable, Equatable {
    public var date: Date
    /// Fraction of total CPU capacity, averaged across all cores since the previous sample.
    public var cpuUsage: Double?
    public var memory: MemoryUsage?
    public var network: NetworkRate?
    public var battery: BatteryStatus?
    public var processes: [MemoryConsumer]

    public init(date: Date = .now, cpuUsage: Double? = nil, memory: MemoryUsage? = nil,
                network: NetworkRate? = nil, battery: BatteryStatus? = nil, processes: [MemoryConsumer] = []) {
        self.date = date
        self.cpuUsage = cpuUsage
        self.memory = memory
        self.network = network
        self.battery = battery
        self.processes = processes
    }
}

public struct MemoryUsage: Sendable, Codable, Equatable {
    public enum Pressure: String, Sendable, Codable {
        case normal, warning, critical
    }

    public var total: UInt64
    /// App, wired and compressed memory; excludes purgeable pages and file cache.
    public var used: UInt64
    public var compressed: UInt64
    public var swapUsed: UInt64?
    public var pressure: Pressure?

    public init(total: UInt64, used: UInt64, compressed: UInt64, swapUsed: UInt64?, pressure: Pressure?) {
        self.total = total
        self.used = min(used, total)
        self.compressed = compressed
        self.swapUsed = swapUsed
        self.pressure = pressure
    }
}

public struct NetworkRate: Sendable, Codable, Equatable {
    public var receivedBytesPerSecond: Double
    public var sentBytesPerSecond: Double

    public init(receivedBytesPerSecond: Double, sentBytesPerSecond: Double) {
        self.receivedBytesPerSecond = receivedBytesPerSecond
        self.sentBytesPerSecond = sentBytesPerSecond
    }
}

public struct BatteryStatus: Sendable, Codable, Equatable {
    public var charge: Double
    public var isCharging: Bool
    public var isOnACPower: Bool
    /// Charge cycles counted by the battery, as System Information shows them.
    public var cycleCount: Int?
    /// How much charge the battery holds compared with when it was new, at most 1.
    public var maximumCapacity: Double?
    public var condition: BatteryCondition?

    public init(charge: Double, isCharging: Bool, isOnACPower: Bool, cycleCount: Int? = nil,
                maximumCapacity: Double? = nil, condition: BatteryCondition? = nil) {
        self.charge = min(max(charge, 0), 1)
        self.isCharging = isCharging
        self.isOnACPower = isOnACPower
        self.cycleCount = cycleCount
        self.maximumCapacity = maximumCapacity.map { min(max($0, 0), 1) }
        self.condition = condition
    }
}

/// The battery's condition, as System Settings → Battery names it.
public enum BatteryCondition: String, Sendable, Codable {
    case normal
    case serviceRecommended
}

public struct MemoryConsumer: Sendable, Codable, Equatable, Identifiable {
    public var id: Int32
    public var name: String
    /// Physical footprint reported by proc_pid_rusage, including compressed memory.
    public var bytes: UInt64

    public init(id: Int32, name: String, bytes: UInt64) {
        self.id = id
        self.name = name
        self.bytes = bytes
    }
}
