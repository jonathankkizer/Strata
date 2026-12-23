import AppKit

/// Spring-loading for a table: hold a drag over a folder and it opens, so a file can be
/// dropped somewhere further in without letting go of it.
///
/// AppKit runs the timer for a whole view rather than for each row. Coming onto a new row
/// has to start it again, or passing down a list would open whichever row the pointer
/// happened to be over when the first one's time was up. Saying no once, on every change of
/// row, is what restarts it.
@MainActor
struct SpringLoadedRow {
    var canOpen: (Int) -> Bool = { _ in false }
    var onOpen: (Int) -> Void = { _ in }
    private var row = -1

    mutating func options(over newRow: Int) -> NSSpringLoadingOptions {
        guard newRow == row else {
            row = newRow
            return .disabled
        }
        return row >= 0 && canOpen(row) ? .enabled : .disabled
    }

    mutating func leave() { row = -1 }

    func open() {
        if row >= 0, canOpen(row) { onOpen(row) }
    }
}
