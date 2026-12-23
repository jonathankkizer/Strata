import Foundation

/// What Settings says under a command-line tool's path: the program that will run, or that
/// the path given doesn't lead to one.
struct CLIPathStatus: Equatable {
    let text: String
    let isProblem: Bool

    /// `found` is what `CLIProcess.locate` settled on for `typed`, or nil for nothing.
    init(typed: String?, found: String?) {
        let wanted = typed.map { ($0 as NSString).expandingTildeInPath }
        if let wanted, wanted != found {
            text = found.map { String(localized: "There\u{2019}s no program at that path. Using \($0) instead.") }
                ?? String(localized: "There\u{2019}s no program at that path. Strata can\u{2019}t find one elsewhere either.")
            isProblem = true
        } else {
            text = found.map { String(localized: "Using \($0)") } ?? String(localized: "Not found")
            isProblem = found == nil
        }
    }
}
