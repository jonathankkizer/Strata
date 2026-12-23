import AppKit

/// Turns a name in a table into a text field for as long as it takes to change it, as in
/// the Finder: Return or clicking away keeps the new name, Escape the old one.
@MainActor
final class InlineRename: NSObject, NSTextFieldDelegate {

    private weak var field: NSTextField?
    private weak var table: NSTableView?
    private var original = ""
    private var commit: ((String) -> Bool)?

    var isActive: Bool { field != nil }

    /// `commit` returns false for a name that can't be used, which puts the old one back.
    func begin(in field: NSTextField, table: NSTableView, isFolder: Bool, commit: @escaping (String) -> Bool) {
        cancel()
        self.field = field
        self.table = table
        self.commit = commit
        original = field.stringValue
        field.isEditable = true
        field.isSelectable = true
        field.delegate = self
        field.window?.makeFirstResponder(field)
        // The part before the extension, which is nearly always what's being changed.
        let name = original as NSString
        let length = isFolder ? name.length : (name.deletingPathExtension as NSString).length
        field.currentEditor()?.selectedRange = NSRange(location: 0, length: length)
    }

    /// Puts things back without renaming, because the rows are about to be rebuilt: what's
    /// typed belongs to a row that may not be there afterwards.
    func cancel() { end(keeping: nil) }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field, notification.object as? NSTextField === field else { return }
        end(keeping: field.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        cancel()
        return true
    }

    private func end(keeping name: String?) {
        guard let field else { return }
        let commit = commit
        // Forgotten first: ending the edit below reports itself, and would come back here.
        self.field = nil
        self.commit = nil
        let wasEditing = field.currentEditor() != nil
        if name == nil { field.abortEditing() }
        field.isEditable = false
        field.isSelectable = false
        field.delegate = nil
        if wasEditing { field.window?.makeFirstResponder(table) }
        if let name, name != original, commit?(name) == true { return }
        field.stringValue = original
    }
}
