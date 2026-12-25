import AppKit
import Sparkle
import Testing
@testable import Strata

@MainActor
@Suite("Updates")
struct UpdateTests {

    // MARK: - What's said

    @Test("What's New is offered once a newer version is running, unless its notes were just shown")
    func afterUpdating() {
        func notice(_ version: String, last: String?, shown: String? = nil) -> UpdateNotice? {
            .onLaunch(version: version, lastVersion: last, notesShownFor: shown)
        }
        #expect(notice("0.10.0", last: "0.9.0") == .updated(version: "0.10.0"))
        #expect(notice("0.7.0", last: "0.7.0") == nil)
        #expect(notice("0.7.0", last: nil) == nil)
        #expect(notice("0.7.0", last: "0.8.0") == nil)
        #expect(notice("0.7.0", last: "0.6.1", shown: "0.7.0") == nil)
        #expect(notice("0.8.0", last: "0.7.0", shown: "0.7.0") == .updated(version: "0.8.0"))
    }

    @Test("A browser window shows the notice in its title bar, and takes it away again")
    func button() throws {
        let controller = BrowserWindowController(isPrimary: false)
        let window = try #require(controller.window)
        defer { window.close() }
        #expect(window.titlebarAccessoryViewControllers.isEmpty)
        controller.show(.available(version: "9.0"))
        window.layoutIfNeeded()
        let height = controller.updateButton.superview?.frame.height
        controller.show(.waitingForTransfers(version: "9.0"))
        #expect(controller.updateButton.superview?.frame.height == height)
        #expect(window.titlebarAccessoryViewControllers.count == 1)
        #expect(controller.updateButton.title == "Update Waiting")
        #expect(controller.updateButton.toolTip?.contains("9.0") == true)
        controller.show(nil)
        #expect(window.titlebarAccessoryViewControllers.isEmpty)
    }

    // MARK: - Relaunching

    /// Stands in for the queue, and for whoever's asked about it.
    @MainActor final class Transfers {
        var running = true, failed = false, waits = true, asked = 0, relaunched = 0
        lazy var updates: UpdateCoordinator = {
            let updates = UpdateCoordinator(hasTransfers: { self.running }, hasFailedTransfers: { self.failed })
            updates.askAboutTransfers = { self.asked += 1; return self.waits }
            return updates
        }()
        func postpone() async -> Bool {
            let held = updates.postpone(relaunch: { self.relaunched += 1 }, version: "9.0")
            for _ in 0..<20 { await Task.yield() }
            return held
        }
    }

    @Test("With nothing being transferred, relaunching isn't held up")
    func idle() async {
        let transfers = Transfers()
        transfers.running = false
        #expect(await !transfers.postpone())
        #expect(transfers.asked == 0 && transfers.updates.notice == nil)
    }

    @Test("Waiting relaunches once, when the transfers finish")
    func waits() async {
        let transfers = Transfers()
        #expect(await transfers.postpone())
        #expect(transfers.updates.notice == .waitingForTransfers(version: "9.0"))
        transfers.updates.relaunchIfReady()
        #expect(transfers.relaunched == 0)
        transfers.running = false
        transfers.updates.relaunchIfReady()
        transfers.updates.relaunchIfReady()
        #expect(transfers.relaunched == 1)
        // Anything started since is asked about as usual when quitting.
        #expect(!transfers.updates.isRelaunchingAnyway)
    }

    @Test("Relaunch Now doesn't wait, and quitting doesn't ask again")
    func relaunchNow() async {
        let transfers = Transfers()
        transfers.waits = false
        #expect(await transfers.postpone())
        #expect(transfers.relaunched == 1 && transfers.updates.isRelaunchingAnyway)
    }

    @Test("Failed transfers keep Strata open, so they can be retried, until it's asked for")
    func failures() async {
        let transfers = Transfers()
        #expect(await transfers.postpone())
        transfers.running = false
        transfers.failed = true
        transfers.updates.relaunchIfReady()
        #expect(transfers.relaunched == 0 && transfers.updates.notice == .ready(version: "9.0"))
        #expect(transfers.updates.canCheck)
        transfers.updates.openNotice()
        #expect(transfers.relaunched == 1 && transfers.asked == 1)
    }

    // MARK: - Settings

    @Test("Having said no to update checks still counts; having said yes is asked again, about installing")
    func oldSettings() throws {
        for (allowed, expected) in [(false, false as Bool?), (true, nil)] {
            try withScratchDefaults { defaults in
                defaults.set(true, forKey: "Updates.consentPromptShown")
                defaults.set(allowed, forKey: "Updates.autoCheckEnabled")
                UpdateCoordinator.moveOldSettings(in: defaults)
                #expect(defaults.object(forKey: "SUEnableAutomaticChecks") as? Bool == expected)
                #expect(defaults.object(forKey: "Updates.consentPromptShown") == nil)
            }
        }
        try withScratchDefaults { defaults in
            UpdateCoordinator.moveOldSettings(in: defaults)
            #expect(defaults.object(forKey: "SUEnableAutomaticChecks") == nil)
        }
    }

    // MARK: - Safety

    /// Without these Sparkle would take an update, or a feed, that nobody had signed.
    @Test("Only signed updates from a signed feed over https are accepted")
    func signatures() throws {
        let info = try #require(Bundle.main.infoDictionary)
        for key in ["SUVerifyUpdateBeforeExtraction", "SURequireSignedFeed", "SURequireFeedBundleIdentifier"] {
            #expect(info[key] as? Bool == true, "\(key)")
        }
        #expect(Data(base64Encoded: info["SUPublicEDKey"] as? String ?? "")?.count == 32)
        #expect((info["SUFeedURL"] as? String)?.hasPrefix("https://") == true)
    }

    /// The tests run inside the app. If Sparkle ever started here it would ask its
    /// question with nobody to answer it, and hang the job.
    @Test("Sparkle stays out of test runs")
    func inertUnderTests() {
        #expect(UpdateCoordinator.isRunningTests)
        let updates = UpdateCoordinator()
        updates.start()
        #expect(updates.updater == nil && !updates.canCheck)
    }

    // MARK: - Release notes

    @Test("The release notes ship in the app, with headings and bullets rather than Markdown")
    func releaseNotes() throws {
        let text = ReleaseNotesWindowController().textView.string
        #expect(text.contains("0.6.1") && text.contains("\u{2022}\t"))
        #expect(!text.contains("##") && !text.contains("**"))
    }
}
