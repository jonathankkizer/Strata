import AppKit

/// Changing and forgetting accounts that were entered by hand, from wherever they're shown.
@MainActor
enum SavedKeys {
    static func isEditable(_ account: ProviderAccount) -> Bool {
        account.kind == .s3Compatible ? S3ServiceStore().service(named: account.name) != nil : SavedAccountStore()[account] != nil
    }

    static func confirmForgetting(
        _ account: ProviderAccount, in window: NSWindow,
        saved: SavedAccountStore = SavedAccountStore(), services: S3ServiceStore = S3ServiceStore(),
        then done: @escaping () -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Forget \u{201C}\(account.name)\u{201D}?")
        alert.informativeText = services.service(named: account.name)?.profile != nil && account.kind == .s3Compatible
            ? String(localized: "The AWS profile it uses stays as it is, and nothing stored in the service is touched.")
            : String(localized: "Its key is removed from your Keychain, and you\u{2019}ll need it again to connect. Nothing stored in the account is touched.")
        alert.addButton(withTitle: String(localized: "Forget")).hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            do {
                if account.kind == .s3Compatible { try services.remove(named: account.name) } else { try saved.remove(account) }
                done()
            } catch {
                NSAlert(error: error).beginSheetModal(for: window)
            }
        }
    }
}
