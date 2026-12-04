import FileSystemKit
import Foundation
import Observation
import Persistence
import RakerModel
import SystemKit

@MainActor @Observable
public final class StorageMonitorModel {
    public private(set) var state = StorageMonitorState()
    public private(set) var latest: StorageObservation?
    public private(set) var problem: String?
    public private(set) var isRefreshing = false
    public private(set) var isRequestingPermission = false
    public private(set) var isAvailable = false
    private let store: StorageMonitorStore?
    private let notifications: any StorageNotifying
    private let reader: @Sendable () async throws -> StorageObservation
    private let interval: Duration?
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    public init(
        store: StorageMonitorStore?, notifications: any StorageNotifying = StorageNotifications(),
        interval: Duration? = .seconds(60),
        reader: @escaping @Sendable () async throws -> StorageObservation = {
            try await Task.detached(priority: .utility) { try StorageCapacityReader.read() }.value
        }
    ) {
        self.store = store
        self.notifications = notifications
        self.reader = reader
        self.interval = interval
        do {
            guard let store else { throw StorageMonitorError.unavailable }
            state = try store.load()
            isAvailable = true
        } catch { problem = error.localizedDescription }
    }

    deinit { polling?.cancel() }

    public func start() {
        guard isAvailable, state.enabled, polling == nil, let interval else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    public func setEnabled(_ enabled: Bool) {
        guard isAvailable else { return }
        generation += 1
        polling?.cancel()
        polling = nil
        var updated = state
        updated.enabled = enabled
        if persist(updated) { start() }
    }

    public func setThreshold(_ threshold: UInt64) {
        guard StorageMonitorState.thresholds.contains(threshold) else { return }
        generation += 1
        var updated = state
        updated.threshold = threshold
        _ = persist(updated)
    }

    /// Permission is requested only in response to this explicit user action.
    public func setAlertsEnabled(_ enabled: Bool) async {
        guard isAvailable, !isRequestingPermission else { return }
        generation += 1
        let current = generation
        if !enabled {
            var updated = state
            updated.alertsEnabled = false
            _ = persist(updated)
            return
        }
        guard state.enabled else { return }
        isRequestingPermission = true
        defer { isRequestingPermission = false }
        do {
            guard try await notifications.requestPermission() else { throw StorageMonitorError.notificationsDenied }
            guard generation == current, state.enabled else { return }
            var updated = state
            updated.alertsEnabled = true
            _ = persist(updated)
        } catch { if generation == current { problem = error.localizedDescription } }
    }

    public func refresh() async {
        guard isAvailable, state.enabled, !isRefreshing else { return }
        let current = generation
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let sample = try await reader()
            guard generation == current, state.enabled, !Task.isCancelled else { return }
            var updated = state
            try updated.record(sample)
            guard persist(updated) else { return }
            latest = sample
            if state.shouldAlert(sample) {
                try await notifications.sendLowSpace(sample)
                guard generation == current, state.enabled, state.alertsEnabled else { return }
                var delivered = state
                delivered.markAlerted(sample)
                _ = persist(delivered)
            }
        } catch { if generation == current { problem = error.localizedDescription } }
    }

    @discardableResult
    private func persist(_ updated: StorageMonitorState) -> Bool {
        do {
            guard let store else { throw StorageMonitorError.unavailable }
            try store.save(updated)
            state = updated
            problem = nil
            return true
        } catch {
            // Keep existing settings and data; pause polling if state cannot be recorded reliably.
            problem = error.localizedDescription
            isAvailable = false
            polling?.cancel()
            polling = nil
            return false
        }
    }
}
