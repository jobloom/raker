import Foundation

/// What `launchctl print` says about launchd's domains and the services in them, read from its
/// text. Raker only ever asks launchctl to print, except where a person stops a job they chose
/// (`launchctl bootout`), and then only a job launchd loaded from the property list they saw.
///
/// `launchctl print <domain>/<label>` prints a block of `key = value` lines, one tab in, with nested
/// blocks deeper in; only the block's own lines count, so a socket's `path` is never taken for the
/// service's. `launchctl print <domain>` lists the domain's services as `pid  status  label` lines
/// inside its `services = {` block, and the switches people and apps turned in its
/// `disabled services = {` block.
public enum Launchd {
    /// launchctl, by its absolute path.
    public static let launchctl = "/bin/launchctl"

    /// A service, as `launchctl print <domain>/<label>` describes it.
    public struct Service: Sendable, Hashable {
        /// The block's own `key = value` lines.
        public var fields: [String: String]

        public init(fields: [String: String]) {
            self.fields = fields
        }

        /// The property list launchd loaded it from; nil when it doesn't say, or says something that
        /// isn't an absolute path, as for a service an app submitted (`(submitted by smd.337)`).
        public var path: String? {
            fields["path"].flatMap { $0.hasPrefix("/") ? $0 : nil }
        }

        /// What it runs, when launchctl says.
        public var program: String? {
            fields["program"].flatMap { $0.hasPrefix("/") ? $0 : nil }
        }

        /// Whether an app registered it with ServiceManagement (`SMAppService`, or an older login
        /// item), so System Settings › General › Login Items is where it's turned on or off.
        public var isManagedByServiceManagement: Bool {
            fields["managed_by"] == "com.apple.xpc.ServiceManagement" || fields["path"]?.hasPrefix("(submitted by smd") == true
        }

        /// The app that registered it, as launchd knows it.
        public var parentBundleID: String? { fields["parent bundle identifier"] }

        /// The program an app registered, as its bundle identifier.
        public var programIdentifier: String? {
            fields["program identifier"].map { value in
                // "com.docker.helper (mode: 1)"
                value.split(separator: " ").first.map(String.init) ?? value
            }
        }

        /// The process running it now, when one is.
        public var pid: Int32? { fields["pid"].flatMap { Int32($0) }.flatMap { $0 > 0 ? $0 : nil } }
    }

    /// The service's own lines from `launchctl print <domain>/<label>`, without its nested blocks.
    /// Text without the block around it counts as its lines. Empty fields when launchctl printed
    /// nothing about it.
    public static func service(fromPrint text: String) -> Service {
        var fields: [String: String] = [:]
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let opens = lines.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { isOpener($0.trimmingCharacters(in: .whitespaces)) } ?? false
        var depth = opens ? 0 : 1
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if isOpener(trimmed) {
                depth += 1
                continue
            }
            if trimmed == "}" {
                depth -= 1
                continue
            }
            // Only the outer block's own lines: one level in.
            guard depth == 1, let separator = trimmed.range(of: " = ") else { continue }
            let key = String(trimmed[..<separator.lowerBound])
            let value = String(trimmed[separator.upperBound...])
            if fields[key] == nil { fields[key] = value }
        }
        return Service(fields: fields)
    }

    /// A service a domain lists: the process running it, if one is, and how it last exited.
    public struct Listed: Sendable, Hashable {
        public var label: String
        /// The running process; nil when none is.
        public var pid: Int32?
        /// How it last exited, as launchctl prints it; nil when it hasn't.
        public var lastExit: String?

        public init(label: String, pid: Int32?, lastExit: String?) {
            self.label = label
            self.pid = pid
            self.lastExit = lastExit
        }
    }

    /// The services `launchctl print <domain>` lists, by label; nil when the text has no services
    /// block, so it isn't a domain's print.
    public static func services(fromDomainPrint text: String) -> [String: Listed]? {
        guard let lines = block(named: "services", in: text) else { return nil }
        var services: [String: Listed] = [:]
        for line in lines {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 3, let pid = Int32(parts[0]) else { continue }
            let label = parts[2...].joined(separator: " ")
            guard isLabel(label) else { continue }
            services[label] = Listed(label: label, pid: pid > 0 ? pid : nil, lastExit: parts[1] == "-" ? nil : parts[1])
        }
        return services
    }

    /// The labels a domain's `disabled services` block lists, each with whether it's disabled.
    public static func disabled(fromDomainPrint text: String) -> [String: Bool] {
        var switches: [String: Bool] = [:]
        for line in block(named: "disabled services", in: text) ?? [] {
            // "com.example.agent" => disabled
            guard line.hasPrefix("\""), let close = line.dropFirst().firstIndex(of: "\"") else { continue }
            let label = String(line[line.index(after: line.startIndex) ..< close])
            let state = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
            guard isLabel(label) else { continue }
            if state.hasSuffix("disabled") { switches[label] = true } else if state.hasSuffix("enabled") { switches[label] = false }
        }
        return switches
    }

    /// The trimmed lines directly inside the outer block's `<name> = {` block.
    private static func block(named name: String, in text: String) -> [String]? {
        var depth = 0
        var inside = false
        var lines: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if isOpener(trimmed) {
                if depth == 1, trimmed == "\(name) = {" { inside = true }
                depth += 1
                continue
            }
            if trimmed == "}" {
                depth -= 1
                if inside, depth == 1 { return lines }
                continue
            }
            if inside, depth == 2, !trimmed.isEmpty { lines.append(trimmed) }
        }
        return inside ? lines : nil
    }

    /// A line that opens a block: `<key> = {`. Only such lines nest, so a value that merely ends in
    /// a brace, such as one of a job's arguments, never does.
    static func isOpener(_ trimmed: String) -> Bool {
        trimmed.hasSuffix(" = {")
    }

    /// A label launchctl can be asked about as one service: no slash, which would name another
    /// domain or service, no space or control character, none of the braces, quotes and equals signs
    /// launchctl's own output is made of, not starting with a hyphen, not too long.
    public static func isLabel(_ label: String) -> Bool {
        !label.isEmpty && label.utf8.count <= 255 && !label.hasPrefix("-")
            && !label.contains {
                $0 == "/" || $0 == "{" || $0 == "}" || $0 == "=" || $0 == "\"" || $0.isWhitespace
                    || ($0.asciiValue.map { $0 < 0x20 || $0 == 0x7F } ?? false)
            }
    }

    /// Whether launchd's record of where it loaded a job from names this property list: the same
    /// path, exactly as written but for Unicode normalization. Case counts: on a case-sensitive volume
    /// two names that differ only in case are two files, and launchd records the name as it found it
    /// in the folder, as listings do. Any doubt means it's not the same, and nothing is stopped.
    public static func isSameJobFile(_ loaded: String, _ plist: String) -> Bool {
        loaded.precomposedStringWithCanonicalMapping == plist.precomposedStringWithCanonicalMapping
    }

    /// The label a launchd property list gives, read from its bytes; nil when it isn't a property
    /// list with a label launchctl could be asked about.
    public static func label(fromPropertyList data: Data) -> String? {
        guard let job = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let label = job["Label"] as? String, isLabel(label)
        else { return nil }
        return label
    }
}
