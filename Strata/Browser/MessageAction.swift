import AppKit

/// The button under a message that's standing in for a folder. Sent up the responder chain
/// to the browser.
enum MessageAction {
    case tryAgain, signIn, updateKey

    var title: String {
        switch self {
        case .tryAgain: String(localized: "Try Again")
        case .signIn: String(localized: "Sign In\u{2026}")
        case .updateKey: String(localized: "Update Key\u{2026}")
        }
    }

    @MainActor var selector: Selector {
        switch self {
        case .tryAgain: #selector(BrowserSplitViewController.refreshListing(_:))
        case .signIn: #selector(BrowserSplitViewController.signInAgain(_:))
        case .updateKey: #selector(BrowserSplitViewController.updateKey(_:))
        }
    }

    /// Whatever stands a chance of putting `error` right.
    static func after(_ error: any Error, account: ProviderAccount) -> MessageAction {
        if let error = error as? SavedKeyError { return error.wantsNewKey ? .updateKey : .tryAgain }
        return SignIn.offered(for: error, kind: account.kind, name: account.name) == nil ? .tryAgain : .signIn
    }
}
