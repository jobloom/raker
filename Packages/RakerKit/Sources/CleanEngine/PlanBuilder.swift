import RakerModel

/// Turns reviewed findings into a plan, choosing where each item goes.
///
/// Everything goes to the Trash, so every cleanup can be undone from History until the Trash is
/// emptied. The one exception needs the person's consent: with `permanentlyDeleteRebuildable`
/// on, items a rule marks as rebuilding themselves are deleted permanently instead. Nothing
/// else is ever deleted permanently, whatever the setting.
public enum PlanBuilder {
    /// - Parameters:
    ///   - permanentlyDeleteRebuildable: The person turned on permanent deletion for caches,
    ///     temporary files and other items that rebuild themselves: the app's setting, or
    ///     `raker clean --permanently-delete-rebuildable`. Off unless they did.
    public static func plan(
        for findings: [Finding], permanentlyDeleteRebuildable: Bool = false, spaceBefore: VolumeSpace?
    ) -> CleanupPlan {
        let items = findings.map { finding in
            PlanItem(finding: finding, destination: destination(of: finding, permanentlyDeleteRebuildable: permanentlyDeleteRebuildable))
        }
        return CleanupPlan(items: items, spaceBefore: spaceBefore)
    }

    /// Where a finding goes: the Trash, unless permanent deletion is on and a rule marks the
    /// finding as rebuilding itself.
    public static func destination(of finding: Finding, permanentlyDeleteRebuildable: Bool) -> Destination {
        permanentlyDeleteRebuildable && finding.isRuleMarkedRebuildable ? .delete : .trash
    }
}
