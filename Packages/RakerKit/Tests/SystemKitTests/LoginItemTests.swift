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

    @Test("The test runner isn't an app, so it never registers itself")
    func needsApp() {
        #expect(throws: LoginItemError.needsApp) { try LoginItem().setEnabled(true) }
    }
}
