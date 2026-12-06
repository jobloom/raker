import AppKit
import UniformTypeIdentifiers

/// Icons for the processes the Monitor lists: the app's own icon, or the generic one for a
/// program that isn't an app. Each process is looked up once and forgotten when it leaves
/// the list, so a reused process ID gets its own icon.
@MainActor
final class ProcessIcons {
    private let lookup: @MainActor (pid_t) -> NSImage?
    private let fallback: NSImage
    private var icons: [pid_t: NSImage] = [:]

    init(lookup: @escaping @MainActor (pid_t) -> NSImage? = { NSRunningApplication(processIdentifier: $0)?.icon },
         fallback: NSImage = NSWorkspace.shared.icon(for: .unixExecutable)) {
        self.lookup = lookup
        self.fallback = fallback
    }

    func icon(for pid: pid_t) -> NSImage {
        if let icon = icons[pid] { return icon }
        let icon = lookup(pid) ?? fallback
        icons[pid] = icon
        return icon
    }

    /// Forgets the processes that are no longer listed.
    func keep(only pids: some Sequence<pid_t>) {
        let listed = Set(pids)
        icons = icons.filter { listed.contains($0.key) }
    }
}
