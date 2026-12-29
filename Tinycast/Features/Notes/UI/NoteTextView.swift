import AppKit
import UniformTypeIdentifiers

@MainActor
final class NoteTextView: NSTextView, InjectableTextView {
    var editorUndoManager: UndoManager?
    weak var editing: NoteTextViewEditing? {
        didSet { updateDragTypeRegistration() }
    }
    /// True during `mouseDown`'s drag loop; revealing mid-drag would shift text under the pointer.
    private(set) var isDragSelecting = false
    private(set) var isSteppingByCharacter = false

    /// Tracked here because the window still names this view first responder while it resigns.
    private var isFirstResponder = false
    private var keyObservers: [NotificationToken] = []
    private var pictureViews: [NotePictureView] = []

    private static let checkboxSlop: CGFloat = 3

    override var undoManager: UndoManager? { editorUndoManager }

    var isFocused: Bool { isFirstResponder && window?.isKeyWindow == true }

    private var rendersMarkdown: Bool { editing?.rendersMarkdown == true }

    /// One undoable replacement that reaches `textDidChange`, so autosave and restyling see it.
    @discardableResult
    func performEdit(_ plan: NoteEditPlan) -> Bool {
        breakUndoCoalescing()
        guard let textStorage, shouldChangeText(in: plan.range, replacementString: plan.replacement)
        else { return false }
        textStorage.replaceCharacters(in: plan.range, with: plan.replacement)
        didChangeText()
        setSelectedRange(plan.selection)
        breakUndoCoalescing()
        return true
    }

    func replaceUnchangedSelection(
        with text: String, source: String, range: NSRange
    ) -> Bool {
        guard isEditable, range.length > 0, string == source, selectedRange() == range else {
            return false
        }
        return performEdit(
            NoteEditPlan(
                range: range, replacement: text,
                selection: NSRange(location: range.location + (text as NSString).length, length: 0)))
    }

    func format(_ action: NoteEditAction) {
        perform(action)
    }

    func find(_ action: NSTextFinder.Action) {
        let item = NSMenuItem()
        item.tag = action.rawValue
        performTextFinderAction(item)
    }

    /// Kept as wide as what shows, so magnified text wraps instead of scrolling sideways.
    func magnify(to zoom: CGFloat) {
        guard let scrollView = enclosingScrollView else { return }
        scrollView.magnification = zoom
        setFrameSize(NSSize(width: scrollView.contentView.bounds.width, height: frame.height))
    }

    /// The frame never gets shorter than the clip view, so only the layout knows the text's height.
    func textHeight(upTo limit: CGFloat) -> CGFloat {
        guard let textLayoutManager else { return frame.height }
        var height: CGFloat = 0
        // Summed: until the next draw, the lines below an edit keep their old origins.
        textLayoutManager.enumerateTextLayoutFragments(
            from: textLayoutManager.documentRange.location, options: [.ensuresLayout]
        ) { fragment in
            height += fragment.layoutFragmentFrame.height
            return height < limit
        }
        return height + textContainerInset.height * 2
    }

    override func layout() {
        super.layout()
        layoutPictures()
    }

    /// Views, since one large fill inside a text fragment costs over 100 MB of graphics memory.
    private func layoutPictures() {
        var old = pictureViews
        pictureViews = []
        if let layout = textLayoutManager, let visible = layout.textViewportLayoutController.viewportRange {
            layout.enumerateTextLayoutFragments(from: visible.location) { fragment in
                guard fragment.rangeInElement.location.compare(visible.endLocation) == .orderedAscending
                else { return false }
                guard let block = fragment as? NoteBlockLayoutFragment,
                    case .image(let picture) = block.decoration.shape
                else { return true }
                let view: NotePictureView
                if let index = old.firstIndex(where: { $0.image === picture.image }) {
                    view = old.remove(at: index)
                } else {
                    view = NotePictureView(image: picture.image)
                    addSubview(view, positioned: .below, relativeTo: nil)
                }
                let frame = block.layoutFragmentFrame
                view.frame = CGRect(
                    origin: CGPoint(x: textContainerOrigin.x, y: textContainerOrigin.y + frame.minY),
                    size: block.shownSize(of: picture))
                view.layer?.backgroundColor = picture.image == nil ? block.decoration.fill.cgColor : nil
                pictureViews.append(view)
                return true
            }
        }
        for view in old { view.removeFromSuperview() }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard textStorage?.length == 0 else { return }
        NSAttributedString(
            string: String(localized: "Start writing…"),
            attributes: [
                .font: NoteMarkdownTypography.body,
                .foregroundColor: NSColor(Theme.Colors.textTertiary)
            ]
        ).draw(at: textContainerOrigin)
    }

    // MARK: - Keys

    override func insertNewline(_ sender: Any?) {
        guard !perform(.newline) else { return }
        super.insertNewline(sender)
    }

    override func deleteBackward(_ sender: Any?) {
        guard !perform(.deleteBackward) else { return }
        super.deleteBackward(sender)
    }

    /// The `[] ` input rule; the plan writes the space itself, so the typed one is dropped.
    override func insertText(_ string: Any, replacementRange: NSRange) {
        let caret = selectedRange()
        if string as? String == " ", caret.length == 0,
            replacementRange.location == NSNotFound || replacementRange == caret,
            perform(.typedSpace)
        {
            return
        }
        super.insertText(string, replacementRange: replacementRange)
    }

    override func moveLeft(_ sender: Any?) {
        steppingByCharacter { super.moveLeft(sender) }
    }

    override func moveRight(_ sender: Any?) {
        steppingByCharacter { super.moveRight(sender) }
    }

    override func moveBackward(_ sender: Any?) {
        steppingByCharacter { super.moveBackward(sender) }
    }

    private func steppingByCharacter(_ move: () -> Void) {
        isSteppingByCharacter = true
        defer { isSteppingByCharacter = false }
        move()
    }

    override func insertTab(_ sender: Any?) {
        guard !perform(.indent) else { return }
        super.insertTab(sender)
    }

    override func insertBacktab(_ sender: Any?) {
        guard !perform(.outdent) else { return }
        super.insertBacktab(sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if modifiers == .command || modifiers == [.command, .shift],
            ASCIIKeyboardLayout.chordKey(for: event) == "z"
        {
            guard !event.isARepeat else { return true }
            breakUndoCoalescing()
            if modifiers == .command {
                editorUndoManager?.undo()
            } else {
                editorUndoManager?.redo()
            }
            return true
        }
        guard rendersMarkdown, let action = Self.chord(for: event) else {
            return super.performKeyEquivalent(with: event)
        }
        if !event.isARepeat { perform(action) }
        return true
    }

    override func paste(_ sender: Any?) {
        guard !pasteImages(from: .general), !pasteLink(from: .general) else { return }
        super.paste(sender)
    }

    // MARK: - Images

    /// Last, so text still wins; without them AppKit disables Paste for a lone picture.
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        let types = super.readablePasteboardTypes
        guard editing?.acceptsImages == true else { return types }
        return types + [.fileURL, .png, .tiff].filter { !types.contains($0) }
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let images = Self.images(on: sender.draggingPasteboard)
        guard editing?.acceptsImages == true, !images.isEmpty else {
            return super.performDragOperation(sender)
        }
        let point = convert(sender.draggingLocation, from: nil)
        setSelectedRange(NSRange(location: characterIndexForInsertion(at: point), length: 0))
        editing?.addImages(images)
        return true
    }

    func pasteImages(from pasteboard: NSPasteboard) -> Bool {
        guard let editing, editing.acceptsImages else { return false }
        let images = Self.images(on: pasteboard)
        guard !images.isEmpty else { return false }
        editing.addImages(images)
        return true
    }

    /// Image files, or a lone picture; a copy that also carries text, as a spreadsheet's does, is text.
    private static func images(on pasteboard: NSPasteboard) -> [NotesRepository.ImageSource] {
        let files = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [
                .urlReadingFileURLsOnly: true,
                .urlReadingContentsConformToTypes: [UTType.image.identifier]
            ])
        if let files = files as? [URL], !files.isEmpty { return files.map { .file($0) } }
        guard pasteboard.string(forType: .string) == nil,
            let data = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff)
        else { return [] }
        return [.data(data)]
    }

    /// Each on a line of its own, with the caret on the next one so the pictures show at once.
    func insertImages(_ destinations: [String]) {
        let text = string as NSString
        let range = selectedRange()
        let isLineBreak = { (index: Int) in text.character(at: index) == 0x0A }
        let opening = range.location > 0 && !isLineBreak(range.location - 1) ? "\n" : ""
        let links = destinations.map { "![](\($0))" }.joined(separator: "\n")
        let replacement = opening + links + "\n"
        performEdit(
            NoteEditPlan(
                range: range, replacement: replacement,
                selection: NSRange(location: range.location + replacement.utf16.count, length: 0)))
        scrollRangeToVisible(selectedRange())
    }

    /// Pasting a lone URL over selected text makes a link; anything else pastes as plain text.
    func pasteLink(from pasteboard: NSPasteboard) -> Bool {
        guard let string = pasteboard.string(forType: .string) else { return false }
        return perform(.pasteURL(string))
    }

    @discardableResult
    private func perform(_ action: NoteEditAction) -> Bool {
        guard let editing, editing.rendersMarkdown, !hasMarkedText() else { return false }
        let plan = NoteMarkdownEditing.plan(
            action, source: string, selection: selectedRange(), markdown: editing.markdown)
        guard let plan else { return false }
        performEdit(plan)
        return true
    }

    /// The digit key codes, stated here so a local chord needs no Carbon.
    private enum DigitKey {
        static let zero: UInt16 = 0x1D
        static let one: UInt16 = 0x12
        static let two: UInt16 = 0x13
        static let three: UInt16 = 0x14
        static let seven: UInt16 = 0x1A
        static let eight: UInt16 = 0x1C
        static let nine: UInt16 = 0x19
    }

    /// Digits match by key code, since shifted and optioned digits vary by keyboard layout.
    private static func chord(for event: NSEvent) -> NoteEditAction? {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = ASCIIKeyboardLayout.chordKey(for: event)
        switch modifiers {
        case [.command]:
            switch key {
            case "b": return .toggleInline(.bold)
            case "i": return .toggleInline(.italic)
            case "e": return .toggleInline(.code)
            default: return nil
            }
        case [.command, .shift]:
            if key == "x" { return .toggleInline(.strikethrough) }
            if key == "b" { return .toggleQuote }
            if key == "k" { return .toggleLink }
            switch event.keyCode {
            case DigitKey.seven: return .toggleList(.ordered)
            case DigitKey.eight: return .toggleList(.bullet)
            case DigitKey.nine: return .toggleList(.task)
            default: return nil
            }
        case [.command, .option]:
            if key == "c" { return .toggleCodeBlock }
            switch event.keyCode {
            case DigitKey.one: return .setHeading(level: 1)
            case DigitKey.two: return .setHeading(level: 2)
            case DigitKey.three: return .setHeading(level: 3)
            case DigitKey.zero: return .setHeading(level: 0)
            default: return nil
            }
        default:
            return nil
        }
    }

    // MARK: - Mouse

    override func mouseDown(with event: NSEvent) {
        guard rendersMarkdown else { return super.mouseDown(with: event) }
        guard !toggleTask(atContainerPoint: containerPoint(for: event)) else { return }
        isDragSelecting = true
        super.mouseDown(with: event)
        isDragSelecting = false
        editing?.dragSelectionEnded()
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard rendersMarkdown, checkboxLine(atContainerPoint: containerPoint(for: event)) != nil else {
            return
        }
        NSCursor.arrow.set()
    }

    /// Toggles the task whose drawn box is under the point, leaving the caret where it was.
    func toggleTask(atContainerPoint point: CGPoint) -> Bool {
        guard let lineIndex = checkboxLine(atContainerPoint: point) else { return false }
        return perform(.toggleTask(lineIndex: lineIndex))
    }

    /// The source offset of the link edge a click landed on, when it is within a glyph's outer 30%.
    func linkEdge(ofLinkAt characterIndex: Int, clickedAt point: CGPoint) -> Int? {
        guard let storage = textStorage, characterIndex < storage.length else { return nil }
        var link = NSRange()
        let whole = NSRange(location: 0, length: storage.length)
        guard storage.attribute(.link, at: characterIndex, longestEffectiveRange: &link, in: whole) != nil,
            link.length > 0
        else { return nil }
        let edgeFraction: CGFloat = 0.3
        if let first = glyphFrame(at: link.location), first.minY <= point.y, point.y <= first.maxY,
            point.x <= first.minX + first.width * edgeFraction
        {
            return link.location
        }
        if let last = glyphFrame(at: NSMaxRange(link) - 1), last.minY <= point.y, point.y <= last.maxY,
            point.x >= last.maxX - last.width * edgeFraction
        {
            return NSMaxRange(link)
        }
        return nil
    }

    func containerPoint(for event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil)
        return CGPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
    }

    private func checkboxLine(atContainerPoint point: CGPoint) -> Int? {
        guard let editing, let content = textContentStorage,
            let fragment = textLayoutManager?.textLayoutFragment(for: point) as? NoteBlockLayoutFragment,
            case .task(let level, _) = fragment.decoration.shape
        else { return nil }
        let firstLine = fragment.firstLine
        let box = NoteCheckboxGeometry.rect(
            level: level, firstLineHeight: firstLine.height,
            bodyPointSize: fragment.decoration.bodyPointSize
        ).offsetBy(dx: 0, dy: fragment.layoutFragmentFrame.minY + firstLine.minY)
        guard box.insetBy(dx: -Self.checkboxSlop, dy: -Self.checkboxSlop).contains(point) else { return nil }
        let start = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
        return editing.markdown.lineIndex(at: start)
    }

    private func glyphFrame(at characterIndex: Int) -> CGRect? {
        guard let layout = textLayoutManager, let content = textContentStorage,
            let start = content.location(content.documentRange.location, offsetBy: characterIndex),
            let end = content.location(start, offsetBy: 1),
            let range = NSTextRange(location: start, end: end)
        else { return nil }
        var frame: CGRect?
        layout.enumerateTextSegments(in: range, type: .standard, options: []) { _, segment, _, _ in
            frame = segment
            return false
        }
        return frame
    }

    // MARK: - Focus and appearance

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        isFirstResponder = true
        editing?.focusChanged()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        isFirstResponder = false
        editing?.focusChanged()
        return true
    }

    /// The panel keeps its first responder while another app is active, so key state is focus too.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        keyObservers = []
        guard let window else { return }
        let center = NotificationCenter.default
        keyObservers = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map { name in
            let token = center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.editing?.focusChanged() }
            }
            return NotificationToken(token, center: center)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        editing?.appearanceChanged()
    }
}

/// One picture, or the fill that holds its place while it loads. Clicks go to the text under it.
final class NotePictureView: NSView {
    let image: CGImage?

    init(image: CGImage?) {
        self.image = image
        super.init(frame: .zero)
        wantsLayer = true
        layer?.contents = image
        layer?.cornerRadius = Theme.Radius.menu
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var wantsUpdateLayer: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
