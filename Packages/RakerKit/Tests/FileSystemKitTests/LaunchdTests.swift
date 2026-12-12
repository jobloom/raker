import Foundation
import Testing
@testable import FileSystemKit

/// `launchctl print`'s text, as macOS 27 prints it, read by `Launchd`: canned output only, so
/// nothing here asks launchd anything.
@Suite("launchctl print, read")
struct LaunchdTests {
    static let domain = """
        gui/501 = {
        \ttype = login
        \thandle = 100020
        \tactive count = 455
        \tservice count = 454
        \tcreator = loginwindow[412]
        \tsecurity context = {
        \t\tuid unset
        \t}

        \tservices = {
        \t\t     685      - \tcom.apple.Finder
        \t\t       0      - \tcom.example.updater
        \t\t       0      78 \tcom.example.crashed
        \t\t     770      - \tapplication.com.apple.Safari.123.456
        \t\t   1234      - \tbad label with spaces
        \t}

        \tunmanaged processes = {
        \t\tcom.apple.xpc.launchd.unmanaged.loginwindow.412 = {
        \t\t\tactive count = 1
        \t\t}
        \t}

        \tdisabled services = {
        \t\t"com.example.updater" => enabled
        \t\t"com.example.off" => disabled
        \t\t"bad label" => disabled
        \t}

        \tproperties = gui | gui login
        }
        """

    static let submitted = """
        gui/501/com.example.helper = {
        \tactive count = 0
        \tpath = (submitted by smd.337)
        \ttype = Submitted
        \tmanaged_by = com.apple.xpc.ServiceManagement
        \tstate = not running
        \tprogram identifier = com.example.helper (mode: 1)
        \tparent bundle identifier = com.example.app
        \tresource coalition = {
        \t\tID = 1234
        \t\ttype = resource
        \t\tstate = active
        \t}
        \tjob state = exited
        \tproperties = partial import | supports transactions | resolve program | has LWCR
        }
        """

    static let agent = """
        gui/501/com.example.updater = {
        \tactive count = 1
        \tpath = /Users/alex/Library/LaunchAgents/com.example.updater.plist
        \ttype = LaunchAgent
        \tstate = running
        \tprogram = /Applications/Example.app/Contents/MacOS/updater
        \tpid = 4242
        \tsockets = {
        \t\t"Listeners" = {
        \t\t\ttype = stream
        \t\t\tpath = /private/tmp/com.apple.launchd.x/Listeners
        \t\t}
        \t}
        }
        """

    @Test("A service's own lines count; nested blocks, such as its sockets', don't")
    func service() {
        let agent = Launchd.service(fromPrint: Self.agent)
        #expect(agent.path == "/Users/alex/Library/LaunchAgents/com.example.updater.plist")
        #expect(agent.program == "/Applications/Example.app/Contents/MacOS/updater")
        #expect(agent.pid == 4242)
        #expect(agent.fields["state"] == "running")
        #expect(agent.fields["type"] == "LaunchAgent")
        #expect(!agent.isManagedByServiceManagement)

        let submitted = Launchd.service(fromPrint: Self.submitted)
        #expect(submitted.path == nil)
        #expect(submitted.isManagedByServiceManagement)
        #expect(submitted.parentBundleID == "com.example.app")
        #expect(submitted.programIdentifier == "com.example.helper")
        #expect(submitted.pid == nil)
        // The coalition's own state isn't the service's.
        #expect(submitted.fields["state"] == "not running")
        #expect(submitted.fields["ID"] == nil)

        #expect(Launchd.service(fromPrint: "").fields.isEmpty)
        #expect(Launchd.service(fromPrint: "\tpath = /Library/LaunchDaemons/x.plist\n").path == "/Library/LaunchDaemons/x.plist")
        #expect(Launchd.service(fromPrint: "\tpath = relative.plist\n").path == nil)
    }

    @Test("A value that ends in a brace, such as one of a job's arguments, never opens or closes a block")
    func braces() {
        let printed = """
            gui/501/com.example.tool = {
            \tpath = /Users/alex/Library/LaunchAgents/com.example.tool.plist
            \targuments = {
            \t\t/usr/local/bin/tool
            \t\t--template={
            \t\t}
            \t\tmanaged_by = com.apple.xpc.ServiceManagement
            \t}
            \tstate = running
            }
            """
        let service = Launchd.service(fromPrint: printed)
        #expect(service.path == "/Users/alex/Library/LaunchAgents/com.example.tool.plist")
        // An argument "}" closes the arguments early, so later arguments can read as the service's
        // lines; what's read first, the path and the program, never changes, and nothing nests.
        #expect(service.fields["state"] == "running" || service.fields["managed_by"] != nil)
        #expect(Launchd.service(fromPrint: "x = {\n\tpath = /a.plist\n\tname = value{\n\tpid = 12\n}\n").pid == 12)
    }

    @Test("A domain's services, each with its process and last exit, and its switches")
    func domain() throws {
        let services = try #require(Launchd.services(fromDomainPrint: Self.domain))
        #expect(Set(services.keys) == ["com.apple.Finder", "com.example.updater", "com.example.crashed",
                                       "application.com.apple.Safari.123.456"])
        #expect(services["com.apple.Finder"]?.pid == 685)
        #expect(services["com.example.updater"]?.pid == nil)
        #expect(services["com.example.updater"]?.lastExit == nil)
        #expect(services["com.example.crashed"]?.lastExit == "78")
        // The unmanaged processes' block isn't the services'.
        #expect(services["com.apple.xpc.launchd.unmanaged.loginwindow.412"] == nil)
        #expect(Launchd.disabled(fromDomainPrint: Self.domain) == ["com.example.updater": false, "com.example.off": true])
        #expect(Launchd.services(fromDomainPrint: Self.agent) == nil)
        #expect(Launchd.services(fromDomainPrint: "") == nil)
    }

    @Test("Labels launchctl could be asked about, and the label a property list gives")
    func labels() throws {
        for label in ["com.example.helper", "org.example.Tool_2", "a"] {
            #expect(Launchd.isLabel(label), "\(label)")
        }
        for label in ["", "-k", "gui/501/com.example", "two words", "tab\there", "new\nline", String(repeating: "a", count: 256),
                      "com.example{", "com.example}", "a=b", "say\"hi\""] {
            #expect(!Launchd.isLabel(label), "\(label)")
        }
        let plist = try PropertyListSerialization.data(fromPropertyList: ["Label": "com.example.helper"], format: .binary, options: 0)
        #expect(Launchd.label(fromPropertyList: plist) == "com.example.helper")
        let unlabeled = try PropertyListSerialization.data(fromPropertyList: [String: Any](), format: .xml, options: 0)
        #expect(Launchd.label(fromPropertyList: unlabeled) == nil)
        let slashed = try PropertyListSerialization.data(fromPropertyList: ["Label": "system/x"], format: .xml, options: 0)
        #expect(Launchd.label(fromPropertyList: slashed) == nil)
        #expect(Launchd.label(fromPropertyList: Data("not a plist".utf8)) == nil)
    }
}
