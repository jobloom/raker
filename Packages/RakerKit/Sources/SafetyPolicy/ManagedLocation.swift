import Foundation

/// Data an app manages itself, such as a media library, a catalog or a database.
///
/// The app keeps its own record of what's there, so removing any part of it from outside the
/// app breaks the app. Raker never counts it as a cache, a temporary file or an old download,
/// never selects it for you, and asks before you stage it. Once the app is removed, Leftovers
/// lists its data as the app's, still unselected. The rule pack lists these
/// locations; the safety policy also treats everything in an app's sandbox container as data the
/// app manages, except its caches and temporary files.
public struct ManagedLocation: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    /// What it is, as lists and questions name it: "Trice's library".
    public var title: String
    /// The app that manages it: "Trice".
    public var app: String
    /// The app's bundle IDs, to tell whether it's running and to open it.
    public var bundleIDs: [String]
    /// Where it is. In the rule pack, a path may start with `~` or a `$VARIABLE`; the policy
    /// takes them expanded. `*` and `?` match within one name, as in `learner.sqlite*`.
    public var paths: [String]
    /// Library packages, and catalog files, with these extensions wherever they are, such as
    /// `photoslibrary`. A library package is one item: nothing inside it is removed on its own.
    public var extensions: [String]
    /// One plain sentence: what it is, and why removing it here breaks the app.
    public var explanation: String

    public init(
        id: String, title: String, app: String, bundleIDs: [String] = [], paths: [String] = [],
        extensions: [String] = [], explanation: String
    ) {
        self.id = id
        self.title = title
        self.app = app
        self.bundleIDs = bundleIDs
        self.paths = paths
        self.extensions = extensions
        self.explanation = explanation
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        app = try container.decode(String.self, forKey: .app)
        bundleIDs = try container.decodeIfPresent([String].self, forKey: .bundleIDs) ?? []
        paths = try container.decodeIfPresent([String].self, forKey: .paths) ?? []
        extensions = try container.decodeIfPresent([String].self, forKey: .extensions) ?? []
        explanation = try container.decode(String.self, forKey: .explanation)
    }

    /// The data an app keeps in its sandbox container, `~/Library/Containers/<id>`, or in a
    /// group container it shares with its helpers or other apps.
    static func sandbox(_ identifier: String, path: String, isGroup: Bool) -> ManagedLocation {
        ManagedLocation(
            id: (isGroup ? "group-container:" : "container:") + identifier,
            title: isGroup ? "Data shared by \(identifier)" : "\(identifier)'s data",
            app: identifier,
            bundleIDs: isGroup ? [] : [identifier],
            paths: [path],
            explanation: isGroup
                ? "Data apps share through this group container. Only its caches and temporary files are ever cleaned; removing anything else here breaks the apps that use it."
                : "What this app keeps in its sandbox: its documents, libraries, settings and databases. Only its caches and temporary files are ever cleaned; removing anything else here breaks the app."
        )
    }
}

/// The listed locations in the form the policy compares: canonical, case-folded components.
struct ManagedIndex: Sendable {
    private struct Entry: Sendable {
        let components: [Substring]
        let location: ManagedLocation
    }

    private let entries: [Entry]
    /// Extensions, case-folded, and the location each belongs to.
    private let extensions: [String: ManagedLocation]

    init(_ locations: [ManagedLocation]) {
        var entries: [Entry] = []
        var extensions: [String: ManagedLocation] = [:]
        for location in locations {
            for path in location.paths {
                // Paths that aren't absolute, such as one whose variable couldn't be expanded, match nothing.
                guard let key = PathCanonicalizer.comparisonKey(for: path), key != "/" else { continue }
                let components = key.split(separator: "/")
                entries.append(Entry(components: components, location: location))
            }
            for pathExtension in location.extensions where !pathExtension.isEmpty {
                let folded = PathCanonicalizer.fold(pathExtension.hasPrefix(".") ? String(pathExtension.dropFirst()) : pathExtension)
                if extensions[folded] == nil { extensions[folded] = location }
            }
        }
        self.entries = entries
        self.extensions = extensions
    }

    var isEmpty: Bool { entries.isEmpty && extensions.isEmpty }

    /// The listed location `components` is, or is inside.
    func location(containing components: [Substring]) -> ManagedLocation? {
        entries.first { entry in
            components.count >= entry.components.count
                && zip(entry.components, components).allSatisfy { Self.matches($0, $1) }
        }?.location
    }

    /// A listed location inside `components`: removing that folder would remove it too.
    func location(inside components: [Substring]) -> ManagedLocation? {
        entries.first { entry in
            entry.components.count > components.count
                && zip(entry.components, components).allSatisfy { Self.matches($0, $1) }
        }?.location
    }

    /// The location whose extension the item's name has.
    func location(named name: Substring) -> ManagedLocation? {
        guard !extensions.isEmpty, let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
        return extensions[String(name[name.index(after: dot)...])]
    }

    /// The library package a path is inside, if any: a folder on the way has a listed extension.
    func package(around components: [Substring]) -> ManagedLocation? {
        components.dropLast().lazy.compactMap { location(named: $0) }.first
    }

    /// One component of a folded pattern against one folded name.
    private static func matches(_ pattern: Substring, _ name: Substring) -> Bool {
        guard pattern.contains(where: { $0 == "*" || $0 == "?" || $0 == "[" }) else { return pattern == name }
        return fnmatch(String(pattern), String(name), 0) == 0
    }
}
