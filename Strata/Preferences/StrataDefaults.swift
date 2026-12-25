import Foundation

extension UserDefaults {
    /// Where Strata keeps its settings. The unit tests run inside the app, so they get a
    /// store of their own, emptied for each run: they connect to made-up accounts, and
    /// writing those to the real one replaced whichever account this Mac last used.
    ///
    /// That store is named by a path, so its file is in the temporary folder and not among
    /// the real ones in ~/Library/Preferences.
    ///
    /// Unchecked because `UserDefaults` is documented as thread-safe but not marked so.
    nonisolated(unsafe) static let strata: UserDefaults = {
        guard UpdateCoordinator.isRunningTests else { return .standard }
        let name = URL.temporaryDirectory.appending(path: "com.kizersolutions.strata.unit-tests").path
        guard let scratch = UserDefaults(suiteName: name) else { return .standard }
        scratch.removePersistentDomain(forName: name)
        return scratch
    }()
}

/// App-wide user preferences, UserDefaults-backed.
enum StrataDefaults {

    /// Whether AppKit may save window, column, sidebar and toolbar layouts by itself. It
    /// always saves them to the app's real settings, whatever `UserDefaults.strata` is, so
    /// the unit tests' windows would leave their layout for the real ones to open with.
    static var autosavesLayout: Bool { !UpdateCoordinator.isRunningTests }

    private static let askBeforeUploadingKey = "AskBeforeUploading"

    /// When true, uploads show a confirmation sheet listing each file's predicted
    /// event before starting. Off by default: drops and Upload… begin immediately,
    /// and predictions surface as badges in the Transfers popover.
    static var askBeforeUploading: Bool {
        get { UserDefaults.strata.bool(forKey: askBeforeUploadingKey) }
        set { UserDefaults.strata.set(newValue, forKey: askBeforeUploadingKey) }
    }

    private static let dontNotifyWhenTransfersFinishKey = "DontNotifyWhenTransfersFinish"

    /// Whether a batch of transfers finishing while Strata is in the background posts
    /// a notification. On by default, so it's stored inverted (`bool` defaults false).
    static var notifyWhenTransfersFinish: Bool {
        get { !UserDefaults.strata.bool(forKey: dontNotifyWhenTransfersFinishKey) }
        set { UserDefaults.strata.set(!newValue, forKey: dontNotifyWhenTransfersFinishKey) }
    }

    private static let sessionKey = "BrowserSession"

    /// The windows and tabs to reopen on the next launch. Nil when there's nothing
    /// saved or it can't be read.
    static var session: BrowserSession? {
        get {
            guard let data = UserDefaults.strata.data(forKey: sessionKey) else { return nil }
            return try? JSONDecoder().decode(BrowserSession.self, from: data)
        }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.strata.set(data, forKey: sessionKey)
            } else {
                UserDefaults.strata.removeObject(forKey: sessionKey)
            }
        }
    }

    /// The version that ran last, to tell a first launch after an update.
    static var lastVersion: String? {
        get { UserDefaults.strata.string(forKey: "LastVersion") }
        set { UserDefaults.strata.set(newValue, forKey: "LastVersion") }
    }

    /// The last update whose release notes were on screen when it was chosen, so they
    /// needn't be offered again once it's running.
    static var updateNotesShownFor: String? {
        get { UserDefaults.strata.string(forKey: "UpdateNotesShownFor") }
        set { UserDefaults.strata.set(newValue, forKey: "UpdateNotesShownFor") }
    }

    /// Set as an update relaunches Strata. That ought to look like nothing happened, so the
    /// windows come back even for someone who has them start afresh.
    static var isRelaunchingForUpdate: Bool {
        get { UserDefaults.strata.bool(forKey: "RelaunchingForUpdate") }
        set { UserDefaults.strata.set(newValue, forKey: "RelaunchingForUpdate") }
    }

    private static let azureCLIPathKey = "AzureCLIPath"
    private static let awsCLIPathKey = "AWSCLIPath"

    /// Where the Azure and AWS CLIs are, when they aren't anywhere Strata looks by
    /// itself. Nil (the default) means find them automatically. Read at each use, so
    /// a change applies to the next token fetch without reconnecting.
    static var azureCLIPath: String? {
        get { UserDefaults.strata.string(forKey: azureCLIPathKey).flatMap { $0.isEmpty ? nil : $0 } }
        set { UserDefaults.strata.set(newValue, forKey: azureCLIPathKey) }
    }

    static var awsCLIPath: String? {
        get { UserDefaults.strata.string(forKey: awsCLIPathKey).flatMap { $0.isEmpty ? nil : $0 } }
        set { UserDefaults.strata.set(newValue, forKey: awsCLIPathKey) }
    }

    private static let hidesPathBarKey = "HidesPathBar"

    /// Whether new windows leave out the path bar. Stored as "hides" so that it's shown
    /// until someone says otherwise.
    static var hidesPathBar: Bool {
        get { UserDefaults.strata.bool(forKey: hidesPathBarKey) }
        set { UserDefaults.strata.set(newValue, forKey: hidesPathBarKey) }
    }

    private static let hasAddedHistoryButtonsKey = "HasAddedHistoryButtons"

    /// Whether Back and Forward have been put in the toolbar of someone who already had
    /// one saved. Once only, so taking them out again sticks.
    static var hasAddedHistoryButtons: Bool {
        get { UserDefaults.strata.bool(forKey: hasAddedHistoryButtonsKey) }
        set { UserDefaults.strata.set(newValue, forKey: hasAddedHistoryButtonsKey) }
    }

    private static let inspectorVisibleKey = "InspectorVisible"

    /// Whether the object inspector pane is shown. Off by default (a new window
    /// opens with the inspector hidden); toggling persists so the last state is
    /// restored on the next launch. `UserDefaults.bool` defaults to false.
    static var inspectorVisible: Bool {
        get { UserDefaults.strata.bool(forKey: inspectorVisibleKey) }
        set { UserDefaults.strata.set(newValue, forKey: inspectorVisibleKey) }
    }

    private static let inspectorShowsMoreKey = "InspectorShowsMore"

    /// Whether the inspector's Information section is expanded ("Show More"). Sticks
    /// once chosen, like the Finder's.
    static var inspectorShowsMore: Bool {
        get { UserDefaults.strata.bool(forKey: inspectorShowsMoreKey) }
        set { UserDefaults.strata.set(newValue, forKey: inspectorShowsMoreKey) }
    }

    private static let browseModeKey = "BrowseMode"

    /// The last browse layout (List vs Columns), restored on the next launch.
    /// `UserDefaults.integer` defaults to 0, which is `.list`.
    static var browseMode: Int {
        get { UserDefaults.strata.integer(forKey: browseModeKey) }
        set { UserDefaults.strata.set(newValue, forKey: browseModeKey) }
    }

    private static let columnWidthKey = "BrowseColumnWidth"

    /// How wide a column in the Columns view opens. Set by dragging a column's trailing
    /// divider, so the width the user settled on is the width the next column — and the
    /// next launch — starts at.
    static var columnWidth: CGFloat {
        get { ColumnLayout.restored(CGFloat(UserDefaults.strata.double(forKey: columnWidthKey))) }
        set { UserDefaults.strata.set(Double(ColumnLayout.clamp(newValue)), forKey: columnWidthKey) }
    }

    private static let sortKeyKey = "BrowseSortKey"
    private static let sortAscendingKey = "BrowseSortAscending"

    /// The last browse sort (field + direction), restored on the next launch.
    /// Unset defaults to Name ascending, matching a fresh `BrowseSort`.
    static var sort: BrowseSort {
        get {
            let key = UserDefaults.strata.string(forKey: sortKeyKey).flatMap(SortKey.init) ?? BrowseSort().key
            let ascending = UserDefaults.strata.object(forKey: sortAscendingKey) as? Bool ?? true
            return BrowseSort(key: key, ascending: ascending)
        }
        set {
            UserDefaults.strata.set(newValue.key.rawValue, forKey: sortKeyKey)
            UserDefaults.strata.set(newValue.ascending, forKey: sortAscendingKey)
        }
    }

    private static let downloadDirectoryKey = "DownloadDirectoryBookmark"

    /// Where plain Download puts files. Stored as a security-scoped-capable bookmark
    /// rather than a path so it survives the folder being renamed or moved, the way
    /// a Mac app's saved location should. Falls back to ~/Downloads.
    static var downloadDirectory: URL {
        get {
            guard let data = UserDefaults.strata.data(forKey: downloadDirectoryKey) else {
                return DownloadPlanning.defaultDirectory
            }
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
                return DownloadPlanning.defaultDirectory
            }
            return url
        }
        set {
            guard let data = try? newValue.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else { return }
            UserDefaults.strata.set(data, forKey: downloadDirectoryKey)
        }
    }

    private static let askWhereToSaveDownloadsKey = "AskWhereToSaveDownloads"

    /// When true, plain Download opens a save panel instead of going straight to the
    /// download folder — Safari's "Ask for each download". Off by default.
    static var askWhereToSaveDownloads: Bool {
        get { UserDefaults.strata.bool(forKey: askWhereToSaveDownloadsKey) }
        set { UserDefaults.strata.set(newValue, forKey: askWhereToSaveDownloadsKey) }
    }

    private static let reconnectOnLaunchKey = "ReconnectOnLaunch"

    /// Whether to reconnect to the last account when the app opens. On by default —
    /// an app that forgets where you were every launch is not respecting your time.
    /// `UserDefaults.bool` defaults to false, so the stored sense is inverted.
    static var reconnectOnLaunch: Bool {
        get { !UserDefaults.strata.bool(forKey: reconnectOnLaunchKey) }
        set { UserDefaults.strata.set(!newValue, forKey: reconnectOnLaunchKey) }
    }

    /// Pre-S3 key: a bare Azure storage account name. Still read, never written.
    private static let legacyLastAccountKey = "LastAccount"
    private static let lastAccountKey = "LastProviderAccount"

    /// The last account connected to — which cloud as well as which name. Only
    /// identity is stored; credentials stay in the `az`/`aws` CLIs' own keychains and
    /// caches, which is the whole point of piggybacking them.
    static var lastAccount: ProviderAccount? {
        get {
            if let data = UserDefaults.strata.data(forKey: lastAccountKey),
               let decoded = try? JSONDecoder().decode(ProviderAccount.self, from: data) {
                return decoded
            }
            // Written before S3 support, so it can only have been Azure.
            if let legacy = UserDefaults.strata.string(forKey: legacyLastAccountKey), !legacy.isEmpty {
                return .azure(legacy)
            }
            return nil
        }
        set {
            guard let newValue else {
                UserDefaults.strata.removeObject(forKey: lastAccountKey)
                UserDefaults.strata.removeObject(forKey: legacyLastAccountKey)
                return
            }
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.strata.set(data, forKey: lastAccountKey)
            }
            // Drop the legacy value once it has been superseded, so a later read can't
            // resurrect a stale Azure account after the user moved to S3.
            UserDefaults.strata.removeObject(forKey: legacyLastAccountKey)
        }
    }

    private static let lastContainerKey = "LastContainer"
    private static let lastPrefixKey = "LastPrefix"

    /// The last folder browsed, restored into the first window on relaunch.
    static var lastLocation: BrowserLocation? {
        get {
            guard let container = UserDefaults.strata.string(forKey: lastContainerKey),
                  !container.isEmpty else { return nil }
            return BrowserLocation(
                container: container,
                prefix: UserDefaults.strata.string(forKey: lastPrefixKey) ?? ""
            )
        }
        set {
            UserDefaults.strata.set(newValue?.container, forKey: lastContainerKey)
            UserDefaults.strata.set(newValue?.prefix, forKey: lastPrefixKey)
        }
    }

    private static let showWelcomeOnLaunchKey = "ShowWelcomeOnLaunch"

    /// Whether the Welcome window opens on launch when there's nothing to reconnect
    /// to. On by default — its whole job is the first launch, and that's exactly the
    /// launch with no stored preference. `UserDefaults.bool` defaults to false, so the
    /// stored sense is inverted, the same as `reconnectOnLaunch`.
    static var showWelcomeOnLaunch: Bool {
        get { !UserDefaults.strata.bool(forKey: showWelcomeOnLaunchKey) }
        set { UserDefaults.strata.set(!newValue, forKey: showWelcomeOnLaunchKey) }
    }

    private static let preferencesPaneKey = "PreferencesPane"

    /// The last-selected Preferences pane identifier, restored when the window
    /// reopens. Nil until the user has switched panes.
    static var preferencesPane: String? {
        get { UserDefaults.strata.string(forKey: preferencesPaneKey) }
        set { UserDefaults.strata.set(newValue, forKey: preferencesPaneKey) }
    }
}
