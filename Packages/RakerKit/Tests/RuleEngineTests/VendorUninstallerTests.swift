import Foundation
import Testing
@testable import RuleEngine

@Suite("Vendor uninstallers")
struct VendorUninstallerTests {
    @Test("The baseline pack knows Docker Desktop's, Creative Cloud's and Zoom's own uninstallers")
    func baseline() throws {
        let pack = try RulePackLoader.baseline()
        let docker = try #require(pack.vendorUninstaller(forBundleID: "COM.DOCKER.DOCKER"))
        #expect(docker.app == "Docker Desktop")
        #expect(docker.instructions.contains("Troubleshoot"))
        #expect(pack.vendorUninstaller(forBundleID: "com.adobe.acc.AdobeCreativeCloud")?.path
            == "/Applications/Utilities/Adobe Creative Cloud/Utils/Creative Cloud Uninstaller.app")
        #expect(pack.vendorUninstaller(forBundleID: "us.zoom.xos")?.app == "Zoom")
        #expect(pack.vendorUninstaller(forBundleID: "com.example.Notes") == nil)
        // Every entry says what to do, and names its app by bundle ID.
        #expect(pack.vendorUninstallers.allSatisfy { !$0.instructions.isEmpty && !$0.bundleIDs.isEmpty })
        #expect(Set(pack.vendorUninstallers.map(\.id)).count == pack.vendorUninstallers.count)
    }

    @Test("A pack without them still reads")
    func absent() throws {
        let json = #"{"schema": 1, "version": "test", "rules": []}"#
        let pack = try JSONDecoder().decode(RulePack.self, from: Data(json.utf8))
        #expect(pack.vendorUninstallers.isEmpty)
    }
}
