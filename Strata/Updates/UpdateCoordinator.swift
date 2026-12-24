import AppKit
import Sparkle

extension Notification.Name {
    /// `UpdateCoordinator.notice` changed.
    static let updateNoticeDidChange = Notification.Name("UpdateNoticeDidChange")
}

/// Keeps Strata up to date, with Sparkle doing the work: finding, checking, downloading and
/// installing. What's here is when to say something about it, and when not to relaunch.
///
/// Updates are signed with a key of their own as well as with the Developer ID, and so is
/// the feed; see `scripts/make-appcast.sh`. The keys in Info.plist say so.
@MainActor
final class UpdateCoordinator: NSObject {

    /// Nil in the tests and in a development build, neither of which should replace itself
    /// with a released one.
    private(set) var updater: SPUUpdater?
    private var driver: SPUStandardUserDriver?

    private(set) var notice: UpdateNotice? {
        didSet { if notice != oldValue { NotificationCenter.default.post(name: .updateNoticeDidChange, object: self) } }
    }

    /// The relaunch that's waiting for transfers to finish.
    private var relaunch: (() -> Void)?
    /// Whether losing the transfers has been agreed to, so quitting needn't ask again.
    private(set) var isRelaunchingAnyway = false

    private let hasTransfers: @MainActor () -> Bool
    private let hasFailedTransfers: @MainActor () -> Bool
    var askAboutTransfers: @MainActor () -> Bool = UpdateCoordinator.askToWaitForTransfers

    init(
        hasTransfers: @escaping @MainActor () -> Bool = { TransferQueue.shared.hasActive },
        hasFailedTransfers: @escaping @MainActor () -> Bool = { TransferQueue.shared.hasFailed }
    ) {
        self.hasTransfers = hasTransfers
        self.hasFailedTransfers = hasFailedTransfers
        super.init()
    }

    // MARK: - Lifecycle

    func start() {
        // The test bundle is hosted by the app, so `xcodebuild test` launches it for real,
        // with nobody there to answer a question about updates.
        guard !Self.isRunningTests else { return }
        let version = Self.currentVersionString() ?? ""
        notice = .onLaunch(version: version, lastVersion: StrataDefaults.lastVersion, notesShownFor: StrataDefaults.updateNotesShownFor)
        StrataDefaults.lastVersion = version

        for name in [Notification.Name.transferQueueDidChange, NSWindow.didEndSheetNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(relaunchIfReady), name: name, object: nil)
        }

        guard !Self.isDevelopmentBuild else { return }
        Self.moveOldSettings()
        let driver = SPUStandardUserDriver(hostBundle: .main, delegate: self)
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: self)
        do {
            try updater.start()
            (self.driver, self.updater) = (driver, updater)
        } catch {
            // Only a build put together wrongly gets here. The menu item stays disabled.
            NSLog("Strata can't check for updates: %@", error.localizedDescription)
        }
    }

    /// Whether this process was launched as a test host. XCTest's framework is loaded
    /// into the host app, and it sets these variables in the environment, so either
    /// signal alone is enough — both are checked because the Swift Testing bundle
    /// still runs under the XCTest harness.
    nonisolated static var isRunningTests: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    /// The release workflow numbers its builds, and nothing else does. Sparkle compares
    /// those numbers, so to it every release is newer than a build made here.
    static let isDevelopmentBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String == "1"

    /// `CFBundleShortVersionString` is what the release workflow writes from the tag.
    static func currentVersionString() -> String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    /// Up to 0.6, Strata asked whether it could check for updates, and kept the answer
    /// itself. A no still stands. A yes was to being told about them, so Sparkle asks its
    /// own question, which is also about installing them.
    static func moveOldSettings(in defaults: UserDefaults = .strata) {
        let wasAsked = defaults.bool(forKey: "Updates.consentPromptShown")
        if wasAsked, !defaults.bool(forKey: "Updates.autoCheckEnabled"), defaults.object(forKey: "SUEnableAutomaticChecks") == nil {
            defaults.set(false, forKey: "SUEnableAutomaticChecks")
        }
        for key in ["autoCheckEnabled", "consentPromptShown", "lastCheckDate", "skippedVersion"] {
            defaults.removeObject(forKey: "Updates.\(key)")
        }
    }

    // MARK: - Commands

    /// Whether Check for Updates… can do anything at the moment.
    var canCheck: Bool { relaunch != nil || updater?.canCheckForUpdates == true }

    /// Checks, or brings back whatever was found already.
    func check() {
        if relaunch != nil { offerRelaunch() } else { updater?.checkForUpdates() }
    }

    /// The button in the title bar was clicked.
    func openNotice() {
        if case .updated = notice {
            notice = nil
            ReleaseNotesWindowController.shared.show()
        } else {
            check()
        }
    }

    // MARK: - Relaunching

    /// Holds a relaunch until nothing's being transferred, unless somebody can't wait.
    /// Returns false when there's nothing to hold it for.
    func postpone(relaunch: @escaping () -> Void, version: String) -> Bool {
        guard hasTransfers() else { return false }
        self.relaunch = relaunch
        notice = .waitingForTransfers(version: version)
        // Not from inside Sparkle's own call, which this is.
        Task { offerRelaunch() }
        return true
    }

    private func offerRelaunch() {
        guard relaunch != nil else { return }
        // They may have finished while the question was up.
        if hasTransfers(), askAboutTransfers() { return relaunchIfReady() }
        isRelaunchingAnyway = true
        relaunchNow()
    }

    private func relaunchNow() {
        let relaunch = relaunch
        self.relaunch = nil
        relaunch?()
    }

    /// The transfers finished. Relaunching would lose the list, with its Retry buttons, so
    /// if any failed that waits to be asked for.
    @objc func relaunchIfReady() {
        guard relaunch != nil, !hasTransfers(), case .waitingForTransfers(let version) = notice else { return }
        guard !hasFailedTransfers() else { return notice = .ready(version: version) }
        // Not out from under a sheet or a dialog. A sheet closing looks again.
        guard NSApp.modalWindow == nil, !NSApp.windows.contains(where: { $0.isVisible && $0.attachedSheet != nil }) else { return }
        relaunchNow()
    }

    private static func askToWaitForTransfers() -> Bool {
        let count = TransferQueue.shared.activeCount
        let alert = NSAlert()
        alert.messageText = String(localized: "Relaunch when your transfers finish?")
        alert.informativeText = count == 1
            ? String(localized: "1 transfer is in progress. Relaunching now would cancel it.")
            : String(localized: "\(count) transfers are in progress. Relaunching now would cancel them.")
        alert.addButton(withTitle: String(localized: "Wait for Transfers"))
        alert.addButton(withTitle: String(localized: "Relaunch Now")).hasDestructiveAction = true
        return alert.runModal() == .alertFirstButtonReturn
    }
}

// MARK: - Sparkle: the updater

extension UpdateCoordinator: SPUUpdaterDelegate {

    /// Downloaded and waiting for Strata to quit. Returning false leaves Sparkle's schedule
    /// running, so a newer version can still take this one's place.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock: @escaping () -> Void) -> Bool {
        notice = .ready(version: item.displayVersionString)
        return false
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        postpone(relaunch: installHandler, version: item.displayVersionString)
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate updateItem: SUAppcastItem, state: SPUUserUpdateState) {
        switch choice {
        case .install: StrataDefaults.updateNotesShownFor = updateItem.displayVersionString
        // It's still going in on quitting, whatever was said about doing it now.
        case .dismiss where state.stage == .installing: notice = .ready(version: updateItem.displayVersionString)
        default: notice = nil
        }
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) { StrataDefaults.isRelaunchingForUpdate = true }
}

// MARK: - Sparkle: its windows

extension UpdateCoordinator: @MainActor SPUStandardUserDriverDelegate {

    var supportsGentleScheduledUpdateReminders: Bool { true }

    /// An update found by itself gets the button, unless it's one that can't wait or
    /// there's no window to put the button in.
    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        update.isCriticalUpdate || !NSApp.windows.contains { $0.windowController is BrowserWindowController && $0.isVisible }
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        guard !state.userInitiated else { return }
        notice = state.stage == .notDownloaded ? .available(version: update.displayVersionString) : .ready(version: update.displayVersionString)
    }

    /// Version History, when there's nothing newer: Strata's own window, not a web page.
    func standardUserDriverShowVersionHistory(for item: SUAppcastItem) { ReleaseNotesWindowController.shared.show() }
}
