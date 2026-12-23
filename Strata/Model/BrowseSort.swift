import Foundation

/// A sort field for the browser. Raw values match the list view's column
/// identifiers so NSTableView sort descriptors map directly. "Kind" is the Finder-style
/// description of the object's type; "Tier" is the storage tier or class.
enum SortKey: String, CaseIterable, Sendable {
    case name
    case kind
    case dateModified = "modified"
    case size
    case tier

    var displayName: String {
        switch self {
        case .name: return String(localized: "Name")
        case .kind: return String(localized: "Kind")
        case .dateModified: return String(localized: "Date Modified")
        case .size: return String(localized: "Size")
        case .tier: return String(localized: "Tier")
        }
    }
}

/// The current sort field and direction.
struct BrowseSort: Equatable, Sendable {
    var key: SortKey = .name
    var ascending: Bool = true

    /// Orders two objects for this sort, with folders always kept before blobs.
    ///
    /// A strict ordering, as `sort(by:)` requires: two items that tie on the sort field
    /// are never "in order" both ways round. Negating the ascending answer for a
    /// descending sort broke that (it said yes for equal items), which scrambled rows
    /// of equal size or date. Ties fall back to the name, then the raw key, so equal
    /// rows also keep a stable, Finder-like order.
    func areInOrder(_ lhs: StorageObject, _ rhs: StorageObject) -> Bool {
        if lhs.isPrefix != rhs.isPrefix { return lhs.isPrefix }
        let primary = compare(lhs, rhs)
        if primary != .orderedSame {
            return ascending ? primary == .orderedAscending : primary == .orderedDescending
        }
        let byName = Self.compareNames(lhs, rhs)
        if byName != .orderedSame { return byName == .orderedAscending }
        return lhs.key < rhs.key
    }

    private func compare(_ lhs: StorageObject, _ rhs: StorageObject) -> ComparisonResult {
        switch key {
        case .name:
            return Self.compareNames(lhs, rhs)
        case .kind:
            return lhs.kindDescription.localizedStandardCompare(rhs.kindDescription)
        case .dateModified:
            return Self.compare(lhs.lastModified ?? .distantPast, rhs.lastModified ?? .distantPast)
        case .size:
            return Self.compare(lhs.size, rhs.size)
        case .tier:
            return (lhs.storageClass ?? "").localizedStandardCompare(rhs.storageClass ?? "")
        }
    }

    /// Folders are compared without their closing slash, which is punctuation rather than
    /// part of the name: with it, "logs/" sorted after "logs-old/".
    private static func compareNames(_ lhs: StorageObject, _ rhs: StorageObject) -> ComparisonResult {
        guard lhs.isPrefix, rhs.isPrefix else { return lhs.key.localizedStandardCompare(rhs.key) }
        return String(lhs.key.dropLast()).localizedStandardCompare(String(rhs.key.dropLast()))
    }

    /// Sorted copy, made off the main thread: a hundred thousand names take a while.
    func sorting(_ objects: [StorageObject]) async -> [StorageObject] {
        await Task.detached(priority: .userInitiated) { objects.sorted(by: areInOrder) }.value
    }

    private static func compare<T: Comparable>(_ lhs: T, _ rhs: T) -> ComparisonResult {
        lhs < rhs ? .orderedAscending : (lhs > rhs ? .orderedDescending : .orderedSame)
    }

    /// Merges a newly arrived, unsorted page into rows already in this order. Sorting
    /// the page and merging is linear in the rows held, where re-sorting everything on
    /// each of a hundred pages would not be.
    func merging(_ page: [StorageObject], into sorted: [StorageObject]) -> [StorageObject] {
        let incoming = page.sorted(by: areInOrder)
        var merged: [StorageObject] = []
        merged.reserveCapacity(sorted.count + incoming.count)
        var i = sorted.startIndex, j = incoming.startIndex
        while i < sorted.endIndex, j < incoming.endIndex {
            if areInOrder(incoming[j], sorted[i]) {
                merged.append(incoming[j]); j += 1
            } else {
                merged.append(sorted[i]); i += 1
            }
        }
        merged.append(contentsOf: sorted[i...])
        merged.append(contentsOf: incoming[j...])
        return merged
    }
}
