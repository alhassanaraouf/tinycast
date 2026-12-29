import AppKit

/// Draws a note as the editor renders it, in Light whatever the app shows.
@MainActor
enum NotePDF {
    private static let pageWidth: CGFloat = 520
    private static let margin: CGFloat = 36

    // ponytail: one tall page, as NotesFloat makes; paginate if people print these.
    static func data(source: String, imageDirectory: URL? = nil) async -> Data? {
        // A last line without a terminator would vanish along with the syntax that is all it holds.
        let source = source.hasSuffix("\n") ? source : source + "\n"
        let input = NoteEditorInput(id: NoteID(rawValue: ""), source: source, epoch: 0)
        let editor = NoteEditorView(
            input: input, rendersMarkdown: true, onSourceChange: { _ in },
            onCharacterCountChange: { _, _ in }, onFormattingChange: { _, _ in }, onReady: { _ in },
            imageDirectory: imageDirectory)
        let coordinator = editor.makeCoordinator()
        let textView = NoteTextView(usingTextLayoutManager: true)
        NoteEditorView.configure(textView)
        textView.appearance = NSAppearance(named: .aqua)
        textView.textContainerInset = .zero
        textView.setFrameSize(NSSize(width: pageWidth - margin * 2, height: 1))
        coordinator.textView = textView
        coordinator.install(input, resetUndo: false)
        await coordinator.renderer.loadImages()
        // The styler caches colours for one appearance, and the open note may be using the other.
        defer { NoteMarkdownStyler.invalidateColors() }
        guard let layout = textView.textLayoutManager, let storage = textView.textStorage else { return nil }
        removeHiddenSyntax(from: storage)

        var fragments: [NSTextLayoutFragment] = []
        layout.enumerateTextLayoutFragments(
            from: layout.documentRange.location, options: [.ensuresLayout]
        ) { fragment in
            fragments.append(fragment)
            return true
        }
        let height = fragments.reduce(margin * 2) { $0 + $1.layoutFragmentFrame.height }
        var page = CGRect(x: 0, y: 0, width: pageWidth, height: height)
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data),
            let context = CGContext(consumer: consumer, mediaBox: &page, nil)
        else { return nil }
        context.beginPDFPage(nil)
        context.translateBy(x: 0, y: height)
        context.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        textView.effectiveAppearance.performAsCurrentDrawingAppearance {
            var top = margin
            for fragment in fragments {
                let frame = fragment.layoutFragmentFrame
                (fragment as? NoteBlockLayoutFragment)?.drawsPictures = true
                fragment.draw(at: CGPoint(x: margin + frame.minX, y: top), in: context)
                top += frame.height
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    /// The editor hides syntax by drawing it clear, which a PDF would still select and copy.
    private static func removeHiddenSyntax(from storage: NSTextStorage) {
        // Without its delegate the storage keeps the finished styling instead of parsing again.
        storage.delegate = nil
        var hidden: [NSRange] = []
        storage.enumerateAttribute(
            .foregroundColor, in: NSRange(location: 0, length: storage.length)
        ) { color, range, _ in
            if color as? NSColor == .clear { hidden.append(range) }
        }
        storage.beginEditing()
        for range in hidden.reversed() {
            let text = storage.mutableString.substring(with: range)
            // A line's terminator carries its height and decoration, so it stays.
            for part in text.ranges(of: /[^\r\n]+/).reversed() {
                let part = NSRange(part, in: text)
                storage.deleteCharacters(
                    in: NSRange(location: range.location + part.location, length: part.length))
            }
        }
        storage.endEditing()
    }
}
