import AppKit

/// New folders, renaming, copying between places, and temporary links: what the browser
/// does to things already in storage.
///
/// As with uploads, everything sticks to the account and folder it was started for. Listing
/// a folder and asking questions takes time, and the window may have moved on by the end.
extension BrowserSplitViewController {

    // MARK: - New folder

    @objc func newFolder(_ sender: Any?) {
        guard let provider, let location = content.location, let window = view.window else { NSSound.beep(); return }
        let content = content
        let plan = UploadPlan(byteCount: 0, target: .default(for: provider.kind))
        let alert = NSAlert()
        alert.messageText = "New folder in \u{201C}\(location.segments.last ?? location.container)\u{201D}"
        // It's honest about what this really does: a bucket that triggers a pipeline will
        // hear about it.
        alert.informativeText = "Storage has no folders of its own, so this adds an empty object to stand for one. It \(plan.predictedEventSummary)."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        field.stringValue = "untitled folder"
        field.setAccessibilityLabel("Name")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespaces)
            Task { @MainActor in await self?.createFolder(named: name, in: location, provider: provider, content: content) }
        }
    }

    func createFolder(named name: String, in location: BrowserLocation, provider: any StorageProvider, content: BrowserContentViewController) async {
        if let problem = CopyPlanning.problem(withName: name) { return await explain("That name can\u{2019}t be used.", problem) }
        let key = location.prefix + name + "/", container = StorageContainer(name: location.container)
        do {
            // A folder can exist with no marker of its own, which the service wouldn't refuse.
            guard try await provider.listObjects(in: container, prefix: key).isEmpty else { throw StorageProviderError.alreadyExists }
            try await provider.createFolder(key: key, in: container)
            guard content.location?.container == location.container, content.provider?.account == provider.account else { return }
            content.reload(showing: [key], revealing: key)
        } catch StorageProviderError.alreadyExists {
            await explain("There\u{2019}s already a folder called \u{201C}\(name)\u{201D} here.", "Choose a different name.")
        } catch {
            await explain("The folder couldn\u{2019}t be created.", StorageErrorText.message(for: error, kind: provider.kind).full)
        }
    }

    // MARK: - Rename

    /// Return, as in the Finder: edits the selected name where it is.
    @objc func renameSelection(_ sender: Any?) {
        guard let provider, let containerName = content.selectedContainerName else { NSSound.beep(); return }
        let pane = activePane, content = content
        let container = StorageContainer(name: containerName)
        let began = content.beginRename { [weak self] object, name in
            guard let self else { return false }
            if let problem = CopyPlanning.problem(withName: name) {
                Task { await self.explain("That name can\u{2019}t be used.", problem) }
                return false
            }
            Task {
                // Not renamed after all: the row is showing the name that was typed.
                if await !self.rename(object, to: name, in: container, provider: provider, pane: pane) { content.reload() }
            }
            return true
        }
        if !began { NSSound.beep() }
    }

    /// Queues what a rename takes: a copy to the new key, then a delete, for one object or
    /// for everything in a folder. False when it isn't going ahead.
    func rename(_ object: StorageObject, to name: String, in container: StorageContainer, provider: any StorageProvider, pane: BrowserPane? = nil) async -> Bool {
        let pane = pane ?? activePane, content = pane.content
        let newKey = CopyPlanning.parent(of: object.key) + name + (object.isPrefix ? "/" : "")
        guard newKey != object.key else { return false }
        let oldName = CopyPlanning.name(of: object.key)
        do {
            let isTaken = object.isPrefix
                ? try await !provider.listObjects(in: container, prefix: newKey).isEmpty
                : try await provider.objectExists(newKey, in: container)
            if isTaken || TransferQueue.shared.claimedUploadKeys(in: container, account: provider.account).contains(newKey) {
                await explain("The name \u{201C}\(name)\u{201D} is already taken.", "Choose a different name.")
                return false
            }
            var planned = [PlannedCopy(source: object, key: newKey)]
            if object.isPrefix {
                content.showNotice("Reading \u{201C}\(oldName)\u{201D}\u{2026}")
                defer { content.showNotice(nil) }
                let contents = try await provider.listAllKeys(under: object.key, in: container)
                planned = try CopyPlanning.rename(contents, from: object.key, to: newKey)
            }
            guard !planned.isEmpty else { return false }
            if object.isPrefix || StrataDefaults.askBeforeUploading {
                guard await confirmRename(of: oldName, to: name, planned, provider: provider) else { return false }
            }
            pane.keyToReveal = newKey
            enqueue(planned, from: container, source: provider, to: container, destination: provider, removingOriginals: true)
            return true
        } catch CopyPlanning.Problem.dataLake {
            await explain(
                "Strata can\u{2019}t rename folders in this account yet.",
                "It\u{2019}s a Data Lake account, where folders are real directories rather than part of each name. Files in them can still be renamed."
            )
        } catch {
            await explain("\u{201C}\(oldName)\u{201D} couldn\u{2019}t be renamed.", StorageErrorText.message(for: error, kind: provider.kind).full)
        }
        return false
    }

    private func confirmRename(of oldName: String, to name: String, _ planned: [PlannedCopy], provider: any StorageProvider) async -> Bool {
        let alert = NSAlert()
        alert.messageText = "Rename \u{201C}\(oldName)\u{201D} to \u{201C}\(name)\u{201D}?"
        let size = ByteCountFormatter.string(fromByteCount: planned.reduce(0) { $0 + $1.source.size }, countStyle: .file)
        let event = CopyPlan(byteCount: planned.map(\.source.size).max() ?? 0, target: .default(for: provider.kind), isRelayed: false).predictedEvent
        let what = planned.count == 1 ? "This copies one object (\(size)) to its new name, then deletes the original."
            : "This copies \(planned.count.formatted()) objects (\(size)) to their new names, deleting each original once its copy is there. If it\u{2019}s stopped partway, some will be under each name and none will be lost."
        alert.informativeText = "\(what)\n\nEach copy \(event.summary), and each delete raises an event too."
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        return await ask(alert)
    }

    // MARK: - Copying from place to place

    /// Copies objects dropped or pasted here from anywhere in Strata, which may be another
    /// account. It never moves them: a drag that deletes what it came from is too easy to do
    /// by accident, with nothing to undo it.
    func copyObjects(_ drags: [ObjectDrag], to location: BrowserLocation, in pane: BrowserPane? = nil) {
        let pane = pane ?? activePane, content = pane.content
        guard let provider = pane.provider, let first = drags.first else { NSSound.beep(); return }
        // One selection comes from one folder.
        guard drags.allSatisfy({ $0.account == first.account && $0.container == first.container }) else { NSSound.beep(); return }
        // The same gate as connecting: the name becomes the host a token is sent to.
        if first.account.kind == .azureBlob, !AzureStorageEndpoint.isValidAccountName(first.account.name) { NSSound.beep(); return }
        let source = first.account == provider.account ? provider : panes.first { $0.account == first.account }?.provider ?? makeProvider(first.account)
        Task { @MainActor in
            defer { content.showNotice(nil) }
            await self.copyObjects(drags.map(\.object), from: StorageContainer(name: first.container), source: source, to: location, destination: provider, content: content)
        }
    }

    private func copyObjects(
        _ objects: [StorageObject],
        from sourceContainer: StorageContainer,
        source: any StorageProvider,
        to location: BrowserLocation,
        destination: any StorageProvider,
        content: BrowserContentViewController
    ) async {
        let container = StorageContainer(name: location.container)
        let isSameContainer = source.account == destination.account && sourceContainer.name == container.name
        var planned: [PlannedCopy]
        var folderName: [String: String] = [:]
        do {
            var contents: [String: [StorageObject]] = [:]
            for folder in objects where folder.isPrefix {
                content.showNotice("Reading \u{201C}\(CopyPlanning.name(of: folder.key))\u{201D}\u{2026}")
                contents[folder.key] = try await source.listAllKeys(under: folder.key, in: sourceContainer)
            }
            planned = try CopyPlanning.plan(objects, contents: contents, into: location.prefix, inSameContainer: isSameContainer)
            // Pasted back where it came from, a folder is duplicated whole, as in the Finder,
            // rather than file by file into itself.
            if isSameContainer {
                for folder in objects where folder.isPrefix && CopyPlanning.parent(of: folder.key) == location.prefix {
                    folderName[folder.key] = try await freeFolder(for: folder.key, in: container, provider: destination)
                }
                for index in planned.indices {
                    guard let root = planned[index].root, let free = folderName[root] else { continue }
                    planned[index].key = free + planned[index].key.dropFirst(root.count)
                    planned[index].root = free
                }
            }
        } catch CopyPlanning.Problem.intoItself(let name) {
            return await explain("\u{201C}\(name)\u{201D} can\u{2019}t be copied into itself.", "Choose somewhere outside it.")
        } catch {
            return await explain("The copy couldn\u{2019}t be started.", StorageErrorText.message(for: error, kind: source.kind).full)
        }
        guard !planned.isEmpty else { return await explain("There\u{2019}s nothing here to copy.", "The folder is empty.") }

        content.showNotice("Checking \u{201C}\(location.segments.last ?? location.container)\u{201D}\u{2026}")
        let queued = TransferQueue.shared.claimedUploadKeys(in: container, account: destination.account)
        let existing = await UploadCollisions.existing(among: planned, in: container, provider: destination, queued: queued)
        content.showNotice(nil)
        // Replacing something with itself is never what's meant.
        let itself = isSameContainer ? Set(planned.filter { $0.key == $0.source.key }.map(\.key)) : []
        var resolution = UploadCollisions.Resolution.keepBoth
        if !existing.subtracting(itself).isEmpty {
            guard let answer = await askAboutCollisions(existing, among: planned.map(\.key), in: location, copying: true) else { return }
            resolution = answer
        }
        let isTaken: @Sendable (String) async -> Bool = { key in
            if queued.contains(key) { return true }
            return (try? await destination.objectExists(key, in: container)) ?? false
        }
        let resolved = await UploadCollisions.resolve(planned.filter { !itself.contains($0.key) }, existing: existing, by: resolution, isTaken: isTaken)
            + UploadCollisions.resolve(planned.filter { itself.contains($0.key) }, existing: itself, by: .keepBoth, isTaken: isTaken)
        guard !resolved.isEmpty else { return }

        let isRelayed = source.account != destination.account
        if isRelayed || StrataDefaults.askBeforeUploading {
            guard await confirmCopy(resolved, to: location, source: source, destination: destination, isRelayed: isRelayed) else { return }
        }
        enqueue(resolved, from: sourceContainer, source: source, to: container, destination: destination, removingOriginals: false)
    }

    /// `logs/` → `logs 2/`, or the first such folder with nothing in it.
    private func freeFolder(for key: String, in container: StorageContainer, provider: any StorageProvider) async throws -> String {
        for number in 2...999 {
            let candidate = "\(key.dropLast()) \(number)/"
            if try await provider.listObjects(in: container, prefix: candidate).isEmpty { return candidate }
        }
        return "\(key.dropLast()) \(UUID().uuidString)/"
    }

    private func confirmCopy(_ planned: [PlannedCopy], to location: BrowserLocation, source: any StorageProvider, destination: any StorageProvider, isRelayed: Bool) async -> Bool {
        let alert = NSAlert()
        let size = ByteCountFormatter.string(fromByteCount: planned.reduce(0) { $0 + $1.source.size }, countStyle: .file)
        alert.messageText = planned.count == 1
            ? "Copy \u{201C}\(CopyPlanning.name(of: planned[0].key))\u{201D} to \u{201C}\(location.segments.last ?? location.container)\u{201D}?"
            : "Copy \(planned.count.formatted()) objects to \u{201C}\(location.segments.last ?? location.container)\u{201D}?"
        var text = "\(size), to \(location.path) in \(destination.account.name)."
        if isRelayed {
            text += "\n\n\(source.account.name) and \(destination.account.name) can\u{2019}t read each other, so everything is downloaded to this Mac and uploaded again. Each object keeps its type, but not its custom metadata, tags or storage tier."
        }
        let event = CopyPlan(byteCount: planned.map(\.source.size).max() ?? 0, target: .default(for: destination.kind), isRelayed: isRelayed).predictedEvent
        text += "\n\nEach one \(event.summary)."
        alert.informativeText = text
        alert.addButton(withTitle: "Copy")
        alert.addButton(withTitle: "Cancel")
        return await ask(alert)
    }

    private func enqueue(
        _ planned: [PlannedCopy],
        from sourceContainer: StorageContainer,
        source: any StorageProvider,
        to container: StorageContainer,
        destination: any StorageProvider,
        removingOriginals: Bool
    ) {
        TransferQueue.shared.batchUpdates {
            for item in planned {
                let copier = ObjectCopier(
                    sourceKey: item.source.key, sourceContainer: sourceContainer, source: source,
                    key: item.key, container: container, destination: destination,
                    replacesExisting: item.replacesExisting, removesOriginal: removingOriginals
                )
                let folder = CopyPlanning.parent(of: item.key)
                TransferQueue.shared.enqueueCopy(
                    copier, byteCount: item.source.size, contentType: item.source.contentType,
                    destination: folder.isEmpty ? container.name : "\(container.name)/\(folder)"
                )
            }
        }
    }

    // MARK: - Temporary links

    /// How long a link can last, as the menu offers it. The item's tag is the seconds.
    static let linkDurations: [(title: String, seconds: Int)] = [("1 Hour", 3600), ("1 Day", 86400), ("1 Week", 604_800)]

    @objc func copyTemporaryLink(_ sender: Any?) {
        let objects = content.downloadableSelection
        let seconds = (sender as? NSMenuItem)?.tag ?? 0
        guard let provider, let containerName = content.selectedContainerName, !objects.isEmpty, seconds > 0 else { NSSound.beep(); return }
        let content = content
        Task { @MainActor in
            content.showNotice(objects.count == 1 ? "Making a link\u{2026}" : "Making \(objects.count) links\u{2026}")
            do {
                var links: [TemporaryLink] = []
                for object in objects {
                    links.append(try await provider.temporaryLink(forKey: object.key, in: StorageContainer(name: containerName), expiresIn: TimeInterval(seconds)))
                }
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(links.map(\.url.absoluteString).joined(separator: "\n"), forType: .string)
                if links.count == 1 { pasteboard.setString(links[0].url.absoluteString, forType: .URL) }
                let ends = links.map(\.expires).min() ?? Date()
                content.showNotice("\(links.count == 1 ? "Link" : "Links") copied, until \(ends.formatted(date: .abbreviated, time: .shortened))", for: .seconds(8))
                if ends.timeIntervalSinceNow < TimeInterval(seconds) - 120 {
                    await self.explain(
                        "This link will stop working sooner than you asked.",
                        "It\u{2019}s signed with the sign-in this window is using, which runs out at \(ends.formatted(date: .abbreviated, time: .shortened)). A link can\u{2019}t outlast it. It\u{2019}s on the clipboard."
                    )
                }
            } catch {
                content.showNotice(nil)
                var advice = StorageErrorText.message(for: error, kind: provider.kind).full
                if provider.kind == .azureBlob, case StorageProviderError.dataPlaneForbidden = error {
                    advice = "Making links needs permission to ask for a user delegation key, which comes with the Storage Blob Delegator, Data Contributor and Data Reader roles when they\u{2019}re given on the storage account rather than on one container."
                }
                await self.explain("The link couldn\u{2019}t be made.", advice)
            }
        }
    }

    // MARK: - Asking and explaining

    /// True for the alert's first button.
    private func ask(_ alert: NSAlert) async -> Bool {
        if let answersQuestions { return answersQuestions(alert) }
        guard let window = view.window else { return false }
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    func explain(_ title: String, _ detail: String) async {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        guard let window = view.window, !UpdateCoordinator.isRunningTests else {
            lastExplanation = title
            return
        }
        await alert.beginSheetModal(for: window)
    }
}
