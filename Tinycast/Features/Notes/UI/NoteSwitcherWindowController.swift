import AppKit
import SwiftUI

/// A child window of the note panel, so it tracks its host's every move and can still outgrow it.
@MainActor
final class NoteSwitcherWindowController: NSObject, NSWindowDelegate {
    private unowned let coordinator: NotesCoordinator
    private var panel: NotesPanel?
    private var contentHeight = Theme.Size.noteSwitcher.height

    init(coordinator: NotesCoordinator) {
        self.coordinator = coordinator
    }

    func show(under host: NSWindow) {
        let panel = ensurePanel()
        // A height reported before the panel has its host moves nothing, so it is measured first.
        panel.contentView?.layoutSubtreeIfNeeded()
        anchor(panel, under: host)
        panel.sharingType = host.sharingType
        if panel.parent !== host {
            panel.parent?.removeChildWindow(panel)
            host.addChildWindow(panel, ordered: .above)
        }
        panel.makeKeyAndOrderFront(nil)
        panel.invalidateShadow()
    }

    func presentActionMenu(
        _ menu: NoteActionMenuWindowController, header: String,
        perform: @escaping (NoteCommand) -> Void
    ) {
        guard let panel, panel.isVisible else { return }
        menu.show(
            NoteCommand.allCases.filter(\.actsOnListedNote), header: header, under: panel,
            perform: perform)
    }

    func isPanel(_ window: NSWindow?) -> Bool { panel != nil && window === panel }

    var isKey: Bool { panel?.isKeyWindow == true }

    func hide() {
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    // MARK: - NSWindowDelegate

    /// Closes like a popover; focus stays where the click landed.
    func windowDidResignKey(_ notification: Notification) {
        // Its own ⌘K menu takes key without leaving the list.
        guard coordinator.isSwitcherPresented, !coordinator.isActionMenuPresented else { return }
        coordinator.closeSwitcher(focusEditor: false)
    }

    // MARK: - Private

    private func ensurePanel() -> NotesPanel {
        if let panel { return panel }
        let root = NoteSwitcherView { [weak self] in self?.resize(toContentHeight: $0) }
            .environment(coordinator)
            .motionScope()
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        let panel = NotesPanel(
            content: hosting,
            size: Theme.Size.noteSwitcher,
            styleMask: .borderless,
            acceptsMain: false)
        panel.delegate = self
        let dismiss: () -> Void = { [weak coordinator] in coordinator?.closeSwitcher() }
        panel.onEscape = dismiss
        panel.onDeleteChord = { [weak coordinator] in coordinator?.handleDeleteShortcut() ?? false }
        panel.onCommand = { [weak coordinator] in coordinator?.performOnSwitcherNote($0) ?? false }
        // The note window is not key while this is up, so its dismissal chords have to work here.
        panel.commandChords = [
            "n": { [weak coordinator] in coordinator?.createNote() },
            "k": { [weak coordinator] in coordinator?.openSwitcherActionMenu() },
            "w": dismiss,
            "p": dismiss
        ]
        self.panel = panel
        return panel
    }

    private func anchor(_ panel: NotesPanel, under host: NSWindow) {
        let area = NotesWindowController.menuArea(in: host)
        let size = CGSize(
            width: Theme.Size.noteSwitcher.width,
            height: min(area.height, Theme.Size.noteSearchHeight + contentHeight))
        let origin = CGPoint(x: area.midX - size.width / 2, y: area.maxY - size.height)
        panel.setFrame(NSRect(origin: origin, size: size), display: false)
    }

    private func resize(toContentHeight content: CGFloat) {
        guard abs(content - contentHeight) > 0.5 else { return }
        contentHeight = content
        guard let panel, let host = panel.parent else { return }
        anchor(panel, under: host)
        panel.invalidateShadow()
    }
}
