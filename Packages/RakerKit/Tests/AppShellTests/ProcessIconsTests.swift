import AppKit
import Testing
@testable import AppShell

@Suite("Process icons")
@MainActor
struct ProcessIconsTests {
    @Test("An app's own icon, the generic one for other programs, each looked up once")
    func lookupAndFallback() {
        let appIcon = NSImage(size: NSSize(width: 16, height: 16))
        let generic = NSImage(size: NSSize(width: 16, height: 16))
        var lookups: [pid_t] = []
        let icons = ProcessIcons(lookup: { pid in
            lookups.append(pid)
            return pid == 42 ? appIcon : nil
        }, fallback: generic)
        #expect(icons.icon(for: 42) === appIcon)
        #expect(icons.icon(for: 7) === generic)
        #expect(icons.icon(for: 42) === appIcon)
        #expect(icons.icon(for: 7) === generic)
        #expect(lookups == [42, 7])
    }

    @Test("A process that leaves the list is looked up again if it comes back")
    func forgetsUnlisted() {
        var lookups: [pid_t] = []
        let icons = ProcessIcons(lookup: { pid in
            lookups.append(pid)
            return nil
        }, fallback: NSImage(size: NSSize(width: 16, height: 16)))
        _ = icons.icon(for: 1)
        _ = icons.icon(for: 2)
        icons.keep(only: [2])
        _ = icons.icon(for: 1)
        _ = icons.icon(for: 2)
        #expect(lookups == [1, 2, 1])
    }

    @Test("The real lookup always gives an icon")
    func realLookup() {
        #expect(ProcessIcons().icon(for: getpid()).size.width > 0)
        // Process ID 0 is the kernel, never an app, so it gets the generic icon.
        #expect(ProcessIcons().icon(for: 0).size.width > 0)
    }
}
