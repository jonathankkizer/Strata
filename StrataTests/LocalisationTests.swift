import Foundation
import Testing

@Suite("Localisation")
struct LocalisationTests {

    private static func catalog() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Strata/Resources/Localizable.xcstrings")
        let data = try Data(contentsOf: url)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("The String Catalog parses and is written in English")
    func catalogParses() throws {
        let catalog = try Self.catalog()
        #expect(catalog["sourceLanguage"] as? String == "en")
        let strings = try #require(catalog["strings"] as? [String: Any])
        #expect(!strings.isEmpty)
    }

    @Test("Strings from the menus, alerts, errors and settings are in it")
    func representativeKeys() throws {
        let strings = try #require(try Self.catalog()["strings"] as? [String: Any])
        for key in [
            "Quit Strata?",
            "Download To…",
            "Delete \u{201C}%@\u{201D}?",
            "Relaunch when your transfers finish?",
            "Check for updates automatically",
            "No Account Connected",
        ] {
            #expect(strings[key] != nil, "missing \(key)")
        }
    }
}
