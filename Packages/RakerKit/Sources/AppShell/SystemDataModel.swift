import CleanEngine
import Darwin
import FileSystemKit
import Foundation
import Observation
import RakerFoundation
import RakerModel
import ScanEngine

/// System › System Data: what System Settings counts as System Data and what it's made of
/// (`SystemDataExplainer`).
///
/// Measuring reads as the person and changes nothing, so it starts when the screen first appears.
/// Folders only root can read are measured only when the person asks: one `raker root measure`
/// for all of them, through macOS's administrator prompt, never on its own.
@MainActor
@Observable
public final class SystemDataModel {
    public enum Phase: Equatable, Sendable {
        case idle
        case measuring(measured: Int, total: Int)
        case finished
    }

    public private(set) var phase: Phase = .idle
    /// The explanation of the last measurement; kept while measuring again.
    public private(set) var report: SystemDataReport?
    /// Measuring the folders only root can read, through the administrator prompt.
    public private(set) var isMeasuringAsRoot = false
    /// What the last measuring did when it needs saying, such as a cancelled password prompt.
    public private(set) var notice: String?

    @ObservationIgnored private var measurement: SystemDataMeasurement?
    @ObservationIgnored private let administrator: (any RootCommandRunning)?
    @ObservationIgnored private let personUID: uid_t
    @ObservationIgnored private let environment: @Sendable () -> SystemDataEnvironment
    @ObservationIgnored private let space: @Sendable () -> VolumeSpace?
    @ObservationIgnored private let snapshots: @Sendable () -> Result<[LocalSnapshot], LocalSnapshots.Problem>
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var cancellation: CancellationFlag?
    /// Ignores results of a measurement since replaced.
    @ObservationIgnored private var generation = 0

    /// - Parameters:
    ///   - administrator: Runs `raker root measure` as root after macOS asks for a password; nil
    ///     when the app has no CLI inside, as when it runs from the build folder.
    ///   - environment: The home folder and the disk to explain; this Mac's by default.
    public init(
        administrator: (any RootCommandRunning)? = AdministratorPrompt.forThisApp(), personUID: uid_t = getuid(),
        environment: @escaping @Sendable () -> SystemDataEnvironment = { .current() },
        space: @escaping @Sendable () -> VolumeSpace? = { try? VolumeInfo.space(containing: "/") },
        snapshots: @escaping @Sendable () -> Result<[LocalSnapshot], LocalSnapshots.Problem> = { LocalSnapshots.list() }
    ) {
        self.administrator = administrator
        self.personUID = personUID
        self.environment = environment
        self.space = space
        self.snapshots = snapshots
    }

    public var isMeasuring: Bool {
        if case .measuring = phase { return true }
        return false
    }

    /// Measures System Data as the person, replacing a measurement under way. Reads only.
    public func measure() {
        cancellation?.cancel()
        let flag = CancellationFlag()
        cancellation = flag
        generation += 1
        let current = generation
        notice = nil
        phase = .measuring(measured: 0, total: 0)
        let environment = environment
        let space = space
        let snapshots = snapshots
        let progress: @Sendable (Int, Int) -> Void = { [weak self] measured, total in
            Task { @MainActor in
                guard let self, self.generation == current, self.isMeasuring else { return }
                self.phase = .measuring(measured: measured, total: total)
            }
        }
        task = Task {
            let measured = await Task.detached(priority: .userInitiated) { () -> SystemDataMeasurement? in
                guard let space = space() else { return nil }
                return SystemDataExplainer.measure(environment: environment(), space: space, snapshots: snapshots(),
                                                   cancellation: flag, progress: progress)
            }.value
            guard generation == current else { return }
            if let measured {
                measurement = measured
                report = measured.report
                phase = .finished
            } else {
                phase = report == nil ? .idle : .finished
                notice = "The startup disk's space couldn't be read, so System Data couldn't be worked out."
            }
        }
    }

    /// Stops measuring; the last explanation stays.
    public func cancel() {
        cancellation?.cancel()
        generation += 1
        phase = report == nil ? .idle : .finished
    }

    // MARK: Folders only root can read

    /// Whether measuring the root-only folders can be asked for now.
    public var canMeasureAsRoot: Bool {
        administrator != nil && phase == .finished && !isMeasuringAsRoot && report?.rootFolders.isEmpty == false
    }

    /// The arguments after `raker` for measuring the folders only root can read, all in one command.
    public var rootArguments: [String] {
        SystemDataExplainer.rootMeasureArguments(personUID: personUID, folders: report?.rootFolders ?? [])
    }

    /// The exact command the administrator's measuring runs, as Terminal would take it: for the
    /// screen to show before asking, and to copy where the app has no CLI inside.
    public var rootCommandLine: String {
        let raker = administrator?.executable ?? "/Applications/Raker.app/Contents/Helpers/raker"
        return "sudo " + RootJob.commandLine([raker] + rootArguments)
    }

    /// Measures the folders only root can read, in one `raker root measure` through macOS's
    /// administrator prompt, and takes in what it found. Nothing is changed or recorded; a
    /// cancelled prompt leaves the explanation as it was.
    public func measureAsRoot() async {
        guard canMeasureAsRoot, let administrator, let folders = report?.rootFolders, !folders.isEmpty else { return }
        isMeasuringAsRoot = true
        notice = nil
        let current = generation
        let arguments = rootArguments
        let count = folders.count
        let prompt = "Raker needs an administrator’s password to measure \(count) folder\(count == 1 ? "" : "s") only root "
            + "can read. Nothing is changed."
        let (run, output) = await Task.detached(priority: .userInitiated) {
            administrator.runCommand(arguments, prompt: prompt)
        }.value
        isMeasuringAsRoot = false
        guard generation == current, var measurement else { return }
        switch run {
        case .cancelled:
            notice = "Nothing was measured: the password prompt was cancelled."
        case .unavailable(let why):
            notice = "Raker couldn't ask for an administrator's password (\(why))."
        case .ran(let succeeded, let message):
            guard let measured = try? RootFolderMeasurement.decode(output) else {
                notice = succeeded
                    ? "The measuring finished, but Raker couldn't read what it printed."
                    : "The measuring didn't finish" + (message.isEmpty ? "." : ": \(message)")
                return
            }
            measurement.merge(measured)
            self.measurement = measurement
            report = measurement.report
            let refused = measured.filter { $0.refusal != nil }.count
            let done = measured.count - refused
            notice = "Measured \(done.formatted()) folder\(done == 1 ? "" : "s") as root"
                + (refused > 0 ? "; \(refused.formatted()) couldn't be." : ".")
        }
    }
}

/// System › Snapshots: the startup disk's local snapshots (`tmutil listlocalsnapshots /`) and
/// purgeable space, for the screen and the receipt's note about snapshots.
@MainActor
@Observable
public final class LocalSnapshotsModel {
    public private(set) var snapshots: Result<[LocalSnapshot], LocalSnapshots.Problem>?
    public private(set) var space: VolumeSpace?
    public private(set) var listedAt: Date?
    public private(set) var isListing = false

    @ObservationIgnored private let list: @Sendable () -> Result<[LocalSnapshot], LocalSnapshots.Problem>
    @ObservationIgnored private let readSpace: @Sendable () -> VolumeSpace?
    @ObservationIgnored private let now: @Sendable () -> Date

    public init(
        list: @escaping @Sendable () -> Result<[LocalSnapshot], LocalSnapshots.Problem> = { LocalSnapshots.list() },
        space: @escaping @Sendable () -> VolumeSpace? = { try? VolumeInfo.space(containing: "/") },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.list = list
        readSpace = space
        self.now = now
    }

    /// Lists the snapshots and reads the purgeable space again.
    public func refresh() async {
        guard !isListing else { return }
        isListing = true
        let list = list
        let readSpace = readSpace
        let (listed, space) = await Task.detached(priority: .userInitiated) { (list(), readSpace()) }.value
        snapshots = listed
        self.space = space
        listedAt = now()
        isListing = false
    }

    /// Lists them again unless that was done in the last minute.
    public func refreshIfStale(maxAge: TimeInterval = 60) async {
        if let listedAt, now().timeIntervalSince(listedAt) < maxAge { return }
        await refresh()
    }

    /// Whether local snapshots may hold part of what a cleanup removed: some are listed, or they
    /// couldn't be. False only once a listing found none.
    public var mayHoldSpace: Bool {
        switch snapshots {
        case .success(let found): !found.isEmpty
        case .failure, nil: true
        }
    }
}
