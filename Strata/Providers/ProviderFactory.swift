import Foundation

/// Builds the concrete provider for an account. The one place in the app that knows
/// which types back which cloud — everything else holds an `any StorageProvider`.
///
/// Before this existed, `BrowserSplitViewController.connect` constructed
/// `AzureStorageEndpoint` + `AzureBlobProvider` + `AzureCLITokenProvider` inline,
/// which meant the browse surface could only ever talk to Azure.
enum ProviderFactory {

    static func make(for account: ProviderAccount, saved: SavedAccountStore = SavedAccountStore()) -> any StorageProvider {
        switch account.kind {
        case .azureBlob:
            if let known = saved[account] {
                return AzureBlobProvider(
                    endpoint: AzureStorageEndpoint(account: account.name),
                    secret: SavedSecret(account: account, store: saved.secrets), container: known.container
                )
            }
            return AzureBlobProvider(
                displayName: account.name,
                endpoint: AzureStorageEndpoint(account: account.name),
                tokenSource: AzureCLITokenProvider(configuration: .init(
                    subscription: AzureDirectoryStore().directory(for: account.name)?.subscription
                ))
            )
        case .s3:
            if let known = saved[account] {
                return S3Provider(
                    profile: account.name, region: known.region ?? "us-east-1", onlyBucket: known.container,
                    credentialSource: SavedAWSKeys(secret: SavedSecret(account: account, store: saved.secrets))
                )
            }
            // The profile's own `region` is the starting point; buckets living
            // elsewhere are discovered and remembered by the provider on first use.
            let profile = AWSConfigFile.profilesOnDisk().first { $0.name == account.name }
            return S3Provider(
                profile: account.name,
                region: profile?.region ?? "us-east-1",
                // Set for a profile that isn't for AWS at all. Its keys would mean nothing
                // there, so ignoring it could only fail.
                customHost: profile?.endpointURL
            )
        case .s3Compatible:
            // A saved place can outlive the service it names, say after restoring
            // somebody's preferences. The host can't resolve, so connecting says so rather
            // than sending this name's credentials to AWS.
            let service = S3ServiceStore().service(named: account.name)
            return S3Provider(
                profile: service?.profile ?? account.name,
                region: service?.region ?? "us-east-1",
                customHost: service?.endpoint ?? URL(string: "https://unknown-service.invalid")!,
                serviceName: account.name,
                onlyBucket: service?.bucket,
                // Its keys, unless a profile has them.
                credentialSource: service.map { $0.profile == nil } == true
                    ? SavedAWSKeys(secret: SavedSecret(account: account, store: saved.secrets)) : nil
            )
        }
    }
}
