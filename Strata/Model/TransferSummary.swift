import Foundation

/// What to say when a batch of transfers finishes while Strata is in the background.
///
/// A batch is everything that finished between the queue going busy and going idle
/// again, so dropping forty files gives one notification, not forty. Cancelled
/// transfers aren't mentioned: the user stopped them and already knows. Pure, so the
/// wording is testable.
struct TransferSummary: Equatable {

    struct Outcome: Equatable {
        var direction: TransferDirection
        var fileName: String
        /// Nil when it succeeded.
        var failure: String?
    }

    let title: String
    let body: String

    /// Nil when there's nothing worth saying (an empty batch, or only cancellations
    /// already filtered out by the caller).
    static func make(_ outcomes: [Outcome]) -> TransferSummary? {
        guard !outcomes.isEmpty else { return nil }
        let failed = outcomes.filter { $0.failure != nil }
        let succeeded = outcomes.filter { $0.failure == nil }

        if failed.isEmpty {
            if succeeded.count == 1, let only = succeeded.first {
                let title: String
                switch only.direction {
                case .upload: title = String(localized: "Upload finished")
                case .download: title = String(localized: "Download finished")
                case .copy: title = String(localized: "Copy finished")
                }
                return TransferSummary(title: title, body: only.fileName)
            }
            return TransferSummary(title: finishedTitle(succeeded), body: names(succeeded))
        }

        if failed.count == 1, let only = failed.first {
            let title: String
            if succeeded.isEmpty {
                switch only.direction {
                case .upload: title = String(localized: "Couldn\u{2019}t upload \u{201C}\(only.fileName)\u{201D}")
                case .download: title = String(localized: "Couldn\u{2019}t download \u{201C}\(only.fileName)\u{201D}")
                case .copy: title = String(localized: "Couldn\u{2019}t copy \u{201C}\(only.fileName)\u{201D}")
                }
            } else {
                title = String(localized: "\(succeeded.count) finished, 1 failed")
            }
            let body = succeeded.isEmpty
                ? (only.failure ?? "")
                : String(localized: "\u{201C}\(only.fileName)\u{201D}: \(only.failure ?? "")")
            return TransferSummary(title: title, body: body)
        }

        let title = succeeded.isEmpty
            ? failedTitle(failed)
            : String(localized: "\(succeeded.count) finished, \(failed.count) failed")
        return TransferSummary(title: title, body: String(localized: "Failed: \(names(failed))"))
    }

    /// "3 uploads finished", "3 downloads finished", "3 copies finished", or "3 transfers finished" when it's a mix.
    private static func finishedTitle(_ outcomes: [Outcome]) -> String {
        let count = outcomes.count
        switch commonDirection(of: outcomes) {
        case .upload: return String(localized: "\(count) uploads finished")
        case .download: return String(localized: "\(count) downloads finished")
        case .copy: return String(localized: "\(count) copies finished")
        case nil: return String(localized: "\(count) transfers finished")
        }
    }

    private static func failedTitle(_ outcomes: [Outcome]) -> String {
        let count = outcomes.count
        switch commonDirection(of: outcomes) {
        case .upload: return String(localized: "\(count) uploads failed")
        case .download: return String(localized: "\(count) downloads failed")
        case .copy: return String(localized: "\(count) copies failed")
        case nil: return String(localized: "\(count) transfers failed")
        }
    }

    private static func commonDirection(of outcomes: [Outcome]) -> TransferDirection? {
        guard let first = outcomes.first?.direction, outcomes.allSatisfy({ $0.direction == first }) else { return nil }
        return first
    }

    /// Up to two names, then a count: "a.csv, b.csv and 3 more".
    private static func names(_ outcomes: [Outcome]) -> String {
        let shown = outcomes.prefix(2).map(\.fileName)
        let rest = outcomes.count - shown.count
        let list = shown.joined(separator: ", ")
        return rest > 0 ? String(localized: "\(list) and \(rest) more") : list
    }
}

extension TransferDirection {
    var title: String {
        switch self {
        case .upload: return String(localized: "Upload")
        case .download: return String(localized: "Download")
        case .copy: return String(localized: "Copy")
        }
    }
}
