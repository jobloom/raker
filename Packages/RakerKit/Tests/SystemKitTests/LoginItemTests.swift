import AppKit
import Testing
@testable import SystemKit

@Suite("Opening Raker at login")
@MainActor
struct LoginItemTests {
    private static func openApplication(property: OSType?) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(
            eventClass: kCoreEventClass, eventID: kAEOpenApplication, targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        if let property { event.setParam(NSAppleEventDescriptor(enumCode: property), forKeyword: keyAEPropData) }
        return event
    }

    @Test("Only an open-application event marked as a login item counts as opened at login")
    func launchedAtLogin() {
        #expect(LoginItem.launchedAtLogin(Self.openApplication(property: keyAELaunchedAsLogInItem)))
        #expect(!LoginItem.launchedAtLogin(Self.openApplication(property: nil)))
        #expect(!LoginItem.launchedAtLogin(Self.openApplication(property: keyAELaunchedAsServiceItem)))
        #expect(!LoginItem.launchedAtLogin(nil))
        let reopen = NSAppleEventDescriptor(
            eventClass: kCoreEventClass, eventID: kAEReopenApplication, targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        reopen.setParam(NSAppleEventDescriptor(enumCode: keyAELaunchedAsLogInItem), forKeyword: keyAEPropData)
        #expect(!LoginItem.launchedAtLogin(reopen))
    }

    /// Checked without calling `setEnabled` or `state`, so this test can never register anything.
    @Test("Only Raker.app opens at login; the command line and the test runner never ask macOS")
    func onlyAppsOpenAtLogin() {
        #expect(LoginItem.canOpenAtLogin(URL(fileURLWithPath: "/Applications/Raker.app")))
        #expect(LoginItem.canOpenAtLogin(URL(fileURLWithPath: "/Users/someone/raker/build/Raker.app")))
        #expect(!LoginItem.canOpenAtLogin(URL(fileURLWithPath: "/Users/someone/raker/Packages/RakerKit/.build/debug")))
        #expect(!LoginItem.canOpenAtLogin(URL(fileURLWithPath: "/Library/Developer/CommandLineTools/usr/bin")))
        #expect(!LoginItem.canOpenAtLogin(Bundle.main.bundleURL))
        #expect(LoginItemError.needsApp.errorDescription?.contains("Raker.app") == true)
    }
}
