import Foundation
import SafetyPolicy

public enum RulePackError: Error, Equatable, CustomStringConvertible {
    case unreadable(String)
    case unsupportedSchema(Int)
    case duplicateRuleID(String)
    case unknownVariable(rule: String, path: String)
    case unsafeTarget(rule: String, path: String, reason: String)
    /// An entry of the list of data apps manage that can't protect anything as written.
    case invalidManagedData(id: String, problem: String)

    public var description: String {
        switch self {
        case .invalidManagedData(let id, let problem): "Managed data \(id) is invalid: \(problem)."
        case .unreadable(let detail): "The rule pack couldn't be read: \(detail)"
        case .unsupportedSchema(let schema): "Rule pack schema \(schema) isn't supported."
        case .duplicateRuleID(let id): "Two rules share the ID \(id)."
        case .unknownVariable(let rule, let path): "Rule \(rule) uses an unknown variable in \(path)."
        case .unsafeTarget(let rule, let path, let reason): "Rule \(rule) could reach a protected location (\(path): \(reason))."
        }
    }
}

public enum RulePackLoader {
    public static func decode(_ data: Data) throws(RulePackError) -> RulePack {
        let pack: RulePack
        do {
            pack = try JSONDecoder().decode(RulePack.self, from: data)
        } catch {
            throw .unreadable(String(describing: error))
        }
        guard pack.schema == RulePack.supportedSchema else { throw .unsupportedSchema(pack.schema) }
        return pack
    }

    /// Checks that rule IDs are unique, variables are known, every target could only reach
    /// locations the safety policy lets rules target (never data apps manage), and every entry
    /// of that list can protect something.
    ///
    /// Wildcards are probed with a placeholder name. The scanner still checks every real
    /// match against the policy, so this is a first line of defense, not the only one.
    public static func validate(_ pack: RulePack, environment: PathEnvironment) throws(RulePackError) {
        try validateManagedData(pack.managedData, environment: environment)
        let managed = pack.managedData(in: environment)
        let policy = SafetyPolicy(homeDirectory: environment.home, managedData: managed)
        let listed = managed.flatMap(\.paths)
        var seen = Set<String>()
        for rule in pack.rules {
            guard seen.insert(rule.id).inserted else { throw .duplicateRuleID(rule.id) }
            for target in rule.targets {
                guard let expanded = PathPattern.expand(target.path, in: environment) else {
                    throw .unknownVariable(rule: rule.id, path: target.path)
                }
                // A target whose matches could hold data an app manages could reach it.
                if listed.contains(where: { PathPattern.covers(expanded, path: $0) }) {
                    throw .unsafeTarget(rule: rule.id, path: target.path, reason: SafetyPolicy.Reason.managedByApp.rawValue)
                }
                var probe = expanded.split(separator: "/")
                    .map { PathPattern.hasWildcard($0) ? "raker-probe" : String($0) }
                    .reduce("") { $0 + "/" + $1 }
                if target.scope == .contents { probe += "/raker-probe" }
                switch policy.evaluate(probe) {
                case .allowed:
                    continue
                case .selectionOnly(let reason), .denied(let reason):
                    throw .unsafeTarget(rule: rule.id, path: target.path, reason: reason.rawValue)
                }
            }
        }
    }

    private static func validateManagedData(_ list: [ManagedLocation], environment: PathEnvironment) throws(RulePackError) {
        var seen = Set<String>()
        for entry in list {
            guard seen.insert(entry.id).inserted else { throw .invalidManagedData(id: entry.id, problem: "its ID is used twice") }
            guard !entry.title.isEmpty, !entry.app.isEmpty, !entry.explanation.isEmpty else {
                throw .invalidManagedData(id: entry.id, problem: "it needs a title, an app and an explanation")
            }
            guard !entry.paths.isEmpty || !entry.extensions.isEmpty else {
                throw .invalidManagedData(id: entry.id, problem: "it names no path and no extension")
            }
            for path in entry.paths where PathPattern.expand(path, in: environment) == nil {
                throw .unknownVariable(rule: entry.id, path: path)
            }
            for pathExtension in entry.extensions
                where pathExtension.isEmpty || pathExtension.contains(where: { "/.*?[]".contains($0) }) {
                throw .invalidManagedData(id: entry.id, problem: "\"\(pathExtension)\" isn't a plain extension")
            }
        }
    }
}
