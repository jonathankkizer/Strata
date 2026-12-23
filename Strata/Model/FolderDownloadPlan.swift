import Foundation

/// Where everything under a folder goes on disk.
///
/// Keys are whatever somebody else chose to write, and this turns them into paths. A key
/// like `logs/../../.zshrc` is legal in a bucket; followed literally it would write outside
/// the folder being downloaded.
struct FolderDownloadPlan: Sendable {
    /// Folders to make, relative to the top one, parents first.
    var folders: [String] = []
    var files: [(object: StorageObject, path: String)] = []

    init(_ contents: [StorageObject], under prefix: String) {
        let directories = CopyPlanning.directories(in: contents)
        var known = Set<String>()
        // The startup disk ignores case, so `Data` the file would collide with `data/`.
        func addFolder(_ segments: ArraySlice<String>) {
            guard !segments.isEmpty, !known.contains(segments.joined(separator: "/").lowercased()) else { return }
            addFolder(segments.dropLast())
            known.insert(segments.joined(separator: "/").lowercased())
            folders.append(segments.joined(separator: "/"))
        }

        var pending: [(StorageObject, [String])] = []
        for object in contents where object.key.hasPrefix(prefix) && object.key != prefix {
            var segments = object.key.dropFirst(prefix.count)
                .split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            let isFolder = segments.last == "" || directories.contains(object.key)
            if segments.last == "" { segments.removeLast() }
            let safe = segments.map(Self.safe)
            if isFolder, object.size == 0 {
                addFolder(safe[...])
            } else {
                addFolder(safe.dropLast())
                pending.append((object, safe))
            }
        }
        for (object, segments) in pending {
            var path = segments.joined(separator: "/")
            // An object and a folder can share a name in a bucket, and can't on a disk.
            if known.contains(path.lowercased()) {
                let taken = DownloadPlanning.uniqueURL(fileName: segments.last ?? "Untitled", in: URL(fileURLWithPath: "/")) { url in
                    known.contains((segments.dropLast() + [url.lastPathComponent]).joined(separator: "/").lowercased())
                }
                path = (segments.dropLast() + [taken.lastPathComponent]).joined(separator: "/")
            }
            files.append((object, path))
        }
    }

    /// One part of a key as the name of a file or folder. Nothing that would climb out of
    /// the folder, or vanish from the path.
    static func safe(_ segment: String) -> String {
        switch segment {
        case "": return "_"
        case ".": return "_"
        case "..": return "__"
        default: return segment.replacingOccurrences(of: "\0", with: "_")
        }
    }

    var byteCount: Int64 { files.reduce(0) { $0 + $1.object.size } }
}
