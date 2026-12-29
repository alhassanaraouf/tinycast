import AppKit
import SwiftUI

/// The ⌘K menu of the note window and the notes list, in the palette's own `MenuPanel` and rebuilt for every presentation.
@MainActor
final class NoteActionMenuWindowController {
    private unowned let coordinator: NotesCoordinator
    private var panel: MenuPanel?
    private var commands: [NoteCommand] = []
    private var perform: ((NoteCommand) -> Void)?

    init(coordinator: NotesCoordinator) {
        self.coordinator = coordinator
    }

    var isPresented: Bool { panel != nil }

    func show(
        _ commands: [NoteCommand], header: String? = nil, under host: NSWindow,
        perform: @escaping (NoteCommand) -> Void
    ) {
        hide()
        self.commands = commands
        self.perform = perform
        let state = NoteActionMenuState(
            header: header,
            items: commands.enumerated().map { index, command in
                PopoverMenuItem(
                    title: command.title, icon: .symbol(command.symbol),
                    startsSection: index > 0 && command.startsSection,
                    shortcut: command.chord?.label, isDestructive: command == .trash,
                    isCurrent: coordinator.isOn(command)
                ) { [weak self] in self?.run(command) }
            },
            visibleRows: Self.visibleRows(
                in: menuArea(under: host).height, hasHeader: header != nil))
        let panel = MenuPanel()
        let hosting = NSHostingView(
            rootView: NoteActionMenuView(state: state) { [weak self] in self?.resize(to: $0) }
                .motionScope())
        hosting.sizingOptions = []
        panel.contentView = hosting
        panel.sharingType = host.sharingType
        panel.paletteState = state.palette
        panel.onKeyDown = { [weak self, weak state] event in
            guard let self, let state else { return false }
            return handleKey(event, state: state)
        }
        panel.onResignKey = { [weak self, weak host] _ in
            guard let self else { return }
            hide()
            coordinator.actionMenuDismissed(leaving: host)
        }
        self.panel = panel
        // Opened by click it lands under the pointer, which chose no row of it.
        state.palette.disarmHoverHighlight(pointerAt: NSEvent.mouseLocation)
        host.addChildWindow(panel, ordered: .above)
        // Only a first layout can measure the menu; its report replaces this at the same top edge.
        resize(to: Theme.Size.noteActionMenu)
        hosting.layoutSubtreeIfNeeded()
        panel.makeKeyAndOrderFront(nil)
        panel.invalidateShadow()
        Self.focusSearch(in: panel)
        // SwiftUI settles its own focus a turn later, so the field is seated again after that.
        Task { [weak self, weak panel] in
            await Task.yield()
            guard let panel, self?.panel === panel else { return }
            Self.focusSearch(in: panel)
        }
    }

    /// With keyboard navigation on, macOS starts a window on its first button, not the field.
    static func focusSearch(in panel: NSWindow) {
        func field(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            return view.subviews.lazy.compactMap(field(in:)).first
        }
        guard let field = panel.contentView.flatMap(field(in:)), field.currentEditor() == nil else { return }
        panel.makeFirstResponder(field)
        // Focusing selects the text, and the next key would replace a filter already typed.
        field.currentEditor()?.selectedRange = NSRange(location: field.stringValue.utf16.count, length: 0)
    }

    /// How many rows `PopoverMenu` can show in `height` beside its search row, insets and header.
    static func visibleRows(in height: CGFloat, hasHeader: Bool) -> CGFloat {
        let search = Theme.Size.menuRowHeight + Theme.Spacing.xxs + 1
        let header = Theme.Size.menuSectionHeader + Theme.Spacing.xs * 1.5 + Theme.Size.menuRowSpacing
        let rows = height - search - Theme.Spacing.md * 2 - (hasHeader ? header : 0)
        return max(0, rows / (Theme.Size.menuRowHeight + Theme.Size.menuRowSpacing))
    }

    /// The list's own menu covers the list, since both have to fit the note window.
    private func menuArea(under host: NSWindow) -> CGRect {
        NotesWindowController.menuArea(in: host.parent ?? host)
    }

    func hide() {
        guard let panel else { return }
        self.panel = nil
        perform = nil
        panel.onKeyDown = nil
        panel.onResignKey = nil
        let host = panel.parent
        if panel.isKeyWindow { host?.makeKey() }
        host?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    private func run(_ command: NoteCommand) {
        let perform = perform
        hide()
        perform?(command)
    }

    private func handleKey(_ event: NSEvent, state: NoteActionMenuState) -> Bool {
        // Whatever took the focus meanwhile, typing in the menu always means its search.
        if let panel { Self.focusSearch(in: panel) }
        // An input method owns Return, Escape and the arrows while it composes.
        if (panel?.firstResponder as? NSTextView)?.hasMarkedText() == true { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if !modifiers.isDisjoint(with: [.command, .control]) {
            if modifiers == .command, ["k", "w"].contains(ASCIIKeyboardLayout.chordKey(for: event)) {
                if !event.isARepeat { hide() }
                return true
            }
            guard let command = NoteCommand(event: event), commands.contains(command) else {
                return false
            }
            if !event.isARepeat { run(command) }
            return true
        }
        if event.charactersIgnoringModifiers == "\u{1B}" {
            if state.palette.menuQuery.isEmpty { hide() } else { state.palette.menuQuery = "" }
            return true
        }
        guard modifiers.isEmpty else { return false }
        switch event.specialKey {
        case .some(.downArrow): state.move(by: 1)
        case .some(.upArrow): state.move(by: -1)
        case .some(.carriageReturn), .some(.enter):
            if !event.isARepeat { state.activate(state.selection) }
        case .some(.tab), .some(.backTab): break
        default: return false
        }
        return true
    }

    /// Hung below the title bar with its top edge pinned, so filtering shrinks it upward.
    private func resize(to size: CGSize) {
        guard let panel, let host = panel.parent, size.width > 0, size.height > 0 else { return }
        let area = menuArea(under: host)
        let size = CGSize(width: size.width, height: min(size.height, area.height))
        let origin = CGPoint(x: area.midX - size.width / 2, y: area.maxY - size.height)
        let frame = NSRect(origin: origin, size: size)
        guard frame != panel.frame else { return }
        panel.setFrame(frame, display: true)
        panel.invalidateShadow()
    }
}
