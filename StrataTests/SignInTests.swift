import AppKit
import Testing
@testable import Strata

@Suite("Working out which sign-in is needed")
struct SignInKindTests {

    @Test("What the AWS CLI says when a sign-in has run out", arguments: [
        "aws: [ERROR]: Error loading SSO Token: Token for corp does not exist",
        "aws: [ERROR]: Error when retrieving token from sso: Token has expired and refresh failed",
        "aws: [ERROR]: An error occurred (Configuration): Unable to retrieve credentials: Error loading login session token: Unable to load a existing login session for session arn:aws:iam::1:user/x, Please reauthenticate with 'aws login'.",
    ])
    func expired(message: String) async {
        let provider = AWSCLICredentialProvider(configuration: .init(profile: "dev")) { _ in throw AWSCLIError.commandFailed(status: 255, message: message) }
        await #expect(throws: AWSCLIError.credentialsExpired(profile: "dev")) { try await provider.credentials(asOf: Date()) }
    }

    @Test("Failures that signing in wouldn't fix are left as they are", arguments: [
        "aws: [ERROR]: Could not connect to the endpoint URL: \"https://portal.sso.us-east-1.amazonaws.com/aws login\"",
        "aws: [ERROR]: The config profile (dev) could not be found",
        "Enter MFA code for arn:aws:iam::1:mfa/me: \naws: [ERROR]: An error occurred (AccessDenied) when calling the AssumeRole operation: MultiFactorAuthentication failed with invalid MFA one time pass code.",
    ])
    func otherFailures(message: String) {
        let error = AWSCLIError.commandFailed(status: 255, message: message)
        #expect(error.about(profile: "dev") == error)
        #expect(error.errorDescription?.contains("ERROR") == false)
        #expect(error.errorDescription?.contains("Enter MFA") == false)
        #expect(SignIn.offered(for: error, kind: .s3, name: "dev") == nil)
    }

    /// What the CLI writes when it has no terminal to ask in, as captured from 2.36.
    @Test("A role that wants a code says which device it's from")
    func code() {
        let message = """
            /opt/homebrew/Cellar/python@3.14/getpass.py:99: GetPassWarning: Can not control echo on the terminal.
              passwd = fallback_getpass(prompt, stream)
            Warning: Password input may be echoed.
            Enter MFA code for arn:aws:iam::111111111111:mfa/me: 
            aws: [ERROR]:
            """
        let error = AWSCLIError.commandFailed(status: 255, message: message).about(profile: "ops")
        #expect(error == .codeRequired(profile: "ops", device: "arn:aws:iam::111111111111:mfa/me"))
        #expect(SignIn.offered(for: error, kind: .s3, name: "ops") == .awsCode(profile: "ops", device: "arn:aws:iam::111111111111:mfa/me"))
    }

    @Test("A role's sign-in is the one of the profile it's assumed from")
    func chain() {
        let profiles = AWSConfigFile.profiles(configContents: """
            [profile corp]
            sso_session = corp
            [profile role]
            role_arn = arn:aws:iam::1:role/x
            source_profile = middle
            [profile middle]
            role_arn = arn:aws:iam::1:role/y
            source_profile = corp
            [profile console]
            login_session = arn:aws:iam::1:user/x
            [profile loop]
            source_profile = loop
            [profile keys]
            region = us-east-1
            """, credentialsContents: nil)
        func signIn(_ name: String) -> SignIn? { AWSConfigFile.signIn(for: name, in: profiles) }
        #expect(signIn("role") == .awsSSO(profile: "corp"))
        #expect(signIn("console") == .awsConsole(profile: "console"))
        #expect(signIn("loop") == nil)
        #expect(signIn("keys") == nil)
        #expect(signIn("missing") == nil)
        #expect(profiles.first { $0.name == "console" }?.summary == "Console sign-in")
    }

    @Test("A directory's particular demands are passed on to the next sign-in")
    func azureHint() {
        let message = """
            ERROR: AADSTS50076: Due to a configuration change made by your administrator, you must use multi-factor authentication.
            Run the command below to authenticate interactively; additional arguments may be added as needed:
            az login --tenant "72f988bf-86f1-41af-91ab-2d7cd011db47" --scope "https://storage.azure.com//.default"
            """
        guard case .signInRequired(let hint) = AzureCLIError(.exited(status: 1, message: message)) else { Issue.record("not a sign-in"); return }
        #expect(hint == AzureSignInHint(tenant: "72f988bf-86f1-41af-91ab-2d7cd011db47", scope: "https://storage.azure.com//.default"))
        #expect(SignIn.azure(hint).arguments.suffix(4) == ["--tenant", "72f988bf-86f1-41af-91ab-2d7cd011db47", "--scope", "https://storage.azure.com//.default"])
    }

    @Test("Text from a server can't add options of its own")
    func azureHintIsChecked() {
        #expect(AzureSignInHint(message: "az login --tenant --use-device-code --scope http://evil.example/") == AzureSignInHint())
        #expect(AzureSignInHint(message: "az login --tenant \"a b\"") == AzureSignInHint())
    }

    @Test("A signed-out az is a sign-in, not a riddle")
    func azureSignedOut() {
        let error = AzureCLIError(.exited(status: 1, message: "ERROR: Please run 'az login' to setup account."))
        #expect(error == .signInRequired(AzureSignInHint()))
        #expect(error.errorDescription == "You need to sign in to Azure.")
    }
}

@Suite("Keeping an Azure account with its own sign-in")
struct AzureDirectoryTests {
    static let token = Data(#"{"accessToken": "t", "expires_on": 4102444800, "subscription": "s2", "tenant": "t2"}"#.utf8)

    @Test("Tokens are asked for with the account's own sign-in")
    func pinned() async throws {
        let calls = Calls()
        let source = AzureCLITokenProvider(configuration: .init(subscription: "s1")) { calls.add($0); return Self.token }
        _ = try await source.token(asOf: Date())
        #expect(calls.all.count == 1)
        #expect(calls.all[0].suffix(2) == ["--subscription", "s1"])
    }

    @Test("One az has forgotten falls back to the selected sign-in")
    func forgotten() async throws {
        let calls = Calls()
        let source = AzureCLITokenProvider(configuration: .init(subscription: "s1")) {
            calls.add($0)
            if $0.contains("--subscription") {
                throw AzureCLIError(.exited(status: 1, message: "ERROR: Subscription 's1' not found. Check the spelling and casing and try again."))
            }
            return Self.token
        }
        #expect(try await source.token(asOf: Date()).tenant == "t2")
        #expect(calls.all.count == 2)
    }

    @Test("A sign-in that has run out isn't swapped for another")
    func expired() async {
        let calls = Calls()
        let source = AzureCLITokenProvider(configuration: .init(subscription: "s1")) {
            calls.add($0)
            throw AzureCLIError(.exited(status: 1, message: "ERROR: AADSTS700082: The refresh token has expired. az login --tenant \"t1\""))
        }
        await #expect(throws: AzureCLIError.signInRequired(AzureSignInHint(tenant: "t1"))) { try await source.token(asOf: Date()) }
        #expect(calls.all.count == 1)
    }

    @Test("What an account belongs to is remembered by its name")
    func store() throws {
        try withScratchDefaults { defaults in
            let store = AzureDirectoryStore(defaults: defaults)
            #expect(store.directory(for: "logs") == nil)
            store.save(AzureDirectory(subscription: "s", tenant: "t"), for: "logs")
            #expect(store.directory(for: "logs") == AzureDirectory(subscription: "s", tenant: "t"))
        }
    }

    private static let accounts = Data("""
        [{"id": "s1", "tenantId": "A", "tenantDisplayName": "Contoso", "isDefault": false, "user": {"name": "me@a"}},
         {"id": "s2", "tenantId": "A", "tenantDisplayName": "Contoso", "isDefault": false, "user": {"name": "me@a"}},
         {"id": "s3", "tenantId": "B", "tenantDisplayName": "Fabrikam", "isDefault": true, "user": {"name": "me@b"}}]
        """.utf8)

    private func account(_ name: String) -> StorageAccountRef {
        StorageAccountRef(name: name, resourceGroup: "", location: "eastus", subscriptionId: "s", subscriptionName: "S", isHierarchicalNamespace: false)
    }

    @Test("Accounts in every directory are listed, each with its sign-in")
    func everyDirectory() async throws {
        let listing = try await AzureSignIns.storageAccounts(run: { _ in Self.accounts }) { login in
            StorageAccountListing(accounts: login.tenantName == "Contoso" ? [self.account("beta"), self.account("shared")] : [self.account("alpha"), self.account("shared")], unreadable: [])
        }
        #expect(listing.accounts.map(\.name) == ["alpha", "beta", "shared"])
        // The selected sign-in wins where two can see the same account.
        #expect(listing.accounts.map(\.directory?.subscription) == ["s3", "s1", "s3"])
    }

    @Test("One directory failing leaves the others, and is owned up to")
    func oneFails() async throws {
        let listing = try await AzureSignIns.storageAccounts(run: { _ in Self.accounts }) { login in
            if login.tenantName == "Contoso" { throw AzureManagementError.managementForbidden }
            return StorageAccountListing(accounts: [self.account("alpha")], unreadable: [])
        }
        #expect(listing.accounts.map(\.name) == ["alpha"])
        #expect(listing.unreadable.map(\.displayName) == ["Contoso"])
    }

    @Test("No sign-ins at all asks for one")
    func none() async {
        await #expect(throws: AzureCLIError.signInRequired(AzureSignInHint())) {
            try await AzureSignIns.storageAccounts(run: { _ in Data("[]".utf8) }) { _ in StorageAccountListing(accounts: [], unreadable: []) }
        }
    }
}

@Suite("Answering a CLI")
struct CLIInputTests {
    @Test("A program that asks for something gets it")
    func input() async throws {
        let data = try await CLIProcess.run(binary: "/bin/sh", arguments: ["-c", "read code; echo got $code"], input: "123456\n")
        #expect(String(data: data, encoding: .utf8) == "got 123456\n")
    }

    @Test("One that leaves without reading is no trouble")
    func ignored() async throws {
        _ = try await CLIProcess.run(binary: "/usr/bin/true", arguments: [], input: "123456\n")
    }
}

@MainActor
@Suite("Signing in from the app", .serialized)
struct SignInInterfaceTests {

    private func settle(_ done: () -> Bool) async {
        for _ in 0..<200 where !done() { try? await Task.sleep(for: .milliseconds(20)) }
    }

    @Test("A failed connection that needs a sign-in reconnects by itself after one")
    func reconnects() async {
        let store = MemoryProvider(["one": [:]], kind: .azureBlob)
        store.refusal = AzureCLIError.signInRequired(AzureSignInHint())
        let browser = BrowserSplitViewController()
        browser.loadViewIfNeeded()
        browser.makeProvider = { _ in store }
        browser.connect(account: .azure("acct"))
        await settle { browser.activePane.neededSignIn != nil }
        #expect(browser.activePane.neededSignIn?.kind == .azureBlob)

        // Somebody else's sign-in is no use.
        store.refusal = nil
        NotificationCenter.default.post(name: .didSignIn, object: ProviderKind.s3)
        #expect(browser.activePane.neededSignIn != nil)
        NotificationCenter.default.post(name: .didSignIn, object: ProviderKind.azureBlob)
        await settle { !browser.activePane.containers.isEmpty }
        #expect(browser.activePane.containers.map(\.name) == ["one"])
        #expect(browser.activePane.neededSignIn == nil)
    }

    @Test("The sheet asks for a code, checks it's one, and says why it was refused")
    func code() async {
        var codes: [String?] = [], signedIn = false
        let sheet = SignInViewController(.awsCode(profile: "ops", device: "arn:aws:iam::1:mfa/me"), perform: { _, code in
            codes.append(code)
            if codes.count == 1 { throw AWSCLIError.commandFailed(status: 1, message: "aws: [ERROR]: invalid MFA one time pass code") }
        }, onSignedIn: { signedIn = true })
        let window = NSWindow(contentViewController: sheet)
        window.isReleasedWhenClosed = false
        #expect(sheet.step == .code && !sheet.actionButton.isEnabled)
        func type(_ text: String) {
            sheet.codeField.stringValue = text
            sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        }
        type("12345")
        #expect(!sheet.actionButton.isEnabled)
        type("123456")
        sheet.actionButton.performClick(nil)
        await settle { sheet.step != .checking }
        #expect(sheet.step == .failed("invalid MFA one time pass code"))
        #expect(sheet.codeField.stringValue.isEmpty && !sheet.codeField.isHidden)
        type("654321")
        sheet.actionButton.performClick(nil)
        await settle { signedIn }
        #expect(codes == ["123456", "654321"] && signedIn)
    }

    @Test("Without the CLI, the sheet leads to it")
    func missingTool() async {
        let sheet = SignInViewController(.azure(AzureSignInHint()), perform: { _, _ in throw AzureCLIError.binaryNotFound })
        _ = sheet.view
        sheet.viewDidAppear()
        await settle { sheet.step != .waiting }
        #expect(sheet.step == .missingTool)
        #expect(sheet.actionButton.title.contains("Azure CLI"))
    }

    @Test("Dismissing the sheet stops the sign-in")
    func cancel() async {
        var stopped = false
        let sheet = SignInViewController(.azure(AzureSignInHint()), perform: { _, _ in
            do { try await Task.sleep(for: .seconds(60)) } catch { stopped = true; throw error }
        })
        _ = sheet.view
        sheet.viewDidAppear()
        try? await Task.sleep(for: .milliseconds(50))
        sheet.viewWillDisappear()
        await settle { stopped }
        #expect(stopped)
    }
}

private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [[String]] = []
    func add(_ call: [String]) { lock.withLock { calls.append(call) } }
    var all: [[String]] { lock.withLock { calls } }
}
