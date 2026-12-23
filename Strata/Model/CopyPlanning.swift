import Foundation

/// Something about to be written to a key that may be taken: an upload or a copy.
protocol PlannedWrite: Sendable {
    var key: String { get set }
    /// The key prefix of the folder this came with; nil for something loose.
    var root: String? { get }
    var replacesExisting: Bool { get set }
}

/// One object to copy, and the key it's going to.
struct PlannedCopy: PlannedWrite {
    let source: StorageObject
    var key: String
    var root: String?
    var replacesExisting = false
}

/// Works out which objects a copy or rename really touches. A folder is only a prefix, so
/// it's every key beneath it.
enum CopyPlanning {

    enum Problem: Error, Equatable {
        /// `logs/` into `logs/old/`: each copy would be under the thing being copied.
        case intoItself(String)
        /// Folders in a Data Lake account are real directories, which can't be recreated by
        /// copying what's in them.
        case dataLake
    }

    /// `logs/2026/a.csv` → `logs/2026/`; `logs/2026/` → `logs/`.
    static func parent(of key: String) -> String {
        let trimmed = key.hasSuffix("/") ? key.dropLast() : key[...]
        return trimmed.lastIndex(of: "/").map { String(trimmed[...$0]) } ?? ""
    }

    /// `logs/2026/` → `2026`.
    static func name(of key: String) -> String {
        let trimmed = key.hasSuffix("/") ? key.dropLast() : key[...]
        return trimmed.lastIndex(of: "/").map { String(trimmed[trimmed.index(after: $0)...]) } ?? String(trimmed)
    }

    /// Copies of `selection` into the folder `destination`, each keeping its name. `contents`
    /// is what's under each selected folder.
    static func plan(
        _ selection: [StorageObject],
        contents: [String: [StorageObject]],
        into destination: String,
        inSameContainer: Bool
    ) throws(Problem) -> [PlannedCopy] {
        var planned: [PlannedCopy] = []
        for item in selection {
            guard item.isPrefix else {
                planned.append(PlannedCopy(source: item, key: destination + name(of: item.key)))
                continue
            }
            if inSameContainer, destination.hasPrefix(item.key) { throw .intoItself(name(of: item.key)) }
            let root = destination + name(of: item.key) + "/"
            planned += withoutDirectories(contents[item.key] ?? [])
                .map { PlannedCopy(source: $0, key: root + $0.key.dropFirst(item.key.count), root: root) }
        }
        return planned.sorted { $0.key < $1.key }
    }

    /// Everything under `folder`, moved to `newFolder`.
    static func rename(_ contents: [StorageObject], from folder: String, to newFolder: String) throws(Problem) -> [PlannedCopy] {
        guard directories(in: contents).isEmpty else { throw .dataLake }
        return contents.map { PlannedCopy(source: $0, key: newFolder + $0.key.dropFirst(folder.count), root: newFolder) }
    }

    /// Entries that stand for a real directory in a Data Lake account: empty, no slash at
    /// the end, and with something listed inside them.
    static func directories(in contents: [StorageObject]) -> Set<String> {
        var parents = Set<String>()
        for object in contents {
            var folder = parent(of: object.key)
            while !folder.isEmpty, parents.insert(String(folder.dropLast())).inserted { folder = parent(of: folder) }
        }
        return Set(contents.lazy.filter { $0.size == 0 && !$0.key.hasSuffix("/") && parents.contains($0.key) }.map(\.key))
    }

    private static func withoutDirectories(_ contents: [StorageObject]) -> [StorageObject] {
        let directories = directories(in: contents)
        return directories.isEmpty ? contents : contents.filter { !directories.contains($0.key) }
    }

    /// Why a name can't be used, or nil when it can.
    static func problem(withName name: String) -> String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return String(localized: "Enter a name.") }
        if name.contains("/") { return String(localized: "Names can\u{2019}t include a slash. It\u{2019}s what separates one folder from the next.") }
        if name == "." || name == ".." { return String(localized: "\u{201C}\(name)\u{201D} means something else in a path. Choose a different name.") }
        if name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) { return String(localized: "Names can\u{2019}t include line breaks or control characters.") }
        if name.utf8.count > 1000 { return String(localized: "That name is too long.") }
        return nil
    }
}
