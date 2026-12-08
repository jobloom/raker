import Foundation
import RakerFoundation
import RakerModel
import ScanEngine

/// A list's findings of one kind, as Downloads and Large & Old group them.
public struct FindingGroup: Identifiable, Sendable {
    /// The kind's key, such as "archives".
    public let id: String
    public let title: String
    public let symbol: String
    /// Largest first.
    public let findings: [Finding]

    public var bytes: UInt64 { findings.reduce(UInt64(0)) { $0 &+ $1.size.allocated } }
}

/// Choosing many findings at once: by kind, by age, or the other way round. Bulk choices never
/// take what must stay or can't go: a synced item, data an app manages, or the copy of a
/// duplicate that stays. Those are chosen one by one, or not at all.
enum BulkSelection {
    /// Whether a bulk choice may take the finding.
    /// - Parameter keptCopies: Paths of the copies that stay in the duplicate sets found.
    static func isSelectable(_ finding: Finding, keptCopies: Set<String>) -> Bool {
        !finding.isSynced && finding.managingApp == nil && !keptCopies.contains(finding.path)
    }

    /// The selection with every selectable finding that matches added. Nothing is taken out.
    static func adding(_ findings: [Finding], where matches: (Finding) -> Bool, to selection: Set<String>,
                       keptCopies: Set<String>) -> Set<String> {
        selection.union(findings.filter { isSelectable($0, keptCopies: keptCopies) && matches($0) }.map(\.id))
    }

    /// The selection with the selectable findings listed taken out. Others stay as they are.
    static func removing(_ findings: [Finding], from selection: Set<String>, keptCopies: Set<String>) -> Set<String> {
        selection.subtracting(findings.filter { isSelectable($0, keptCopies: keptCopies) }.map(\.id))
    }

    /// Every selectable finding listed changes sides: the chosen ones are dropped and the rest
    /// chosen. What a bulk choice may not take keeps its state, chosen or not.
    static func inverting(_ selection: Set<String>, in findings: [Finding], keptCopies: Set<String>) -> Set<String> {
        var inverted = selection
        for finding in findings where isSelectable(finding, keptCopies: keptCopies) {
            if inverted.contains(finding.id) {
                inverted.remove(finding.id)
            } else {
                inverted.insert(finding.id)
            }
        }
        return inverted
    }

    /// Whether the finding wasn't opened for `days`: when it was last opened, or, when macOS
    /// doesn't know, when it last changed, as Large & Old counts.
    static func isUnused(_ finding: Finding, forDays days: Int, now: Date = Date()) -> Bool {
        lastUsed(finding) < now.addingTimeInterval(-Double(days) * 86_400)
    }

    static func lastUsed(_ finding: Finding) -> Date {
        if let opened = finding.lastOpened { return opened }
        if case .file(let ref) = finding.subject {
            return Date(timeIntervalSince1970: TimeInterval(ref.identity.modificationTime) / 1_000_000_000)
        }
        return .distantFuture
    }

    /// The findings in groups by kind, the largest group first, each largest first.
    /// - Parameter kind: The kind a finding belongs to: its group's key, title and symbol.
    static func groups(_ findings: [Finding], by kind: (Finding) -> (id: String, title: String, symbol: String))
        -> [FindingGroup] {
        var order: [String] = []
        var members: [String: [Finding]] = [:]
        var labels: [String: (title: String, symbol: String)] = [:]
        for finding in findings {
            let key = kind(finding)
            if members[key.id] == nil {
                order.append(key.id)
                labels[key.id] = (key.title, key.symbol)
            }
            members[key.id, default: []].append(finding)
        }
        return order.map { id in
            FindingGroup(id: id, title: labels[id]?.title ?? id, symbol: labels[id]?.symbol ?? "doc",
                         findings: (members[id] ?? []).sorted { $0.size.allocated > $1.size.allocated })
        }
        .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.title < $1.title }
    }
}

/// What Downloads groups by: the Overview's kinds, and data apps manage on its own.
func downloadsKind(of finding: Finding) -> (id: String, title: String, symbol: String) {
    if finding.managingApp != nil { return ("managed", "Data Apps Manage", "lock") }
    let raw = finding.category.rawValue.split(separator: ".").last.map(String.init) ?? ""
    let kind = StorageKind(rawValue: raw) ?? .other
    return (kind.rawValue, kind.title, kind.symbol)
}

/// What Large & Old groups by: the kinds it can narrow to, everything else as other, and data
/// apps manage on its own.
func largeFileKind(of finding: Finding) -> (id: String, title: String, symbol: String) {
    if finding.managingApp != nil { return ("managed", "Data Apps Manage", "lock") }
    let name = Paths.lastComponent(finding.path)
    guard let kind = LargeFileKind(name: name, isFolder: false) ?? LargeFileKind(name: name, isFolder: true) else {
        return ("other", "Other", "square.grid.2x2")
    }
    return (kind.rawValue, kind.title, kind.symbol)
}
