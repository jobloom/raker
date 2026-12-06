import Foundation

/// Where a finding goes when a plan runs.
public enum Destination: Codable, Sendable, Hashable {
    /// The default for everything: the item can be put back from History until the Trash is
    /// emptied.
    case trash
    /// Permanent deletion, which can't be undone. Only for items a rule marks as rebuilding
    /// themselves (`Finding.isRuleMarkedRebuildable`), and only after the person turned it on.
    case delete
    /// For example, setting duplicates aside in a folder.
    case move(to: String)
    /// iCloud Drive: keep the cloud copy, free the local one.
    case removeDownload
    /// A typed maintenance or developer action.
    case action(id: String)
}

public struct PlanItem: Codable, Sendable, Hashable {
    public var finding: Finding
    public var destination: Destination

    public init(finding: Finding, destination: Destination) {
        self.finding = finding
        self.destination = destination
    }
}

/// The only way anything gets removed: a reviewed, validated, immutable list of items.
public struct CleanupPlan: Codable, Sendable, Identifiable {
    public let id: UUID
    public let createdAt: Date
    public let items: [PlanItem]
    /// Measured when the plan is created, so the receipt can report the observed change.
    public let spaceBefore: VolumeSpace?

    public init(id: UUID = UUID(), createdAt: Date = .now, items: [PlanItem], spaceBefore: VolumeSpace?) {
        self.id = id
        self.createdAt = createdAt
        self.items = items
        self.spaceBefore = spaceBefore
    }

    /// The items this plan deletes permanently. They can't be put back.
    public var deletedPermanently: [PlanItem] {
        items.filter { $0.destination == .delete }
    }

    /// The items this plan moves to the Trash, where they can be put back from.
    public var movedToTrash: [PlanItem] {
        items.filter { $0.destination == .trash }
    }
}
