import FileSystemKit
import Foundation
import Observation
import RakerFoundation
import RakerModel
import ScanEngine

/// Clean › Device Backups: the iPhone, iPad and iPod backups Finder made on this Mac and the
/// software it downloaded for them (`DeviceBackups`), with the total System Settings counts as
/// iOS Files.
///
/// Listing reads only, so it runs when the screen appears. A backup may be the only copy of what
/// was on a device, so nothing here is ever chosen for the person, and a backup goes in the Tray
/// only after they answer a question that names the device, the date and what's lost with it; it
/// is checked again right then. Cleaning moves it to the Trash, where it can be put back.
@MainActor
@Observable
public final class DeviceBackupsModel {
    /// The question asked before a backup goes in the Tray.
    public struct StagingQuestion: Identifiable, Equatable {
        /// Each question is answered once, yes or no.
        public let id = UUID()
        public let backup: DeviceBackup
        /// It's the only backup of its device on this Mac.
        public let isOnlyBackup: Bool

        public var title: String {
            "Add the backup of “\(backup.title)” to the Tray?"
        }

        /// What the backup is and what's lost with it: the device, when it was backed up and its
        /// size, that it may be the only copy, and where it goes.
        public var message: String {
            var about = "Backed up"
            if let date = backup.details.lastBackupDate {
                about += " \(date.formatted(date: .abbreviated, time: .shortened))"
            }
            if let model = backup.model {
                // "an iPhone 14 Pro", "an iPad13,4"
                about += " from \(model.first.map { "aeiouAEIOU".contains($0) } == true ? "an" : "a") \(model)"
            }
            if let system = backup.system { about += " on \(system)" }
            about += ", \(ByteCount(backup.size.allocated).formatted)."
            var sentences = [about, "It may be the only copy of what was on the device, such as photos, messages and app data that aren't in iCloud."]
            if isOnlyBackup { sentences.append("It's the only backup of this device on this Mac.") }
            if backup.isEncrypted == true {
                sentences.append("It's encrypted, so it also holds the device's saved passwords, Wi-Fi settings and Health data.")
            }
            sentences.append("Cleaning the Tray moves it to the Trash, where you can put it back until the Trash is emptied.")
            return sentences.joined(separator: " ")
        }
    }

    /// The last listing; kept while listing again.
    public private(set) var listing: DeviceBackupListing?
    public private(set) var isListing = false
    /// The backup the person asked to stage, waiting for their answer.
    public private(set) var question: StagingQuestion?
    /// What the last action did when it needs saying, such as a backup that changed before it
    /// could be staged.
    public var notice: String?

    /// The home folder whose backups are listed; tests give a folder of their own.
    @ObservationIgnored let home: String
    @ObservationIgnored private let now: @Sendable () -> Date
    /// Ignores a listing since replaced, and stops it.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var cancellation: CancellationFlag?
    /// Questions already answered, yes or no: none is acted on twice.
    @ObservationIgnored private var answered: Set<UUID> = []
    /// Checks the backups in the Tray while there are some (`AppModel.watchStagedBackups`).
    @ObservationIgnored var watch: Task<Void, Never>?
    /// How often the backups in the Tray are checked.
    static let watchInterval: Duration = .seconds(10)

    public init(home: String = NSHomeDirectory(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.home = home
        self.now = now
    }

    /// Lists and measures the backups and firmware again, stopping a listing under way. Reads only.
    public func refresh() async {
        cancellation?.cancel()
        let flag = CancellationFlag()
        cancellation = flag
        generation += 1
        let current = generation
        isListing = true
        let home = home
        let now = now
        let listed = await Task.detached(priority: .userInitiated) {
            DeviceBackups.list(home: home, cancellation: flag, now: now())
        }.value
        guard generation == current else { return }
        isListing = false
        if let listed { listing = listed }
    }

    /// Asks before the backup goes in the Tray.
    public func ask(toStage backup: DeviceBackup) {
        notice = nil
        question = StagingQuestion(backup: backup, isOnlyBackup: listing?.isOnlyBackup(backup) ?? true)
    }

    /// Whether the question is showing, as a binding for a dialog. Closing only hides it: the
    /// dialog's own buttons answer, and its yes may still be on its way.
    public var isAsking: Bool {
        get { question != nil }
        set { if !newValue { question = nil } }
    }

    /// Answers no: nothing is staged, and the question can't be answered yes afterwards.
    public func cancelQuestion() {
        if let question { answered.insert(question.id) }
        question = nil
    }

    /// Takes the person's yes to `question`, once: false when it was answered already.
    func answerYes(_ question: StagingQuestion) -> Bool {
        if self.question?.id == question.id { self.question = nil }
        return answered.insert(question.id).inserted
    }
}
