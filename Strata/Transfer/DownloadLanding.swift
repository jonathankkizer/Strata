import Foundation

/// Where a download is written while it's incomplete, and how it reaches its real name.
///
/// The bytes go to a scratch folder on the destination's own volume first, so the last
/// step is a rename: a half-written file never appears under the real name, not even
/// on an external disk, where moving from the startup disk would be a copy.
struct DownloadLanding {
    let destination: URL
    let stagedURL: URL
    private let folder: URL

    init(for destination: URL) throws {
        let manager = FileManager.default
        self.destination = destination
        // Some volumes (network shares, mostly) won't provide one.
        if let folder = try? manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true) {
            self.folder = folder
        } else {
            folder = manager.temporaryDirectory.appendingPathComponent("strata-landing-\(UUID().uuidString)")
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        stagedURL = folder.appendingPathComponent(destination.lastPathComponent)
    }

    /// Moves the finished file into place and returns where it ended up. Unless
    /// `replacing`, an existing file is never touched: the next free name is used
    /// instead, skipping `avoiding` (paths other downloads are headed for).
    func place(replacing: Bool, avoiding claimed: Set<String>) throws -> URL {
        let manager = FileManager.default
        Quarantine.mark(stagedURL)
        if replacing, manager.fileExists(atPath: destination.path) {
            let placed = try manager.replaceItemAt(destination, withItemAt: stagedURL) ?? destination
            // A replaced file keeps the old one's attributes, this among them.
            Quarantine.mark(placed)
            return placed
        }
        // `moveItem` refuses to overwrite, so if something takes the name between the
        // check and the move this goes round again rather than destroying it.
        for attempt in 1... {
            let url = DownloadPlanning.uniqueURL(
                fileName: destination.lastPathComponent,
                in: destination.deletingLastPathComponent(),
                exists: { claimed.contains($0.standardizedFileURL.path) || manager.fileExists(atPath: $0.path) }
            )
            do {
                try manager.moveItem(at: stagedURL, to: url)
                return url
            } catch CocoaError.fileWriteFileExists where attempt < 10 {
                continue
            }
        }
        return destination   // unreachable: the loop returns or throws
    }

    func discard() { try? FileManager.default.removeItem(at: folder) }
}
