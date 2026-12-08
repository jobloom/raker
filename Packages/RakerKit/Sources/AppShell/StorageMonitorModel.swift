import FileSystemKit
import Foundation
import Observation
import Persistence
import RakerFoundation
import RakerModel
import SystemKit

/// The menu bar's storage monitor: reads how much space the volume holding the home folder has
/// every few minutes while it's on, keeps one reading an hour for the trend, and notifies when
/// space runs low if the person asked for that. It only reads the volume's capacity: it never
/// lists folders and never removes anything.
///
/// Settings and what it remembers of the last notification are preferences, in UserDefaults.
/// Readings for the trend go in the database, off the main thread. Notifications never wait on
/// the database, so a disk too full to write to still gets its notification.
@MainActor
@Observable
public final class StorageMonitorModel {
    /// How often the monitor reads the volume while it's on. Reading the space macOS can purge
    /// asks a system service, so it isn't done more often than a low-space warning needs.
    public static let interval: Duration = .seconds(300)
    /// How late a reading may come, so macOS can group it with other work.
    static let tolerance: Duration = .seconds(60)

    public private(set) var isEnabled: Bool
    public private(set) var alertsEnabled: Bool
    /// Notify below this many bytes available: one of `LowSpaceAlerts.thresholds`.
    public private(set) var threshold: UInt64
    /// The last reading, or nil before the first one and while the monitor is off.
    public private(set) var latest: VolumeReading?
    /// The readings kept for the trend, oldest first: those of the latest reading's volume.
    public private(set) var samples: [StorageSample] = []
    /// Why the last reading failed. The menu bar shows no figure meanwhile.
    public private(set) var readingProblem: String?
    /// Why a notification couldn't be shown or turned on.
    public private(set) var alertProblem: String?
    /// Why readings can't be kept for the trend. Readings and notifications go on regardless.
    public private(set) var historyProblem: String?
    public private(set) var isReading = false
    public private(set) var isRequestingPermission = false
    /// Whether Raker opens in the menu bar when the person logs in.
    public private(set) var launchAtLogin: LoginItemState
    /// Why opening at login couldn't be turned on or off.
    public private(set) var loginItemProblem: String?
    /// Other disks that are connected, such as external drives, read when the menu opens; sorted
    /// by name. The disk that holds the home folder isn't among them.
    public private(set) var otherVolumes: [VolumeReading] = []
    /// Whether the menu bar's panel is on screen. Its live readings are taken only then.
    public var isMenuOpen = false

    private let store: StorageSampleStore?
    private let preferences: StorageMonitorPreferences
    private let notifications: any StorageNotifying
    private let reader: @Sendable () async throws -> VolumeReading
    private let otherVolumesReader: @Sendable () async -> [VolumeReading]
    private let loginItem: any LoginItemControlling
    private let interval: Duration?
    @ObservationIgnored private var alerts: LowSpaceAlerts
    @ObservationIgnored private var polling: Task<Void, Never>?
    /// Ignores a reading that was under way when the monitor was turned off.
    @ObservationIgnored private var generation = 0

    /// - Parameters:
    ///   - store: Where readings are kept for the trend; nil shows no trend.
    ///   - defaults: Where the settings are kept: the app's UserDefaults. Tests keep them in
    ///     memory.
    ///   - interval: How often to read while on; nil reads only when asked, as in tests.
    ///   - reader: Reads the volume that holds the home folder.
    ///   - otherVolumes: Reads the other connected disks.
    ///   - loginItem: Opens Raker at login. Tests pass a stand-in.
    public init(
        store: StorageSampleStore?, defaults: any PreferenceStore = UserDefaults.standard,
        notifications: any StorageNotifying = StorageNotifications(),
        interval: Duration? = StorageMonitorModel.interval,
        reader: @escaping @Sendable () async throws -> VolumeReading = {
            try await Task.detached(priority: .utility) { try VolumeInfo.reading(containing: NSHomeDirectory()) }.value
        },
        otherVolumes: @escaping @Sendable () async -> [VolumeReading] = {
            await Task.detached(priority: .utility) { StorageMonitorModel.readOtherVolumes() }.value
        },
        loginItem: (any LoginItemControlling)? = nil
    ) {
        self.store = store
        preferences = StorageMonitorPreferences(defaults: defaults)
        self.notifications = notifications
        self.interval = interval
        self.reader = reader
        otherVolumesReader = otherVolumes
        let loginItem = loginItem ?? LoginItem()
        self.loginItem = loginItem
        launchAtLogin = loginItem.state
        isEnabled = preferences.isEnabled
        alertsEnabled = preferences.alertsEnabled
        threshold = preferences.threshold
        alerts = preferences.alerts
        if store == nil {
            historyProblem = "Raker couldn't open its database, so it can't show how free space has changed."
        }
    }

    deinit { polling?.cancel() }

    /// Reads now and then every few minutes while the monitor is on. The app calls it once at
    /// launch; turning the monitor on calls it too.
    public func start() {
        guard isEnabled, polling == nil, let interval else { return }
        let tolerance = Self.tolerance
        polling = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                guard self != nil else { return }
                do { try await Task.sleep(for: interval, tolerance: tolerance) } catch { return }
            }
        }
    }

    public func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        preferences.isEnabled = enabled
        generation += 1
        polling?.cancel()
        polling = nil
        latest = nil
        samples = []
        otherVolumes = []
        readingProblem = nil
        if enabled {
            start()
        } else {
            // Without the monitor, Raker opened at login would have nothing to show. Asks macOS
            // first: the person may have changed it in System Settings since it was last read.
            refreshLoginItem()
            if launchAtLogin != .off { setLaunchAtLogin(false) }
        }
    }

    /// Opens Raker in the menu bar at login, or stops doing so. Only with the monitor on: Raker
    /// opened at login has no window, so without the monitor nothing would show.
    public func setLaunchAtLogin(_ enabled: Bool) {
        guard !enabled || isEnabled else { return }
        do {
            try loginItem.setEnabled(enabled)
            loginItemProblem = nil
        } catch {
            loginItemProblem = Self.describe(error)
        }
        launchAtLogin = loginItem.state
    }

    /// Reads again whether Raker opens at login: the person can change it in System Settings.
    public func refreshLoginItem() {
        launchAtLogin = loginItem.state
    }

    public func openLoginItemSettings() {
        loginItem.openSystemSettings()
    }

    /// Reads the other connected disks now: the menu does when it opens.
    public func refreshOtherVolumes() async {
        guard isEnabled else { return }
        let current = generation
        let home = latest?.volumeID
        let readings = await otherVolumesReader()
        guard current == generation else { return }
        var seen: Set<String> = []
        otherVolumes = readings
            .filter { $0.volumeID != home && seen.insert($0.volumeID).inserted }
            .sorted { $0.volumeName.localizedStandardCompare($1.volumeName) == .orderedAscending }
    }

    /// Every connected disk that `listsAsOtherDisk` accepts, such as external drives and opened
    /// disk images. Only each disk's capacity is read; nothing on it is listed.
    public nonisolated static func readOtherVolumes() -> [VolumeReading] {
        let keys: [URLResourceKey] = [.volumeIsLocalKey, .volumeIsBrowsableKey, .volumeIsInternalKey, .volumeIsReadOnlyKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  listsAsOtherDisk(
                      isLocal: values.volumeIsLocal, isBrowsable: values.volumeIsBrowsable,
                      isInternal: values.volumeIsInternal, isReadOnly: values.volumeIsReadOnly)
            else { return nil }
            return try? VolumeInfo.reading(containing: url.path)
        }
    }

    /// Whether the menu lists a mounted disk with the space available on it: local, shown in
    /// Finder, not part of the Mac (disk images don't say), and writable. Network volumes are
    /// left out, since reading them can wait on the network. Read-only disks, such as an
    /// installer's disk image or a drive macOS can only read, are left out too: they report
    /// free space although nothing can be written to them.
    nonisolated static func listsAsOtherDisk(isLocal: Bool?, isBrowsable: Bool?, isInternal: Bool?, isReadOnly: Bool?) -> Bool {
        isLocal == true && isBrowsable == true && isInternal != true && isReadOnly != true
    }

    public func setThreshold(_ threshold: UInt64) {
        guard LowSpaceAlerts.thresholds.contains(threshold) else { return }
        self.threshold = threshold
        preferences.threshold = threshold
    }

    /// Turns notifications on or off. Turning them on asks macOS for permission, which shows
    /// its prompt only the first time; nothing else ever asks. Then reads at once, so space
    /// that's low already is notified now.
    public func setAlertsEnabled(_ enabled: Bool) async {
        guard !isRequestingPermission else { return }
        guard enabled else {
            alertsEnabled = false
            preferences.alertsEnabled = false
            alertProblem = nil
            return
        }
        guard isEnabled, !alertsEnabled else { return }
        isRequestingPermission = true
        let allowed: Bool
        do {
            allowed = try await notifications.requestPermission()
        } catch {
            isRequestingPermission = false
            alertProblem = Self.describe(error)
            return
        }
        isRequestingPermission = false
        guard allowed else {
            alertProblem = Self.describe(StorageMonitorError.notificationsDenied)
            return
        }
        guard isEnabled else { return }
        alertsEnabled = true
        preferences.alertsEnabled = true
        alertProblem = nil
        await refresh()
    }

    /// Reads the volume now: the menu does when it opens. A reading already under way counts.
    public func refresh() async {
        guard isEnabled, !isReading else { return }
        let current = generation
        isReading = true
        defer { isReading = false }
        let reading: VolumeReading
        do {
            reading = try await reader()
        } catch {
            if current == generation { readingProblem = Self.describe(error) }
            return
        }
        guard current == generation else { return }
        latest = reading
        readingProblem = nil
        await notifyIfLow(reading)
        guard current == generation else { return }
        await keep(reading)
    }

    /// The menu bar's text: the space available, or a dash while there's no current reading.
    public var menuBarTitle: String {
        guard readingProblem == nil, let latest else { return "—" }
        return ByteCount(latest.space.availableIncludingPurgeable).formatted
    }

    /// The space available over the kept readings and the latest one, oldest first, for the
    /// menu's chart: empty until there are two points to draw a line between.
    public var history: [StorageSample] {
        guard let latest else { return [] }
        var points = samples.filter { $0.volumeID == latest.volumeID && $0.observedAt < latest.observedAt }
        points.append(latest.sample)
        return points.count >= 2 ? points : []
    }

    /// How the space available changed since the oldest kept reading of the same volume, once
    /// that's at least an hour older than the latest reading.
    public var trend: StorageTrend? {
        guard let latest, let first = samples.first, first.volumeID == latest.volumeID,
              latest.observedAt.timeIntervalSince(first.observedAt) >= 3_600
        else { return nil }
        return StorageTrend(
            since: first.observedAt, earlier: first.space.availableIncludingPurgeable,
            now: latest.space.availableIncludingPurgeable)
    }

    private func notifyIfLow(_ reading: VolumeReading) async {
        let before = alerts
        alerts.observe(reading.sample, threshold: threshold)
        if alerts != before { preferences.alerts = alerts }
        guard alertsEnabled, alerts.shouldNotify(reading.sample, threshold: threshold) else { return }
        let (title, body) = Self.lowSpaceText(reading, threshold: threshold)
        do {
            try await notifications.showLowSpace(title: title, body: body)
        } catch {
            alertProblem = Self.describe(error)
            return
        }
        // Shown, so it counts even if the monitor was turned off meanwhile.
        alerts.notified(reading.sample)
        preferences.alerts = alerts
        alertProblem = nil
    }

    /// Keeps the first reading of each hour for the trend, off the main thread, so the database
    /// is written at most once an hour.
    private func keep(_ reading: VolumeReading) async {
        guard let store else { return }
        if let newest = samples.last, newest.volumeID == reading.volumeID,
           Self.hour(of: newest.observedAt) == Self.hour(of: reading.observedAt)
        {
            return
        }
        let sample = reading.sample
        let current = generation
        do {
            let kept = try await Task.detached(priority: .utility) { try store.record(sample) }.value
            guard current == generation else { return }
            samples = kept
            historyProblem = nil
        } catch {
            historyProblem = "Raker couldn't keep this reading for the trend: \(error.localizedDescription)"
        }
    }

    private static func hour(of date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 / 3_600).rounded(.down))
    }

    static func lowSpaceText(_ reading: VolumeReading, threshold: UInt64) -> (title: String, body: String) {
        (
            "Less than \(ByteCount(threshold).formatted) available",
            "\(reading.volumeName) has \(ByteCount(reading.space.availableIncludingPurgeable).formatted) available, "
                + "counting space macOS can free up. Open Raker to see what uses the space."
        )
    }

    static func describe(_ error: any Error) -> String {
        (error as? any LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

/// How the space available changed between two readings of one volume.
public struct StorageTrend: Hashable, Sendable {
    public let since: Date
    public let earlier: UInt64
    public let now: UInt64
}

/// Where settings are kept: UserDefaults in the app. Tests keep them in memory, so they never
/// write to the Mac's preferences.
public protocol PreferenceStore: AnyObject {
    func object(forKey defaultName: String) -> Any?
    func set(_ value: Any?, forKey defaultName: String)
}

extension UserDefaults: PreferenceStore {}

/// The storage monitor's settings and what it remembers of the last notification. A value
/// this version doesn't offer, such as another threshold, reads as the default.
struct StorageMonitorPreferences {
    let defaults: any PreferenceStore

    private enum Key {
        static let enabled = "storageMonitor.enabled"
        static let alertsEnabled = "storageMonitor.alertsEnabled"
        static let threshold = "storageMonitor.alertThresholdBytes"
        static let notifiedVolume = "storageMonitor.notifiedVolume"
        static let lastNotifiedAt = "storageMonitor.lastNotifiedAt"
    }

    var isEnabled: Bool {
        get { defaults.object(forKey: Key.enabled) as? Bool ?? false }
        nonmutating set { defaults.set(newValue, forKey: Key.enabled) }
    }

    var alertsEnabled: Bool {
        get { defaults.object(forKey: Key.alertsEnabled) as? Bool ?? false }
        nonmutating set { defaults.set(newValue, forKey: Key.alertsEnabled) }
    }

    var threshold: UInt64 {
        get {
            guard let stored = defaults.object(forKey: Key.threshold) as? Int64,
                  let bytes = UInt64(exactly: stored), LowSpaceAlerts.thresholds.contains(bytes)
            else { return LowSpaceAlerts.defaultThreshold }
            return bytes
        }
        nonmutating set { defaults.set(Int64(clamping: newValue), forKey: Key.threshold) }
    }

    var alerts: LowSpaceAlerts {
        get {
            let volume = (defaults.object(forKey: Key.notifiedVolume) as? String)
                .flatMap { UUID(uuidString: $0)?.uuidString == $0 ? $0 : nil }
            return LowSpaceAlerts(notifiedVolumeID: volume, lastNotifiedAt: defaults.object(forKey: Key.lastNotifiedAt) as? Date)
        }
        nonmutating set {
            defaults.set(newValue.notifiedVolumeID, forKey: Key.notifiedVolume)
            defaults.set(newValue.lastNotifiedAt, forKey: Key.lastNotifiedAt)
        }
    }
}
