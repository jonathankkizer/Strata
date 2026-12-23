import Foundation
import Testing
import AppKit
@testable import Strata

/// Preferences for one test, thrown away with it.
///
/// The suite is named by a path, which keeps its file in the temporary folder. A plain name
/// would put it in ~/Library/Preferences, where `removePersistentDomain` empties the file but
/// leaves it behind: one more for every test of every run.
func withScratchDefaults<Result>(_ body: (UserDefaults) throws -> Result) throws -> Result {
    let folder = FileManager.default.temporaryDirectory.appending(path: "strata-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let name = folder.appending(path: "defaults").path
    let defaults = try #require(UserDefaults(suiteName: name))
    defer {
        // Written out before the folder goes, so that nothing is left to be written after it.
        defaults.removePersistentDomain(forName: name)
        defaults.synchronize()
    }
    return try body(defaults)
}

@Suite("Scratch preferences")
struct ScratchDefaultsTests {

    @Test("A test's preferences work, and leave nothing behind")
    func leavesNothing() throws {
        var folder: URL?
        try withScratchDefaults { defaults in
            defaults.set(3, forKey: "count")
            defaults.synchronize()
            #expect(defaults.integer(forKey: "count") == 3)
            let temporary = try FileManager.default.contentsOfDirectory(at: .temporaryDirectory, includingPropertiesForKeys: nil)
            folder = temporary.first {
                (NSDictionary(contentsOf: $0.appending(path: "defaults.plist"))?["count"] as? Int) == 3
            }
        }
        #expect(!FileManager.default.fileExists(atPath: try #require(folder).path))
    }

    @Test("The app's own preferences under test are kept in the temporary folder")
    func appDefaults() throws {
        #expect(UserDefaults.strata !== UserDefaults.standard)
        UserDefaults.strata.set(true, forKey: "ScratchDefaultsTests")
        UserDefaults.strata.synchronize()
        let file = URL.temporaryDirectory.appending(path: "com.kizersolutions.strata.unit-tests.plist")
        let stored = try #require(NSDictionary(contentsOf: file))
        #expect(stored["ScratchDefaultsTests"] as? Bool == true)
    }

    @Test("A test's windows don't save their layout over the real one")
    @MainActor
    func layout() throws {
        let controller = BrowserWindowController(isPrimary: true)
        defer { controller.close() }
        let window = try #require(controller.window)
        #expect(window.frameAutosaveName.isEmpty)
        #expect(window.toolbar?.autosavesConfiguration == false)
        #expect((controller.browser.splitView.autosaveName ?? "").isEmpty)
        let list = controller.browser.content.list
        list.loadViewIfNeeded()
        var views = [list.view], tables: [NSTableView] = []
        while let view = views.popLast() {
            views += view.subviews
            if let table = view as? NSTableView { tables.append(table) }
        }
        #expect(!tables.isEmpty)
        #expect(tables.allSatisfy { !$0.autosaveTableColumns })
    }
}
