import Foundation
import UniformTypeIdentifiers

struct PlannedUpload: PlannedWrite {
    let url: URL
    var key: String
    var plan: UploadPlan
    let contentType: String?
    /// The key prefix of the dropped folder this came from; nil for a loose file.
    var root: String?

    var replacesExisting: Bool {
        get { plan.replacesExisting }
        set { plan.replacesExisting = newValue }
    }
}

/// What a folder upload leaves out, so that it can say so. A backup that quietly misses
/// files is worse than one that fails.
struct SkippedFiles: Sendable, Equatable {
    /// Names starting with a dot, or hidden in the Finder. A hidden folder counts once,
    /// whatever is in it.
    var hidden: [String] = []
    /// Folders that couldn't be opened, and links to something that isn't there.
    var unreadable: [String] = []
    /// Links to somewhere outside the folder.
    var outside: [String] = []

    var count: Int { hidden.count + unreadable.count + outside.count }
    var isEmpty: Bool { count == 0 }

    var explanation: String {
        func line(_ names: [String], _ reason: String) -> String? {
            guard !names.isEmpty else { return nil }
            let shown = names.sorted().prefix(3).joined(separator: ", ")
            return names.count > 3
                ? String(localized: "\(reason): \(shown) and \(names.count - 3) more")
                : String(localized: "\(reason): \(shown)")
        }
        return [
            line(hidden, String(localized: "Hidden")),
            line(unreadable, String(localized: "Can\u{2019}t be read")),
            line(outside, String(localized: "Links to somewhere else")),
        ].compactMap(\.self).joined(separator: "\n")
    }
}

/// Expands dropped or chosen URLs into per-file uploads. Regular files map
/// directly; directories are walked recursively with hidden files skipped, each
/// file keyed under the directory's own name. Results are sorted by key so the
/// queue order is deterministic.
enum UploadPlanning {
    nonisolated static func expand(urls: [URL], prefix: String, target: UploadTarget) -> [PlannedUpload] {
        survey(urls: urls, prefix: prefix, target: target).planned
    }

    /// The Finder's own litter, in nearly every folder anyone has opened. Nobody misses
    /// it, and mentioning it would mean asking every time.
    private static let litter: Set<String> = [".DS_Store", ".localized", "Icon\r"]

    nonisolated static func survey(
        urls: [URL], prefix: String, target: UploadTarget
    ) -> (planned: [PlannedUpload], skipped: SkippedFiles) {
        var results: [PlannedUpload] = []
        var skipped = SkippedFiles()

        for url in urls {
            // Facts about a symlink come from what it leads to, since that's what's sent;
            // asked directly, it's a tiny file whose size is the length of a path. The
            // name in the bucket is still the link's own.
            let actual = url.resolvingSymlinksInPath()
            let resourceValues = try? actual.resourceValues(forKeys: [.isDirectoryKey])
            let isDirectory = resourceValues?.isDirectory ?? false

            if isDirectory {
                // Resolve symlinks on both ends before computing relative paths:
                // enumerated URLs can come back resolved (e.g. /private/var) while
                // the dropped URL isn't (/var), which would misalign the paths.
                let basePath = actual.path + "/"
                guard let enumerator = FileManager.default.enumerator(
                    at: actual,
                    includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .isHiddenKey],
                    errorHandler: { failed, _ in
                        skipped.unreadable.append(failed.lastPathComponent)
                        return true
                    }
                ) else {
                    skipped.unreadable.append(url.lastPathComponent)
                    continue
                }

                for case let fileURL as URL in enumerator {
                    let name = fileURL.lastPathComponent
                    if name.hasPrefix(".") || (try? fileURL.resourceValues(forKeys: [.isHiddenKey]))?.isHidden == true {
                        enumerator.skipDescendants()
                        if !litter.contains(name) { skipped.hidden.append(name) }
                        continue
                    }
                    let resolved = fileURL.resolvingSymlinksInPath()
                    guard FileManager.default.fileExists(atPath: resolved.path),
                          let values = try? resolved.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]) else {
                        skipped.unreadable.append(name)
                        continue
                    }
                    let isInside = (resolved.path + "/").hasPrefix(basePath)
                    if values.isDirectory == true {
                        // A link to a folder is skipped: inside the tree, its files are
                        // already here.
                        if !isInside { skipped.outside.append(name) }
                        continue
                    }

                    // The key comes from where the file sits in the tree, with only its
                    // directory resolved (for /var vs /private/var). Resolving the file
                    // itself keyed a symlink by its target's path: the link's own name
                    // was lost, and the target was uploaded twice under one key.
                    let sitePath = fileURL.deletingLastPathComponent().resolvingSymlinksInPath().path
                        + "/" + fileURL.lastPathComponent
                    guard sitePath.hasPrefix(basePath), isInside else {
                        skipped.outside.append(name)
                        continue
                    }
                    let relativePath = String(sitePath.dropFirst(basePath.count))
                    let key = prefix + url.lastPathComponent + "/" + relativePath
                    let size = values.fileSize.map(Int64.init) ?? 0
                    let contentType = UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType
                    results.append(PlannedUpload(
                        url: fileURL,
                        key: key,
                        plan: UploadPlan(byteCount: size, target: target),
                        contentType: contentType,
                        root: prefix + url.lastPathComponent + "/"
                    ))
                }
            } else {
                let fileValues = try? actual.resourceValues(forKeys: [.fileSizeKey])
                let size = fileValues?.fileSize.map(Int64.init) ?? 0
                let contentType = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
                results.append(PlannedUpload(
                    url: url,
                    key: prefix + url.lastPathComponent,
                    plan: UploadPlan(byteCount: size, target: target),
                    contentType: contentType
                ))
            }
        }

        return (results.sorted { $0.key < $1.key }, skipped)
    }
}
