import AppKit

/// The button under a message that's standing in for a folder. Sent up the responder chain
/// to the browser.
enum MessageAction {
    case tryAgain, signIn

    var title: String {
        switch self {
        case .tryAgain: String(localized: "Try Again")
        case .signIn: String(localized: "Sign In\u{2026}")
        }
    }

    @MainActor var selector: Selector {
        switch self {
        case .tryAgain: #selector(BrowserSplitViewController.refreshListing(_:))
        case .signIn: #selector(BrowserSplitViewController.signInAgain(_:))
        }
    }
}
