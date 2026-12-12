import Darwin
import Foundation
import Testing
@testable import SafetyPolicy

/// SplitMix64: seeded, so a failure repeats exactly.
private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

private let policy = SafetyPolicy(
    homeDirectory: "/Users/alex",
    exclusions: ["/Users/alex/Library/Caches/Keep Me", "/Users/alex/Projets/Été"],
    lockedOriginals: ["/Users/alex/Pictures/Originals"],
    managedData: [
        ManagedLocation(id: "photos", title: "Photos library", app: "Photos", extensions: ["photoslibrary"], explanation: "Photos."),
        ManagedLocation(id: "mail", title: "Mail data", app: "Mail", paths: ["/Users/alex/Library/Mail"], explanation: "Mail."),
    ]
)

/// Paths with every kind of verdict, spelled canonically.
private let paths = [
    "/System/Library/Fonts/Helvetica.ttc",
    "/System/Library/Caches/com.apple.x",
    "/private/var/db/receipts/com.apple.pkg.x.plist",
    "/private/var/folders/xy/abc/C/com.example.app",
    "/private/tmp/build/x.o",
    "/private/etc/hosts",
    "/usr/bin/ls",
    "/usr/local/Homebrew/Library/Taps/x",
    "/Applications/Example.app",
    "/Library/Caches/com.example.helper",
    "/Users",
    "/Users/alex",
    "/Users/alex/Library/Keychains/login.keychain-db",
    "/Users/alex/.ssh/id_ed25519",
    "/Users/alex/Library/Messages/chat.db",
    "/Users/alex/Library/Mail/V10/MailData/Envelope Index",
    "/Users/alex/Pictures/Photos Library.photoslibrary/database/Photos.sqlite",
    "/Users/alex/Pictures/Photos Library.photoslibrary",
    "/Users/alex/Library/Mobile Documents/com~apple~CloudDocs/Résumé.pages",
    "/Users/alex/Dropbox (Acme)/Plans/b.pdf",
    "/Users/alex/Documents/Résumé.pdf",
    "/Users/alex/Library/Caches/com.example.App/data",
    "/Users/alex/Library/Caches/Keep Me/data",
    "/Users/alex/Projets/Été/plan.txt",
    "/Users/alex/Pictures/Originals/IMG_0001.HEIC",
    "/Users/alex/Library/Containers/com.example.App/Data/Documents/notes.txt",
    "/Users/alex/go/pkg/mod/github.com/x",
    "/Users/sam/Library/Caches/x",
    "/Volumes/Backup",
    "/Volumes/Backup/Ωmega/movie.mov",
]

/// The folders macOS firmlinks from the root into the Data volume (/usr/share/firmlinks).
private let firmlinked = [
    "/Applications", "/Library", "/System/Library/Caches", "/System/Library/Assets", "/System/Library/PreinstalledAssets",
    "/System/Library/AssetsV2", "/System/Library/PreinstalledAssetsV2",
    "/System/Library/CoreServices/CoreTypes.bundle/Contents/Library", "/System/Library/Speech", "/Users", "/Volumes",
    "/cores", "/opt", "/pkg", "/private", "/usr/local", "/usr/libexec/cups", "/usr/share/snmp",
]

/// Another spelling of the same absolute path: different case and Unicode normalization,
/// `.` and `name/..` detours, repeated and trailing slashes, `..` above the root, `/var`, `/tmp`
/// and `/etc` for their folders in `/private`, and the Data volume's path for a firmlinked folder.
private func respell(_ path: String, using random: inout SeededGenerator) -> String {
    var components = path.split(separator: "/").map(String.init)
    if components.count >= 2, components[0] == "private", ["var", "tmp", "etc"].contains(components[1]), Bool.random(using: &random) {
        components.removeFirst()
    } else if firmlinked.contains(where: { path == $0 || path.hasPrefix($0 + "/") }), Bool.random(using: &random) {
        components = ["System", "Volumes", "Data"] + components
    }
    var spelled: [String] = []
    if Bool.random(using: &random) {
        spelled += Array(repeating: "..", count: Int.random(in: 1 ... 3, using: &random))
    }
    for component in components {
        if Int.random(in: 0 ..< 4, using: &random) == 0 { spelled.append(".") }
        if Int.random(in: 0 ..< 4, using: &random) == 0 {
            spelled += [["x", "Library", ".ssh", "Été", "..."].randomElement(using: &random)!, ".."]
        }
        var name = String(component.map { character -> String in
            switch Int.random(in: 0 ..< 3, using: &random) {
            case 0: character.uppercased()
            case 1: character.lowercased()
            default: String(character)
            }
        }.joined())
        name = Bool.random(using: &random) ? name.decomposedStringWithCanonicalMapping : name.precomposedStringWithCanonicalMapping
        spelled.append(name)
    }
    var result = ""
    for component in spelled {
        result += String(repeating: "/", count: Int.random(in: 1 ... 3, using: &random)) + component
    }
    switch Int.random(in: 0 ..< 3, using: &random) {
    case 0: result += "/"
    case 1: result += "/."
    default: break
    }
    return result.isEmpty ? "/" : result
}

@Suite("PathCanonicalizer fuzzing")
struct CanonicalizerFuzzTests {
    @Test("Any spelling of a path gets its comparison key and its verdict", arguments: [1, 2, 3, 4] as [UInt64])
    func respellings(seed: UInt64) {
        var random = SeededGenerator(seed: seed)
        for path in paths {
            let key = PathCanonicalizer.comparisonKey(for: path)
            let verdict = policy.evaluate(path)
            for _ in 0 ..< 250 {
                let spelled = respell(path, using: &random)
                #expect(PathCanonicalizer.comparisonKey(for: spelled) == key, "seed \(seed): \(spelled)")
                #expect(policy.evaluate(spelled) == verdict, "seed \(seed): \(spelled) for \(path)")
            }
        }
    }

    @Test("Canonical paths have no dot segments or empty names, and canonicalizing twice changes nothing")
    func canonicalForm() {
        var random = SeededGenerator(seed: 7)
        // The Data volume's path and the /private aliases come as whole runs, so they also meet
        // each other: /System/Volumes/Data/var, or the Data volume's path twice.
        let names = ["", ".", "..", "...", "a", "A", "é", "e\u{301}", "Library", "var", "tmp", "etc", "private", "System",
                     "Volumes", "Data", "System/Volumes/Data", "SYSTEM//volumes/./Data", " ", ".ssh"]
        for _ in 0 ..< 5_000 {
            let path = "/" + (0 ..< Int.random(in: 0 ... 8, using: &random))
                .map { _ in names.randomElement(using: &random)! }
                .joined(separator: "/")
            guard let canonical = PathCanonicalizer.canonicalize(path), let key = PathCanonicalizer.comparisonKey(for: path) else {
                Issue.record("\(path) is absolute but has no canonical form")
                continue
            }
            let components = canonical.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            #expect(canonical.hasPrefix("/"))
            #expect(canonical == "/" || !components.contains { $0.isEmpty || $0 == "." || $0 == ".." }, "\(path) → \(canonical)")
            #expect(PathCanonicalizer.canonicalize(canonical) == canonical, "\(path) → \(canonical)")
            #expect(PathCanonicalizer.comparisonKey(for: key) == key, "\(path) → \(key)")
        }
    }

    @Test("A name that only starts like a protected one isn't inside it")
    func prefixes() {
        var random = SeededGenerator(seed: 11)
        let suffixes = ["x", "2", " ", "-old", ".bak", "~", "s", "\u{301}", "\u{200C}", "e\u{301}"]
        for base in ["/System", "/Users/alex/.ssh", "/Users/alex/Library/Keychains", "/Users/alex/Library/Mail",
                     "/Users/alex/Library/Mobile Documents", "/Users/alex/Library/Caches/Keep Me", "/Users/alex"] {
            let baseKey = PathCanonicalizer.comparisonKey(for: base)!
            for _ in 0 ..< 200 {
                let suffix = (0 ..< Int.random(in: 1 ... 3, using: &random)).map { _ in suffixes.randomElement(using: &random)! }.joined()
                let path = base + suffix + "/item"
                let key = PathCanonicalizer.comparisonKey(for: path)!
                // A combining mark after the last letter makes a different name, not the same one.
                #expect(!SafetyPolicy.isSameOrInside(key, baseKey), "\(path) counted as inside \(base)")
            }
        }
        #expect(policy.evaluate("/Users/alexander/Library/Caches/x") == .denied(.otherUserData))
        // Beside the system tree /Library/Apple, not in it. (A folder of the root's own, such as
        // /Systemic, is macOS's whatever its name.)
        #expect(policy.evaluate("/Library/Applex/x") == .allowed)
        #expect(policy.evaluate("/Systemic/x") == .denied(.systemLocation))
    }

    @Test("Firmlinked folders and their Data-volume paths are one location")
    func firmlinks() throws {
        for folder in firmlinked {
            let item = folder + "/raker-item"
            #expect(PathCanonicalizer.comparisonKey(for: "/System/Volumes/Data" + item) == PathCanonicalizer.comparisonKey(for: item))
            #expect(policy.evaluate("/system/volumes/DATA" + item) == policy.evaluate(item), "\(item)")
        }
        // Found by the fuzzing above: the Data volume's path was taken off, but /var, /tmp or /etc
        // after it stayed as they were, so the result canonicalized to something else again.
        #expect(PathCanonicalizer.canonicalize("/System/Volumes/Data/tmp/x") == "/private/tmp/x")
        #expect(PathCanonicalizer.canonicalize("/System/Volumes/Data/System/Volumes/Data/Users/alex") == "/Users/alex")
        #expect(policy.evaluate("/System/Volumes/Data/var/db/receipts/x.plist") == .denied(.systemLocation))
        // On this Mac's disk: the temporary folder, reached through the Data volume, is the same folder.
        let temporary = try #require(PathCanonicalizer.canonicalize(realPath(NSTemporaryDirectory())))
        var direct = stat(), throughData = stat()
        #expect(lstat(temporary, &direct) == 0 && lstat("/System/Volumes/Data" + temporary, &throughData) == 0)
        #expect(direct.st_dev == throughData.st_dev && direct.st_ino == throughData.st_ino)
        #expect(PathCanonicalizer.comparisonKey(for: "/System/Volumes/Data" + temporary) == PathCanonicalizer.comparisonKey(for: temporary))
    }

    @Test("Whenever the disk finds one item under two spellings, their comparison keys are equal")
    func agreesWithTheDisk() throws {
        let folder = realPath(NSTemporaryDirectory()) + "/raker-fuzz-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        // Letters whose case or composition varies: accented Latin, ß and ẞ, the Kelvin and
        // Ångström signs, Greek sigmas and the ohm sign, Turkish i's, a long s, a ligature, a
        // titlecase digraph, Cherokee, Georgian, Hangul and its jamo, circled letters, Roman
        // numerals, combining marks in either order, and invisible joiners.
        let alphabet = ["a", "Z", "é", "E\u{301}", "ß", "ẞ", "\u{212A}", "\u{212B}", "Å", "Σ", "σ", "ς", "\u{2126}", "Ω",
                        "İ", "ı", "i", "ſ", "ﬁ", "ǅ", "ǰ", "Ꭰ", "ꭰ", "Ა", "ა", "한", "\u{1112}\u{1161}\u{11AB}", "Ⓐ", "ⓐ",
                        "Ⅷ", "ⅷ", "e\u{301}\u{327}", "e\u{327}\u{301}", "\u{200C}", "\u{200D}", "\u{FEFF}", "ǈ", "Ǳ", "1", "-"]
        var random = SeededGenerator(seed: 13)
        var sameItem = 0
        for index in 0 ..< 400 {
            let name = (0 ..< Int.random(in: 1 ... 5, using: &random)).map { _ in alphabet.randomElement(using: &random)! }.joined()
            let directory = folder + "/\(index)"
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
            let original = directory + "/" + name
            guard FileManager.default.createFile(atPath: original, contents: Data([1])) else { continue }
            var created = stat()
            guard lstat(original, &created) == 0 else { continue }
            let variants = [
                name.uppercased(), name.lowercased(), name.capitalized,
                name.precomposedStringWithCanonicalMapping, name.decomposedStringWithCanonicalMapping,
                name.precomposedStringWithCompatibilityMapping, name.decomposedStringWithCompatibilityMapping,
                name.folding(options: [.caseInsensitive], locale: nil), name.folding(options: [.diacriticInsensitive], locale: nil),
                "\u{200C}" + name, name + "\u{FEFF}", name.replacingOccurrences(of: "\u{200D}", with: ""),
                name.map { Bool.random(using: &random) ? $0.uppercased() : $0.lowercased() }.joined(),
            ]
            for variant in variants where variant.utf8.elementsEqual(name.utf8) == false {
                var found = stat()
                guard lstat(directory + "/" + variant, &found) == 0, found.st_dev == created.st_dev,
                      found.st_ino == created.st_ino else { continue }
                sameItem += 1
                #expect(PathCanonicalizer.comparisonKey(for: directory + "/" + variant) == PathCanonicalizer.comparisonKey(for: original),
                        "the disk reads \(variant.unicodeScalars.map { String($0.value, radix: 16) }) as \(name.unicodeScalars.map { String($0.value, radix: 16) })")
            }
        }
        // On a case-sensitive volume nothing matches, and there's nothing to compare.
        if pathconf(folder, _PC_CASE_SENSITIVE) == 0 {
            #expect(sameItem > 100, "only \(sameItem) spellings found the same item")
        }
    }
}

/// `path` with symlinks resolved, such as /var/folders/… → /private/var/folders/….
private func realPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    var result = String(cString: resolved)
    while result.count > 1, result.hasSuffix("/") { result.removeLast() }
    return result
}
