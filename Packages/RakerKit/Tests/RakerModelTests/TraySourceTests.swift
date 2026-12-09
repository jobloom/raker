import Foundation
import RakerModel
import Testing

@Suite("Tray sources and evidence added later")
struct TraySourceTests {
    @Test("Sources keep the names the Tray is stored under, and any name reads back")
    func sourceNames() throws {
        let sources: [TrayItem.Source] = [.cleanup, .downloads, .largeAndOld, .duplicates, .largest, .apps, .leftovers]
        #expect(sources.map(\.rawValue) == ["cleanup", "downloads", "largeAndOld", "duplicates", "largest", "apps", "leftovers"])
        let encoded = try JSONEncoder().encode([TrayItem.Source.cleanup, .largeAndOld])
        #expect(String(decoding: encoded, as: UTF8.self) == #"["cleanup","largeAndOld"]"#)

        // A source a sidebar area adds later, such as a Trash list, reads back by its name.
        let decoded = try JSONDecoder().decode([TrayItem.Source].self, from: Data(#"["downloads","trash"]"#.utf8))
        #expect(decoded == [.downloads, TrayItem.Source("trash")])
        #expect(TrayItem.Source(rawValue: "apps") == .apps)
        #expect(TrayItem.Source(rawValue: "") == nil)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode([TrayItem.Source].self, from: Data(#"[""]"#.utf8))
        }
    }

    @Test("Evidence of a kind added later round-trips, and evidence stored before it reads as it did")
    func customEvidence() throws {
        let evidence: [Evidence] = [.rule(id: "apps.caches"), .custom(kind: "homebrew.cask", values: ["slack", "zap"])]
        #expect(try JSONDecoder().decode([Evidence].self, from: JSONEncoder().encode(evidence)) == evidence)

        let stored = Data(#"[{"rule":{"id":"apps.caches"}},{"appInstalled":{"name":"Slack"}}]"#.utf8)
        #expect(try JSONDecoder().decode([Evidence].self, from: stored) == [.rule(id: "apps.caches"), .appInstalled(name: "Slack")])
    }
}
