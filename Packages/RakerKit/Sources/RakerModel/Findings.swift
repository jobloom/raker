import Foundation

/// How careful the user must be with a finding.
public enum SafetyLevel: Int, Codable, Sendable, Comparable, CaseIterable {
    /// Caches, logs and build output that the owning app recreates.
    case regenerable
    /// Personal data or a judgment call. Never preselected.
    case review
    /// System-level or lossy. Hidden unless Expert mode is on.
    case expert

    public static func < (lhs: SafetyLevel, rhs: SafetyLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// A stable, dotted category name such as "downloads.installers".
public struct CategoryID: RawRepresentable, Codable, Sendable, Hashable, ExpressibleByStringLiteral {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(stringLiteral value: String) {
        self.rawValue = value
    }
}

/// Why something was found.
public enum Evidence: Codable, Sendable, Hashable {
    case rule(id: String)
    case downloadedFrom(String)
    case lastOpened(Date)
    case largerThan(bytes: UInt64)
    case olderThan(days: Int)
    case matchedBundleID(String)
    /// The app or tool that owns the item, identified from its folder name.
    case owner(name: String, bundleID: String?)
    /// The folder is named after an app, but no installed app uses that name.
    case ownerNotInstalled(bundleID: String)
    /// An installer or app copy whose app is already installed.
    case appInstalled(name: String)
    /// An exact copy of another file, which stays. Cleanup checks that file is still there,
    /// unchanged, before removing this one.
    case duplicateOf(path: String, identity: FileIdentity)
    /// Evidence of a kind a later feature adds, such as a Homebrew cask that lists the item:
    /// the kind's name ("homebrew.cask") and its values (the cask's token). The sidebar area
    /// that adds the kind says how the inspector shows it (`AppShell/Areas`), so this list
    /// needn't grow for it.
    case custom(kind: String, values: [String])
}

/// Conditions that must hold before a finding can be acted on.
public enum Constraint: Codable, Sendable, Hashable {
    case requiresQuit(bundleID: String)
    case requiresHelper
    case synced(provider: String)
    case notRestorable
    /// Data an app manages, such as its library or database: removing it here breaks the app.
    /// It's staged only after the person confirms, and skipped while the app runs.
    case managedByApp(name: String, bundleIDs: [String])
    /// The person confirmed removing data an app manages, after Raker said that breaks the app.
    case appDataRemovalConfirmed
}

/// What a finding is about.
public enum Subject: Codable, Sendable, Hashable {
    case file(FileRef)
    case duplicateSet(id: String)
    case app(bundleID: String, path: String)
    case action(id: String)
}

/// A candidate for cleanup, with everything the review screen needs to explain it.
public struct Finding: Identifiable, Codable, Sendable, Hashable {
    public var id: String
    public var subject: Subject
    public var category: CategoryID
    public var safety: SafetyLevel
    public var size: SizeEstimate
    public var evidence: [Evidence]
    /// What it is and what happens if it's removed.
    public var explanation: String
    public var constraints: [Constraint]
    /// True only for regenerable items from trusted rules.
    public var preselected: Bool

    public init(
        id: String,
        subject: Subject,
        category: CategoryID,
        safety: SafetyLevel,
        size: SizeEstimate,
        evidence: [Evidence] = [],
        explanation: String,
        constraints: [Constraint] = [],
        preselected: Bool = false
    ) {
        self.id = id
        self.subject = subject
        self.category = category
        self.safety = safety
        self.size = size
        self.evidence = evidence
        self.explanation = explanation
        self.constraints = constraints
        // Only regenerable data may ever start selected.
        self.preselected = preselected && safety == .regenerable
    }

    /// The app that manages this item, when it's data such as an app's library or database.
    public var managingApp: (name: String, bundleIDs: [String])? {
        for constraint in constraints {
            if case .managedByApp(let name, let bundleIDs) = constraint { return (name, bundleIDs) }
        }
        return nil
    }

    /// Whether the person confirmed removing this app data, knowing it breaks the app.
    public var isAppDataRemovalConfirmed: Bool {
        constraints.contains(.appDataRemovalConfirmed)
    }

    /// Whether a cleanup rule marks this item as data that rebuilds itself, such as a cache, a
    /// temporary file or a log. Only such items may ever be deleted permanently, and only when
    /// the person asked for that. Anything else, a person's own files included, never is.
    public var isRuleMarkedRebuildable: Bool {
        safety == .regenerable && evidence.contains { if case .rule = $0 { true } else { false } }
    }
}
