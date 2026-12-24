import Foundation

/// A sign-in Strata can start, rather than sending somebody to Terminal to type it.
///
/// The CLIs do the signing in and keep what comes of it, so whatever is signed in here is
/// signed in in Terminal too. All but the last open the browser by themselves.
enum SignIn: Hashable, Sendable {
    /// Where one directory asks for something particular (its own sign-in, a second
    /// factor), `hint` carries what it asked for.
    case azure(AzureSignInHint)
    /// `aws sso login`, for a profile that uses IAM Identity Center.
    case awsSSO(profile: String)
    /// `aws login`, for a profile that uses a console sign-in.
    case awsConsole(profile: String)
    /// A role that wants a code from an authenticator. There's no page for that.
    case awsCode(profile: String, device: String)

    /// What to offer after `error`, or nil when signing in wouldn't help. `name` is the
    /// account's, when one was being connected to.
    static func offered(for error: any Error, kind: ProviderKind, name: String?) -> SignIn? {
        switch error {
        case AzureCLIError.signInRequired(var hint):
            if hint.tenant == nil { hint.tenant = name.flatMap(AzureDirectoryStore().directory(for:))?.tenant }
            return .azure(hint)
        case AWSCLIError.codeRequired(let profile, let device):
            return .awsCode(profile: profile, device: device)
        case AWSCLIError.credentialsExpired(let profile):
            return AWSConfigFile.signIn(for: profile, in: AWSConfigFile.profilesOnDisk())
        case StorageProviderError.unauthorized, AzureManagementError.unauthorized:
            return usual(for: kind, name: name)
        default:
            return nil
        }
    }

    /// The sign-in an account uses, whether or not it needs doing again.
    static func usual(for kind: ProviderKind, name: String?) -> SignIn? {
        // Opened with a key, so there's nobody to sign in.
        if let name, SavedAccountStore()[ProviderAccount(kind: kind, name: name)] != nil { return nil }
        switch kind {
        case .azureBlob:
            return .azure(AzureSignInHint(tenant: name.flatMap(AzureDirectoryStore().directory(for:))?.tenant))
        case .s3:
            return name.flatMap { AWSConfigFile.signIn(for: $0, in: AWSConfigFile.profilesOnDisk()) }
        case .s3Compatible:
            return nil
        }
    }

    var kind: ProviderKind {
        if case .azure = self { return .azureBlob }
        return .s3
    }

    var needsCode: Bool {
        if case .awsCode = self { return true }
        return false
    }

    /// Where to get the program that does this.
    static func installPage(for kind: ProviderKind) -> URL {
        kind == .azureBlob
            ? URL(string: "https://learn.microsoft.com/cli/azure/install-azure-cli-macos")!
            : URL(string: "https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html")!
    }

    var arguments: [String] {
        switch self {
        case .azure(let hint):
            // Somebody can be allowed to read blobs and see no subscription at all, and
            // `az` treats that as a failure unless told otherwise.
            return ["login", "--allow-no-subscriptions", "--output", "none", "--only-show-errors"] + hint.arguments
        case .awsSSO(let profile):
            return ["sso", "login", "--profile", profile]
        case .awsConsole(let profile):
            return ["login", "--profile", profile]
        case .awsCode(let profile, _):
            // Resolving the role is what asks for the code. The CLI remembers the answer
            // for as long as the role lasts, so the next thing to ask doesn't have to.
            return ["configure", "export-credentials", "--profile", profile, "--format", "process"]
        }
    }

    /// How long somebody gets to find their password and their phone.
    static let timeout: Duration = .seconds(600)

    func perform(code: String? = nil) async throws {
        switch self {
        case .azure:
            _ = try await AzureCLI.run(arguments, timeout: Self.timeout)
        case .awsSSO, .awsConsole:
            _ = try await AWSCLI.run(arguments, timeout: Self.timeout)
        case .awsCode:
            _ = try await AWSCLI.run(arguments, input: (code ?? "") + "\n")
        }
    }
}

/// What a directory wants of the next sign-in, read out of what `az` says when it refuses.
struct AzureSignInHint: Hashable, Sendable {
    var tenant: String?
    var scope: String?
    var claims: String?

    init(tenant: String? = nil, scope: String? = nil, claims: String? = nil) {
        (self.tenant, self.scope, self.claims) = (tenant, scope, claims)
    }

    /// `az` ends such a message with the command to run. Only the parts expected are taken,
    /// and only if they look right: this is text from a server, on its way to a command.
    init(message: String) {
        func value(of option: String, matching allowed: String) -> String? {
            guard let regex = try? Regex("--\(option)[ =](\"?)(\(allowed))\\1(?:\\s|$)"),
                  let match = message.firstMatch(of: regex), let found = match[2].substring else { return nil }
            return String(found)
        }
        self.init(
            tenant: value(of: "tenant", matching: "[A-Za-z0-9][A-Za-z0-9.-]*"),
            scope: value(of: "scope", matching: "https://[A-Za-z0-9./_-]+"),
            claims: value(of: "claims-challenge", matching: "[A-Za-z0-9+/_][A-Za-z0-9+/=_-]*")
        )
    }

    var arguments: [String] {
        [("--tenant", tenant), ("--scope", scope), ("--claims-challenge", claims)].flatMap { name, value in
            value.map { [name, $0] } ?? []
        }
    }
}

extension Notification.Name {
    /// Somebody signed in. The object is the `ProviderKind` they signed in to.
    static let didSignIn = Notification.Name("StrataDidSignIn")
}
