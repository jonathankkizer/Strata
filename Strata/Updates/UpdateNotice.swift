import Foundation

/// What there is to say about updates, in as few words as fit in a title bar. Browser
/// windows show it as a button; nothing about updates opens by itself while somebody's
/// working.
enum UpdateNotice: Equatable {
    /// Found, but not downloaded: updates aren't set to install by themselves.
    case available(version: String)
    /// Downloaded. It goes in when Strata quits, or now for anyone who'd rather.
    case ready(version: String)
    /// Strata has been told to relaunch, and will once nothing's being transferred.
    case waitingForTransfers(version: String)
    /// This is the first launch of a version whose notes haven't been shown.
    case updated(version: String)

    var title: String {
        switch self {
        // Short, since the toolbar gives up its own buttons to make room.
        case .available, .ready: String(localized: "Update")
        case .waitingForTransfers: String(localized: "Update Waiting")
        case .updated: String(localized: "What\u{2019}s New")
        }
    }

    var toolTip: String {
        switch self {
        case .available(let version): String(localized: "Strata \(version) is available. Click to see what\u{2019}s new and install it.")
        case .ready(let version): String(localized: "Strata \(version) has been downloaded. It\u{2019}ll be installed when you quit, or click to install it now.")
        case .waitingForTransfers(let version): String(localized: "Strata will relaunch as version \(version) when your transfers finish. Click to relaunch now.")
        case .updated(let version): String(localized: "Strata was updated to version \(version). Click to see what\u{2019}s new.")
        }
    }

    /// What the app menu offers in place of Check for Updates….
    var menuTitle: String? {
        switch self {
        case .available(let version), .ready(let version), .waitingForTransfers(let version):
            String(localized: "Install Strata \(version)\u{2026}")
        case .updated: nil
        }
    }

    /// What to say on launch, given the version that last ran and the last one whose notes
    /// were shown before it was installed. Silent the first time Strata's ever opened, and
    /// after going back to an older version.
    static func onLaunch(version: String, lastVersion: String?, notesShownFor: String?) -> UpdateNotice? {
        guard let lastVersion, notesShownFor != version,
              let now = SemanticVersion(version), let before = SemanticVersion(lastVersion), now > before else { return nil }
        return .updated(version: version)
    }
}
