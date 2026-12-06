import ArgumentParser
import Foundation
import RakerFoundation
import RakerModel
import SystemKit

struct Performance: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "performance", abstract: "Read CPU, memory, network, battery and the largest memory consumers."
    )

    @Flag(help: "Print JSON instead of text.")
    var json = false

    func run() async throws {
        let sampler = PerformanceSampler()
        _ = await sampler.sample()
        try await Task.sleep(for: .seconds(1))
        let snapshot = await sampler.sample()
        if json {
            try Output.printJSON(snapshot)
            return
        }
        print("CPU: \(snapshot.cpuUsage.map { $0.formatted(.percent.precision(.fractionLength(1))) } ?? "unavailable") of total capacity")
        if let memory = snapshot.memory {
            print("Memory: \(ByteCount(memory.used).memoryFormatted) of \(ByteCount(memory.total).memoryFormatted)")
            print("Memory pressure: \(memory.pressure?.rawValue ?? "unavailable")")
            print("Compressed: \(ByteCount(memory.compressed).memoryFormatted)")
            print("Swap: \(memory.swapUsed.map { ByteCount($0).memoryFormatted } ?? "unavailable")")
        } else { print("Memory: unavailable") }
        if let network = snapshot.network {
            print("Network (Wi-Fi and Ethernet): ↓ \(rate(network.receivedBytesPerSecond))  ↑ \(rate(network.sentBytesPerSecond))")
        } else { print("Network: unavailable") }
        if let battery = snapshot.battery {
            let state = battery.isCharging ? "charging" : battery.isOnACPower ? "AC power" : "battery power"
            print("Battery: \(battery.charge.formatted(.percent)) · \(state)")
        } else { print("Battery: no internal battery reading") }
        print("Largest readable memory consumers (physical footprint):")
        for process in snapshot.processes {
            print("  \(process.name) (PID \(process.id)): \(ByteCount(process.bytes).memoryFormatted)")
        }
    }

    private func rate(_ bytes: Double) -> String { "\(ByteCount(UInt64(max(0, bytes))).formatted)/s" }
}
