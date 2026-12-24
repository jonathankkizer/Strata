import AppKit
import Testing
@testable import Strata

private let key = Data(repeating: 7, count: 64).base64EncodedString()

@Suite("Reading what was pasted as an Azure key")
struct AzureKeyTextTests {
    @Test("A bare key")
    func bare() throws {
        #expect(try AzureKeyText("  \(key)\n").secret == .azureKey(key))
    }

    @Test("A connection string, either kind")
    func connectionString() throws {
        let withKey = try AzureKeyText("DefaultEndpointsProtocol=https;AccountName=logs;AccountKey=\(key);EndpointSuffix=core.windows.net")
        #expect(withKey.secret == .azureKey(key) && withKey.account == "logs")
        let withSAS = try AzureKeyText("BlobEndpoint=https://logs.blob.core.windows.net/;QueueEndpoint=https://logs.queue.core.windows.net/;SharedAccessSignature=sv=2022-11-02&ss=b&srt=sco&sp=rl&se=2030-01-02T03:04:05Z&sig=a%2Bb%3D")
        #expect(withSAS.secret == .azureSAS("sv=2022-11-02&ss=b&srt=sco&sp=rl&se=2030-01-02T03%3A04%3A05Z&sig=a%2Bb%3D"))
        #expect(withSAS.account == "logs" && !withSAS.isForOneContainer)
        #expect(withSAS.expires == Date(timeIntervalSince1970: 1_893_553_445))
    }

    @Test("A signed address names its container, and an unescaped signature is put right")
    func address() throws {
        let found = try AzureKeyText("https://logs.blob.core.windows.net/raw?sv=2022-11-02&sr=c&sp=rl&se=2030-01-02&sig=a+b/c=")
        #expect(found.account == "logs" && found.container == "raw" && found.isForOneContainer)
        #expect(found.secret == .azureSAS("sv=2022-11-02&sr=c&sp=rl&se=2030-01-02&sig=a%2Bb%2Fc%3D"))
        #expect(found.expires != nil)
    }

    @Test("What can't be used is told apart", arguments: [
        ("hello", AzureKeyText.Problem.unrecognised), ("", .unrecognised), (String(key.dropLast(8)), .unrecognised),
        ("https://logs.blob.core.windows.net/raw", .unrecognised), ("sv=1&sig=", .unrecognised),
        ("https://logs.blob.core.usgovcloudapi.net/raw?sv=1&sr=c&sig=x", .otherCloud),
        ("https://logs.blob.core.windows.net.evil.example/raw?sv=1&sr=c&sig=x", .otherCloud),
        ("AccountName=logs;AccountKey=\(key);EndpointSuffix=core.chinacloudapi.cn", .otherCloud),
        ("https://logs.blob.core.windows.net/raw/a.txt?sv=1&sr=b&sig=x", .singleBlob),
    ])
    func problems(text: String, problem: AzureKeyText.Problem) {
        #expect(throws: problem) { try AzureKeyText(text) }
    }
}

@Suite("Accounts with a saved key")
struct SavedAccountTests {
    let azure = ProviderAccount.azure("logs")

    @Test("The key goes to the secret store and nowhere else")
    func storage() throws {
        try withScratchDefaults { defaults in
            let secrets = MemorySecretStore(), store = SavedAccountStore(defaults: defaults, secrets: secrets)
            try store.save(SavedAccount(account: azure, method: .accountKey), secret: .azureKey(key))
            #expect(store[azure]?.method == .accountKey)
            #expect(secrets.secret(for: azure) == .azureKey(key))
            let written = try #require(defaults.data(forKey: "SavedAccounts"))
            #expect(!String(decoding: written, as: UTF8.self).contains(key.prefix(20)))
            try store.save(SavedAccount(account: azure, method: .sharedAccessSignature, container: "raw"), secret: .azureSAS("sig=x"))
            #expect(store.accounts.count == 1 && store[azure]?.container == "raw")
            try store.remove(azure)
            #expect(store.accounts.isEmpty && secrets.secret(for: azure) == nil)
        }
    }

    @Test("Under test, nothing goes near the real Keychain")
    func notTheKeychain() { #expect(Secrets.shared is MemorySecretStore) }

    @Test("A refused key is about the key, not roles or signing in")
    func explained() async {
        let bearer = AzureBearer(source: ScriptedCloud.Entra())
        #expect(bearer.explain(StorageProviderError.unauthorized) as? StorageProviderError == .unauthorized)
        let saved = AzureSavedKey(account: "logs", secret: SavedSecret(account: azure, trying: .azureKey(key)))
        #expect(await saved.explain(StorageProviderError.unauthorized) as? SavedKeyError == .refused(azure))
        #expect(await saved.explain(StorageProviderError.dataPlaneForbidden(account: "logs")) as? SavedKeyError == .notAllowed(azure))
        let old = AzureSavedKey(account: "logs", secret: SavedSecret(account: azure, trying: .azureSAS("se=2020-01-01T00%3A00%3A00Z&sig=x")))
        #expect(await old.explain(StorageProviderError.unauthorized) as? SavedKeyError == .expired(azure, Date(timeIntervalSince1970: 1_577_836_800)))
        #expect(await old.explain(StorageProviderError.alreadyExists) as? StorageProviderError == .alreadyExists)
        #expect(MessageAction.after(SavedKeyError.refused(azure), account: azure) == .updateKey)
        #expect(MessageAction.after(SavedKeyError.notAllowed(azure), account: azure) == .tryAgain)
    }

    @Test("S3 keys are used, and a refusal is about them")
    func s3() async throws {
        let account = ProviderAccount.s3(profile: "mine")
        ScriptedCloud.answer("s3.saved-key-test.example") { request in
            request.value(forHTTPHeaderField: "Authorization")?.contains("Credential=AKIAGOOD/") == true
                ? .init(body: "<ListAllMyBucketsResult><Buckets><Bucket><Name>one</Name></Bucket></Buckets></ListAllMyBucketsResult>")
                : .init(status: 403, body: "<Error><Code>InvalidAccessKeyId</Code></Error>")
        }
        func provider(_ id: String) -> S3Provider {
            S3Provider(profile: "mine", customHost: URL(string: "https://s3.saved-key-test.example")!, credentialSource: SavedAWSKeys(secret: SavedSecret(account: account, trying: .awsKeys(id: id, secret: "s"))), session: ScriptedCloud.session)
        }
        #expect(try await provider("AKIAGOOD").listContainers().map(\.name) == ["one"])
        await #expect(throws: SavedKeyError.refused(account)) { try await provider("AKIABAD").listContainers() }
    }

    @Test("A key for one container doesn't try to list the others")
    func onlyContainer() async throws {
        let provider = AzureBlobProvider(endpoint: AzureStorageEndpoint(account: "nobody"), secret: SavedSecret(account: azure, trying: .azureSAS("sig=x")), container: "raw", session: ScriptedCloud.session)
        #expect(try await provider.listContainers().map(\.name) == ["raw"])
        #expect(ScriptedCloud.requests("nobody.blob.core.windows.net").isEmpty)
    }

    @Test("Saved accounts are listed first, and stay when nobody's signed in")
    func listing() async throws {
        let name = UUID().uuidString, folder = FileManager.default.temporaryDirectory.appending(path: "strata-\(name)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SavedAccountStore(defaults: try #require(UserDefaults(suiteName: folder.appending(path: "d").path)), secrets: MemorySecretStore())
        try store.save(SavedAccount(account: azure, method: .accountKey), secret: .azureKey(key))
        let all = try await ConnectableAccountList.load(.azureBlob, saved: store) { _ in
            ConnectableAccountList([ConnectableAccount(name: "audit", detail: ""), ConnectableAccount(name: "logs", detail: "")])
        }
        #expect(all.accounts.map(\.name) == ["logs", "audit"])
        #expect(all.accounts.map(\.isSaved) == [true, false])
        let signedOut = try await ConnectableAccountList.load(.azureBlob, saved: store) { _ in throw AzureCLIError.signInRequired(AzureSignInHint()) }
        #expect(signedOut.accounts.map(\.name) == ["logs"] && signedOut.note != nil)
        await #expect(throws: AzureCLIError.binaryNotFound) {
            try await ConnectableAccountList.load(.s3, saved: store) { _ in throw AzureCLIError.binaryNotFound }
        }
    }
}

@MainActor
@Suite("Entering a key", .serialized)
struct KeyFormTests {
    private func settle(_ done: () -> Bool) async {
        for _ in 0..<200 where !done() { try? await Task.sleep(for: .milliseconds(20)) }
    }
    private func type(_ text: String, in field: NSTextField, of form: AccountFormView) {
        field.stringValue = text
        form.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
    }
    private var store: SavedAccountStore { SavedAccountStore(secrets: MemorySecretStore()) }

    @Test("Pasting an address fills in the rest of the Azure form")
    func azurePaste() {
        let form = AzureKeyFormView(store: store)
        #expect(form.entry == nil)
        type("https://logs.blob.core.windows.net/raw?sv=1&sr=c&sig=x", in: form.keyField, of: form)
        #expect(form.nameField.stringValue == "logs" && form.containerField.stringValue == "raw")
        #expect(form.entry?.account == .azure("logs") && form.entry?.container == "raw")
        type("", in: form.containerField, of: form)
        #expect(form.entry == nil && form.hintText.contains("Enter which"))
    }

    @Test("A key for another account can't replace this one's")
    func wrongAccount() {
        let form = AzureKeyFormView(store: store, editing: .azure("logs"))
        type("AccountName=other;AccountKey=\(key)", in: form.keyField, of: form)
        #expect(form.entry == nil && form.hintText.contains("other"))
        type(key, in: form.keyField, of: form)
        #expect(form.entry != nil)
    }

    @Test("The S3 form turns down temporary keys and taken names")
    func s3() {
        let form = S3KeyFormView(store: store, profiles: ["dev"])
        type("mine", in: form.nameField, of: form)
        type("AKIA1", in: form.idField, of: form)
        type("s", in: form.secretField, of: form)
        #expect(form.entry?.account == .s3(profile: "mine"))
        type("ASIA1", in: form.idField, of: form)
        #expect(form.entry == nil)
        type("AKIA1", in: form.idField, of: form)
        type("dev", in: form.nameField, of: form)
        #expect(form.entry == nil && form.hintText.contains("dev"))
    }

    @Test("A service takes keys, or a profile that has them")
    func service() throws {
        try withScratchDefaults { defaults in
            let secrets = MemorySecretStore(), store = S3ServiceStore(defaults: defaults, secrets: secrets), account = ProviderAccount(kind: .s3Compatible, name: "NAS")
            let form = S3ServiceFormView(store: store, profiles: ["dev"])
            type("NAS", in: form.nameField, of: form)
            type("nas.local:9000", in: form.endpointField, of: form)
            #expect(form.entry == nil)
            type("id", in: form.idField, of: form)
            type("s", in: form.secretField, of: form)
            let keyed = try #require(form.entry)
            #expect(keyed.trial != nil)
            try keyed.save()
            #expect(store.service(named: "NAS")?.profile == nil && secrets.secret(for: account) == .awsKeys(id: "id", secret: "s"))
            form.sourcePopUp.select(form.sourcePopUp.itemArray.last)
            form.sourceChanged(nil)
            let profiled = try #require(form.entry)
            #expect(profiled.trial == nil)
            try profiled.save()
            #expect(store.service(named: "NAS")?.profile == "dev" && secrets.secret(for: account) == nil)
        }
    }

    @Test("A key that doesn't work is reported in the sheet and not kept")
    func checking() async throws {
        let secrets = MemorySecretStore()
        let folder = FileManager.default.temporaryDirectory.appending(path: "strata-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SavedAccountStore(defaults: try #require(UserDefaults(suiteName: folder.appending(path: "d").path)), secrets: secrets)
        let account = ProviderAccount.azure("logs")
        try store.save(SavedAccount(account: account, method: .accountKey), secret: .azureKey("old"))
        var connected: ProviderAccount?, works = false
        let sheet = ConnectAccountViewController(loader: { _ in ConnectableAccountList([]) }, editing: account, saved: store, onConnect: { connected = $0 }, onCancel: {})
        sheet.checkEntry = { _ in if !works { throw SavedKeyError.refused(account) } }
        let window = NSWindow(contentViewController: sheet)
        window.isReleasedWhenClosed = false
        sheet.viewDidAppear()
        let form = try #require(sheet.form as? AzureKeyFormView)
        type(key, in: form.keyField, of: form)
        let connect = try #require(button("Update", in: sheet.view))
        connect.performClick(nil)
        await settle { form.hintText.contains("accept") }
        #expect(form.hintText.contains("accept") && connected == nil && form.keyField.isEnabled)
        #expect(secrets.secret(for: account) == .azureKey("old"))
        works = true
        connect.performClick(nil)
        await settle { connected != nil }
        #expect(connected == account && secrets.secret(for: account) == .azureKey(key))
    }

    @Test("Checking stops after a page, and lets a real failure through")
    func check() async throws {
        let store = MemoryProvider(["one": ["a": "1"]], kind: .s3)
        try await AccountEntry(account: .s3(profile: "x"), trial: store, container: "one", save: {}).check()
        store.refusal = StorageProviderError.unauthorized
        await #expect(throws: StorageProviderError.unauthorized) { try await AccountEntry(account: .s3(profile: "x"), trial: store, save: {}).check() }
    }

    private func button(_ title: String, in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.title == title { return button }
        return view.subviews.lazy.compactMap { self.button(title, in: $0) }.first
    }
}

/// The same requests against Microsoft's own emulator, which checks every signature.
/// Skipped unless one is running:
///
/// ```
/// npx azurite-blob --location /tmp/azurite
/// TEST_RUNNER_STRATA_AZURITE=1 xcodebuild … test
/// ```
@Suite("Against the Azure emulator", .enabled(if: ProcessInfo.processInfo.environment["STRATA_AZURITE"] != nil), .serialized)
struct AzuriteTests {
    /// The emulator's published account; it isn't a secret.
    static let name = "devstoreaccount1"
    static let key = "Eby8vdM02xNOcqFlqUwJPLlmEtlCDXJ1OUzFT50uSRZ6IFsuFq2UVErCz4I6tq/K1SZFPTOtr/KBHBeksoGMGw=="
    let endpoint = AzureStorageEndpoint(account: name, isEmulator: true)
    let account = ProviderAccount.azure(name)

    private func client(_ secret: AccountSecret) -> AzureBlobRESTClient {
        AzureBlobRESTClient(endpoint: endpoint, credential: AzureSavedKey(account: Self.name, secret: SavedSecret(account: account, trying: secret)), retryPolicy: RetryPolicy(maxAttempts: 1))
    }
    private func file(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "strata-azurite-\(UUID().uuidString)")
        try data.write(to: url)
        return url
    }
    private func signature(container: String, permissions: String, expiry: Date) -> String {
        let end = AzureBlobRESTClient.iso(expiry), version = "2021-12-02"
        let text = [permissions, "", end, "/blob/\(Self.name)/\(container)", "", "", "", version, "c", "", "", "", "", "", "", ""].joined(separator: "\n")
        return StrictPercentEncoding.query([("sp", permissions), ("se", end), ("sv", version), ("sr", "c"), ("sig", AzureSavedKey.signature(text, key: Self.key))])
    }

    @Test("Everything works with an account key and with a signature for one container")
    func everything() async throws {
        let container = "t\(UUID().uuidString.lowercased())"
        let owner = client(.azureKey(Self.key))
        try await owner.perform(method: "PUT", url: endpoint.url(container: container, query: [(name: "restype", value: "container")]), body: .data(Data()), extraHeaders: [:])
        #expect(try await owner.listAllContainers().contains { $0.name == container })

        for secret in [AccountSecret.azureKey(Self.key), .azureSAS(signature(container: container, permissions: "racwdlt", expiry: Date().addingTimeInterval(3600)))] {
            let client = client(secret)
            let small = try file(Data("hello".utf8)), empty = try file(Data()), large = try file(Data(repeating: 9, count: 3_000_000))
            defer { for url in [small, empty, large] { try? FileManager.default.removeItem(at: url) } }
            // Names with everything that has ever broken a signature.
            let odd = "fol der/a+b &c=d%20\u{00E9}'(1).txt"
            try await client.putBlob(container: container, key: odd, fileURL: small, contentType: "text/plain; charset=utf-8")
            try await client.putBlob(container: container, key: "untyped", fileURL: small, contentType: nil)
            try await client.putBlob(container: container, key: "empty", fileURL: empty, contentType: nil)
            try await client.putBlockList(container: container, key: "large", fileURL: large, contentType: "application/x-thing", blockSize: 1_000_000)
            #expect(try await client.listAllBlobs(inContainer: container, prefix: "fol der/", delimiter: "/").map(\.key) == [odd])
            #expect(try await client.fetchProperties(container: container, blobKey: "large").size == 3_000_000)
            #expect(try await client.fetchProperties(container: container, blobKey: odd).contentType == "text/plain; charset=utf-8")
            await #expect(throws: (any Error).self) { try await client.putBlob(container: container, key: "empty", fileURL: small, contentType: nil, replacesExisting: false) }

            let target = FileManager.default.temporaryDirectory.appending(path: "strata-azurite-\(UUID().uuidString)")
            try await client.downloadBlob(container: container, key: odd, to: target)
            #expect(try String(contentsOf: target, encoding: .utf8) == "hello")
            try? FileManager.default.removeItem(at: target)

            try await client.copyBlob(fromContainer: container, key: odd, toContainer: container, key: "copy", replacesExisting: true)
            #expect(try await client.fetchProperties(container: container, blobKey: "copy").size == 5)
            for key in [odd, "untyped", "empty", "large", "copy"] { try await client.deleteBlob(container: container, key: key) }
            #expect(try await client.listAllBlobs(inContainer: container).isEmpty)
        }
    }

    @Test("A link made with the account key opens the blob, and only that")
    func link() async throws {
        let container = "t\(UUID().uuidString.lowercased())", client = client(.azureKey(Self.key))
        try await client.perform(method: "PUT", url: endpoint.url(container: container, query: [(name: "restype", value: "container")]), body: .data(Data()), extraHeaders: [:])
        let small = try file(Data("hello".utf8))
        defer { try? FileManager.default.removeItem(at: small) }
        try await client.putBlob(container: container, key: "a b.txt", fileURL: small, contentType: nil)
        // The link insists on https, which the emulator here doesn't speak, so what's
        // checked is that it's that and not the signature it objects to.
        let link = try await client.temporaryLink(container: container, key: "a b.txt", expiresIn: 600)
        let (body, _) = try await URLSession.shared.data(from: link.url)
        #expect(String(decoding: body, as: UTF8.self).contains("AuthorizationProtocolMismatch"), "\(String(decoding: body, as: UTF8.self))")
        let forged = URL(string: link.url.absoluteString.replacingOccurrences(of: "sp=r&", with: "sp=rw&"))!
        #expect(!String(decoding: try await URLSession.shared.data(from: forged).0, as: UTF8.self).contains("AuthorizationProtocolMismatch"))
        let signed = self.client(.azureSAS("sig=x"))
        await #expect(throws: SavedKeyError.cannotMakeLinks(account)) { try await signed.temporaryLink(container: container, key: "a b.txt", expiresIn: 600) }
    }

    @Test("Wrong keys and spent signatures say so")
    func refused() async throws {
        // Azure's code for this is AuthenticationFailed; the emulator has its own.
        await #expect(throws: StorageProviderError.networkRestricted(account: Self.name)) { try await client(.azureKey(Data(repeating: 1, count: 64).base64EncodedString())).listAllContainers() }
        let spent = signature(container: "spent", permissions: "rl", expiry: Date().addingTimeInterval(-600))
        do {
            _ = try await client(.azureSAS(spent)).listAllBlobs(inContainer: "spent")
            Issue.record("a spent signature worked")
        } catch SavedKeyError.expired(let account, _) { #expect(account == self.account) }
    }
}
