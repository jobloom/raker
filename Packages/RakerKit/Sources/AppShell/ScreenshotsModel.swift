import FileSystemKit
import Foundation
import Observation
import RakerFoundation
import RakerModel
import ScanEngine

/// Explore › Screenshots & Media: the screenshots and screen recordings found, by month, and how
/// much Music, TV and Podcasts keep downloaded (`ScreenshotFinder`, `DownloadedMedia`).
///
/// Looking starts when the person asks, since reading the screenshot folder, the Desktop unless
/// they chose another, is what makes macOS ask about it. Nothing is chosen for them: checking a
/// screenshot stages it, and it goes to the Trash. Downloaded media is information: each app
/// removes its own downloads.
@MainActor
@Observable
public final class ScreenshotsModel {
    /// Where the last search looked, and what it couldn't read.
    public struct Summary: Sendable, Equatable {
        public var location: ScreenshotLocation
        /// macOS kept Raker out of the screenshot folder.
        public var folderRefused: Bool
        /// Whether Spotlight answered; without it, only the screenshot folder was looked in.
        public var spotlightAnswered: Bool
        /// Screen captures Spotlight knows of in folders macOS hasn't let Raker read yet.
        public var notRead: Int
    }

    public private(set) var phase: AppModel.Phase = .idle
    /// The screenshots and screen recordings found, the newest first. What a cleanup removed,
    /// and what the person excludes or locks, leaves the list.
    public internal(set) var findings: [Finding] = []
    public private(set) var summary: Summary?
    /// What Music, TV and Podcasts keep downloaded, in that order.
    public private(set) var media: [MediaDownloads] = []
    /// Months the person closed, by their key ("2026-12").
    public var collapsedMonths: Set<String> = []
    /// The order each month is listed in: the largest first, unless a column is chosen.
    var sortOrder = [KeyPathComparator(\Finding.size.allocated, order: .reverse)]

    /// The home folder looked in; tests give a folder of their own.
    @ObservationIgnored let home: String
    /// Reads where the Screenshot app saves, in a home folder.
    @ObservationIgnored let location: @Sendable (String) -> ScreenshotLocation
    /// Runs `mdfind`; nil looks in the screenshot folder only.
    @ObservationIgnored let spotlight: (any ProcessRunning)?
    @ObservationIgnored let flag: any ScreenCaptureFlagReading

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var cancellation: CancellationFlag?
    /// Ignores results of a search since replaced.
    @ObservationIgnored private var generation = 0

    public init(
        home: String = NSHomeDirectory(),
        location: @escaping @Sendable (String) -> ScreenshotLocation = { ScreenshotLocation.current(home: $0) },
        spotlight: (any ProcessRunning)? = ProcessRunner(), flag: any ScreenCaptureFlagReading = ScreenCaptureAttribute()
    ) {
        self.home = home
        self.location = location
        self.spotlight = spotlight
        self.flag = flag
    }

    /// Looks for screenshots and measures the media apps' downloads, replacing a search under
    /// way. Reads only, all of it off the main thread, where macOS may hold a read up while it
    /// asks the person about a folder.
    /// - Parameters:
    ///   - prepare: Where the Screenshot app saves, read from its settings, makes the finder and
    ///     the folders the search leaves closed.
    ///   - found: What the search found, once it's shown, for the Tray and the Access Center.
    func find(prepare: @escaping @Sendable (ScreenshotLocation) -> (finder: ScreenshotFinder, gate: ReadGate),
              found: @escaping @MainActor (ScreenshotFinder.Report) -> Void) {
        cancellation?.cancel()
        let flag = CancellationFlag()
        cancellation = flag
        generation += 1
        let current = generation
        phase = .scanning
        let home = home
        let location = location
        task = Task {
            let (report, media) = await Task.detached(priority: .userInitiated) {
                let (finder, gate) = prepare(location(home))
                let mayRead: (String) -> Bool = { gate.mayRead($0) }
                return (finder.find(mayRead: mayRead, cancellation: flag),
                        DownloadedMedia.measure(home: home, mayRead: mayRead, cancellation: flag))
            }.value
            guard generation == current else { return }
            guard let report, let media else {
                phase = summary == nil ? .idle : .finished
                return
            }
            findings = report.findings
            summary = Summary(location: report.location, folderRefused: report.folderRefused,
                              spotlightAnswered: report.spotlightAnswered, notRead: report.notRead)
            self.media = media
            phase = .finished
            found(report)
        }
    }

    /// Stops looking; what the last search found stays.
    public func cancel() {
        cancellation?.cancel()
        generation += 1
        phase = summary == nil ? .idle : .finished
    }

    /// Space the screenshots listed take on disk.
    public var bytes: UInt64 { findings.reduce(0) { $0 &+ $1.size.allocated } }

    /// The screenshots by the month they were taken, the newest month first.
    public var months: [FindingGroup] {
        Self.months(of: findings)
    }

    /// Findings by the month they were taken in, the newest month first; ones whose date isn't
    /// known come last. Months are keyed by the Gregorian calendar, such as 2026-12, whatever
    /// calendar titles them.
    nonisolated static func months(of findings: [Finding], calendar: Calendar = .current) -> [FindingGroup] {
        var order: [String] = []
        var members: [String: [Finding]] = [:]
        var titles: [String: String] = [:]
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        for finding in findings {
            let key: String
            if let date = ScreenshotFinder.takenDate(of: finding) {
                let parts = gregorian.dateComponents([.year, .month], from: date)
                key = String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
                if titles[key] == nil {
                    var style = Date.FormatStyle.dateTime.month(.wide).year()
                    style.calendar = calendar
                    style.timeZone = calendar.timeZone
                    titles[key] = date.formatted(style)
                }
            } else {
                key = "unknown"
                titles[key] = "Date Unknown"
            }
            if members[key] == nil { order.append(key) }
            members[key, default: []].append(finding)
        }
        return order.sorted { first, second in
            if first == "unknown" { return false }
            if second == "unknown" { return true }
            return first > second
        }
        .map { key in
            FindingGroup(id: key, title: titles[key] ?? key, symbol: "calendar",
                         findings: (members[key] ?? []).sorted { $0.size.allocated > $1.size.allocated })
        }
    }
}
