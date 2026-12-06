import RakerModel

/// What `raker clean` cleans, from its flags. The command only parses them, so tests can check
/// the plan each combination of flags makes, and that it matches the app's.
public struct CleanCommandOptions: Sendable, Hashable {
    /// `--include-review`: also items that need review. They always go to the Trash.
    public var includeReview: Bool
    /// `--permanently-delete-rebuildable`: delete items a rule marks as rebuilding themselves
    /// instead of moving them to the Trash. Off unless the flag is given.
    public var permanentlyDeleteRebuildable: Bool

    public init(includeReview: Bool = false, permanentlyDeleteRebuildable: Bool = false) {
        self.includeReview = includeReview
        self.permanentlyDeleteRebuildable = permanentlyDeleteRebuildable
    }

    /// The plan for a rule scan's findings: the items that start selected in the app, plus items
    /// that need review when asked. Where each goes is decided as in the app.
    public func plan(for findings: [Finding], spaceBefore: VolumeSpace?) -> CleanupPlan {
        let chosen = findings.filter { $0.preselected || (includeReview && $0.safety == .review) }
        return PlanBuilder.plan(for: chosen, permanentlyDeleteRebuildable: permanentlyDeleteRebuildable,
                                spaceBefore: spaceBefore)
    }
}
