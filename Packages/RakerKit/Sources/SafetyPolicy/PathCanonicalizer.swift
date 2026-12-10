import Foundation

/// Turns paths into a canonical form so that different spellings of the same location
/// compare equal.
///
/// - Resolves `.` and `..` and repeated separators lexically, never touching the disk.
/// - Maps aliases: `/var`, `/tmp` and `/etc` are symlinks into `/private`, and paths under
///   `/System/Volumes/Data` are the same items as the firmlinked paths at the root.
/// - The comparison key is NFC-normalized and case-folded, because default APFS volumes
///   are case- and normalization-insensitive: `/SYSTEM` is `/System`.
public enum PathCanonicalizer {
    /// The canonical spelling of an absolute path, or `nil` for a relative path.
    public static func canonicalize(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        var components: [Substring] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch component {
            case ".":
                continue
            case "..":
                if !components.isEmpty { components.removeLast() }
            default:
                components.append(component)
            }
        }
        return "/" + resolvingAliases(components).joined(separator: "/")
    }

    /// A key for comparing paths: canonical, NFC-normalized and case-folded.
    public static func comparisonKey(for path: String) -> String? {
        canonicalize(path).map(fold)
    }

    static func fold(_ string: String) -> String {
        string.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: nil)
    }

    /// The Data volume's path comes off first, as often as it's repeated, and then `/var`, `/tmp`
    /// or `/etc` become their folders in `/private`, so canonicalizing a canonical path again
    /// changes nothing: `/System/Volumes/Data/tmp` is `/private/tmp`, never `/tmp`.
    private static func resolvingAliases(_ components: [Substring]) -> [Substring] {
        var components = components[...]
        while components.count >= 3, components.prefix(3).map({ fold(String($0)) }) == ["system", "volumes", "data"] {
            components = components.dropFirst(3)
        }
        guard let first = components.first else { return [] }
        switch fold(String(first)) {
        case "var", "tmp", "etc":
            return ["private"] + components
        default:
            return Array(components)
        }
    }
}
