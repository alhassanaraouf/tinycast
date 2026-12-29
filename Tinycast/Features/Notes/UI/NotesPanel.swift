import AppKit
import Carbon.HIToolbox

/// Editor and switcher differ only in style mask and chords, so one panel serves both.
final class NotesPanel: NSPanel, AnimatedPanel {
    var onEscape: (() -> Void)?
    /// ⌘⌫ is keyed separately: only its key code survives every keyboard layout.
    var onDeleteChord: (() -> Bool)?
    /// The ⌘-letter chords this window claims, by lowercased character.
    var commandChords: [String: () -> Void] = [:]
    /// This window's own commands; false leaves the event to the chords below.
    var onCommand: ((NoteCommand) -> Bool)?
    /// False for the heading menu, so the editor keeps its caret, reveal and chords beneath it.
    var acceptsKey = true
    var onMouseDown: (() -> Void)?
    /// The system title bar runs its own double-click action, so the band claims it before AppKit.
    var claimsTitleBarDoubleClick: ((NSEvent) -> Bool)?

    private let acceptsMain: Bool

    init(content: NSView, size: CGSize, styleMask: NSWindow.StyleMask, acceptsMain: Bool) {
        self.acceptsMain = acceptsMain
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: styleMask.union([.fullSizeContentView, .nonactivatingPanel]),
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        allowsToolTipsWhenApplicationIsInactive = true
        hidesOnDeactivate = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isMovableByWindowBackground = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        followMotion()
        isReleasedWhenClosed = false
        isRestorable = false
        contentView = content
    }

    /// The main menu is offered chords first, so this is the fallback for a non-activating panel.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        guard !event.isARepeat else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if let command = NoteCommand(event: event), onCommand?(command) == true { return true }
        guard modifiers == .command else { return false }
        if Int(event.keyCode) == kVK_Delete { return onDeleteChord?() == true }
        guard let key = ASCIIKeyboardLayout.chordKey(for: event), let chord = commandChords[String(key)]
        else { return false }
        chord()
        return true
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .rightMouseDown { onMouseDown?() }
        if event.type == .leftMouseDown, event.clickCount == 2,
            claimsTitleBarDoubleClick?(event) == true
        {
            return
        }
        // The search and rename fields own Escape while they are editing.
        guard event.type == .keyDown, Int(event.keyCode) == kVK_Escape, !event.isARepeat,
            (firstResponder as? NSTextView)?.isFieldEditor != true
        else {
            super.sendEvent(event)
            return
        }
        onEscape?()
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    static var refusesInheritedKey = false

    override var canBecomeKey: Bool { acceptsKey && !Self.refusesInheritedKey }
    override var canBecomeMain: Bool { acceptsMain }
}

extension NoteCommand {
    @MainActor init?(event: NSEvent) {
        let modifiers = event.modifierFlags
        guard !modifiers.isDisjoint(with: [.command, .control]),
            let key = ASCIIKeyboardLayout.chordKey(for: event)
        else { return nil }
        // Plus is Shift-equals on some layouts and a key of its own on others; both zoom in.
        let isPlus = key == "+" || event.charactersIgnoringModifiers == "+"
        self.init(
            chord: Chord(
                key: isPlus ? "=" : key, command: modifiers.contains(.command),
                control: modifiers.contains(.control), option: modifiers.contains(.option),
                shift: !isPlus && modifiers.contains(.shift)))
    }
}
