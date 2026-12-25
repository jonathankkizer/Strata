import AppKit

/// Help ▸ What's New in Strata: the release notes of this version and those before it, from
/// the copy that ships in the app.
@MainActor
final class ReleaseNotesWindowController: NSWindowController {

    static let shared = ReleaseNotesWindowController()

    let textView: NSTextView

    init() {
        let scroll = NSTextView.scrollableTextView()
        textView = scroll.documentView as! NSTextView
        textView.isEditable = false
        textView.textContainerInset = NSSize(width: 22, height: 20)
        textView.setAccessibilityLabel(String(localized: "Release notes"))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true
        )
        window.title = String(localized: "What\u{2019}s New in Strata")
        window.contentView = scroll
        window.contentMinSize = NSSize(width: 380, height: 300)
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.center()
        super.init(window: window)
        let url = Bundle.main.url(forResource: "CHANGELOG", withExtension: "md")
        let markdown = url.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        textView.textStorage?.setAttributedString(ReleaseNotes.render(markdown))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// CHANGELOG.md as text. It's only ever headings, bullets and paragraphs, a line to each.
enum ReleaseNotes {

    static func render(_ markdown: String) -> NSAttributedString {
        let text = NSMutableAttributedString()
        for line in markdown.split(separator: "\n") {
            let style = NSMutableParagraphStyle()
            let body: Substring
            var font = NSFont.systemFont(ofSize: 13)
            var prefix = ""
            if line.hasPrefix("## ") {
                body = line.dropFirst(3)
                font = .systemFont(ofSize: 20, weight: .bold)
                style.paragraphSpacingBefore = text.length == 0 ? 0 : 26
                style.paragraphSpacing = 4
            } else if line.hasPrefix("### ") {
                body = line.dropFirst(4)
                font = .systemFont(ofSize: 13, weight: .semibold)
                style.paragraphSpacingBefore = 10
                style.paragraphSpacing = 4
            } else if line.hasPrefix("- ") {
                body = line.dropFirst(2)
                prefix = "\u{2022}\t"
                style.tabStops = [NSTextTab(textAlignment: .natural, location: 14)]
                style.headIndent = 14
                style.paragraphSpacing = 5
            } else {
                body = line
                style.paragraphSpacing = 6
            }
            let start = text.length
            text.append(NSAttributedString(string: prefix, attributes: [.font: font]))
            text.append(inline(String(body), font: font))
            text.append(NSAttributedString(string: "\n", attributes: [.font: font]))
            text.addAttributes([.paragraphStyle: style, .foregroundColor: NSColor.labelColor], range: NSRange(location: start, length: text.length - start))
        }
        return text
    }

    /// Bold, italic, code and links. Foundation marks a run as one of those without
    /// choosing a font for it, and a text view draws only what has one.
    private static func inline(_ markdown: String, font: NSFont) -> NSAttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard let parsed = try? AttributedString(markdown: markdown, options: options) else {
            return NSAttributedString(string: markdown, attributes: [.font: font])
        }
        let text = NSMutableAttributedString()
        for run in parsed.runs {
            let intent = run.inlinePresentationIntent ?? []
            var runFont = intent.contains(.code) ? NSFont.monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular) : font
            if intent.contains(.stronglyEmphasized) { runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .boldFontMask) }
            if intent.contains(.emphasized) { runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .italicFontMask) }
            var attributes: [NSAttributedString.Key: Any] = [.font: runFont]
            if let link = run.link, link.scheme?.lowercased() == "https" { attributes[.link] = link }
            text.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
        }
        return text
    }
}
