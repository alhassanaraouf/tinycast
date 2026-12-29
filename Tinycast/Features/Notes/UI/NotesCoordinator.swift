import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class NotesCoordinator {
    private enum Presentation: Equatable {
        case editor
        case create(source: String)
        case daily
        case search
        case note(NoteID)
    }

    private let store: NotesStore
    private let settings: AppSettings
    private let appIndex: AppIndex
    private unowned let core: AppCore
    @ObservationIgnored private lazy var windowController = NotesWindowController(coordinator: self)
    @ObservationIgnored private lazy var switcherController = NoteSwitcherWindowController(
        coordinator: self)
    @ObservationIgnored private lazy var headingMenuController = NoteHeadingMenuWindowController(
        coordinator: self)
    @ObservationIgnored private lazy var actionMenuController = NoteActionMenuWindowController(
        coordinator: self)
    @ObservationIgnored private var menuBarController: NotesMenuBarController?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var issueTask: Task<Void, Never>?
    @ObservationIgnored private var operationTask: Task<Void, Never>?
    @ObservationIgnored private var wordCountTask: Task<Void, Never>?
    @ObservationIgnored private var operationID = 0
    @ObservationIgnored private var pendingIssue: NotesStore.Issue?
    private var pendingPresentation: Presentation?
    private var enablementGeneration = 0
    private(set) var isSwitcherPresented = false
    private(set) var switcherSelection: NoteID?
    private(set) var switcherFocusRevision = 0
    private(set) var characterCount = 0
    private(set) var wordCount = 0
    private(set) var formatting = NoteFormatting.plain
    private(set) var isFormattingBarExpanded: Bool
    private(set) var fitsWindowToNote: Bool
    @ObservationIgnored private(set) var zoom: Double
    /// A second ⌃X while the first still runs would trash a file that is already gone.
    @ObservationIgnored private var isTrashing = false
    private(set) var isHeadingMenuPresented = false
    /// A press closes the menu before its button fires, so the button must not reopen it.
    @ObservationIgnored private var headingMenuWasOpenAtPress = false
    @ObservationIgnored private var actionMenuWasOpenAtPress = false
    /// A rename asked for from the editor goes back to it instead of leaving the list open.
    @ObservationIgnored private var renameReturnsToEditor = false
    /// The heading button in the panel's flipped content space, reported by the bar as it lays out.
    @ObservationIgnored var headingButtonFrame: CGRect = .zero
    private var switcherRename = NoteSwitcherRenameState()
    private var presentationGeneration = 0

    @ObservationIgnored private let saveFormattingBarExpanded: @Sendable (Bool) -> Void
    @ObservationIgnored private let saveFitsWindowToNote: @Sendable (Bool) -> Void
    @ObservationIgnored private let saveZoom: @Sendable (Double) -> Void

    init(
        store: NotesStore,
        settings: AppSettings,
        appIndex: AppIndex,
        core: AppCore,
        isFormattingBarExpanded: Bool = false,
        saveFormattingBarExpanded: @escaping @Sendable (Bool) -> Void = { _ in },
        fitsWindowToNote: Bool = true,
        saveFitsWindowToNote: @escaping @Sendable (Bool) -> Void = { _ in },
        zoom: Double = 1,
        saveZoom: @escaping @Sendable (Double) -> Void = { _ in }
    ) {
        self.store = store
        self.settings = settings
        self.appIndex = appIndex
        self.core = core
        self.isFormattingBarExpanded = isFormattingBarExpanded
        self.saveFormattingBarExpanded = saveFormattingBarExpanded
        self.fitsWindowToNote = fitsWindowToNote
        self.saveFitsWindowToNote = saveFitsWindowToNote
        self.zoom = Self.zoom(from: zoom, steps: 0)
        self.saveZoom = saveZoom
        store.onIssue = { [weak self] issue in self?.present(issue) }
    }

    var editorInput: NoteEditorInput {
        NoteEditorInput(
            id: store.activeID ?? NoteID(rawValue: ""),
            source: store.source,
            epoch: store.editorEpoch)
    }

    var hasActiveNote: Bool { store.activeID != nil }
    /// UTF-16 units, straight off the text storage: the only length TextKit hands back in O(1).
    var characterCountLabel: String {
        String(localized: "\(characterCount) characters")
    }
    var wordCountLabel: String {
        String(localized: "\(wordCount) words")
    }

    var searchQueryBinding: Binding<String> {
        Binding(
            get: { [weak self] in self?.store.searchQuery ?? "" },
            set: { [weak self] in self?.store.updateSearchQuery($0) })
    }

    var activeTitle: String { store.activeTitle }
    var rendersMarkdown: Bool { settings.notesRendersMarkdown }
    var showsFormattingBar: Bool { settings.notesRendersMarkdown && settings.notesShowsFormattingBar }
    var isSearching: Bool { store.isSearching }
    /// Best effort: macOS has no public way to stop every ScreenCaptureKit client.
    var windowSharing: NSWindow.SharingType {
        settings.notesHidesWhileScreenSharing ? .none : .readOnly
    }
    var visibleNotes: [NoteSummary] {
        guard store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return store.searchResults.map(\.summary)
        }
        guard !store.pinned.isEmpty else { return store.summaries }
        return store.summaries.filter { isPinned($0.id) } + store.summaries.filter { !isPinned($0.id) }
    }

    func isPinned(_ id: NoteID) -> Bool { store.pinned.contains(id) }

    var switcherEditingID: NoteID? { switcherRename.id }
    var isRenamingSwitcherNote: Bool { switcherRename.isActive }
    var switcherTitleDraftBinding: Binding<String> {
        Binding(
            get: { [weak self] in self?.switcherRename.draft ?? "" },
            set: { [weak self] in self?.switcherRename.updateDraft($0) })
    }

    func applyEnabled() {
        enablementGeneration &+= 1
        let generation = enablementGeneration
        appIndex.setCommandsVisible(
            [.showNotes, .createNote, .dailyNote, .searchNotes], settings.notesEnabled)
        applyMenuBarItem()
        guard !settings.notesEnabled else { return }
        presentationGeneration &+= 1
        pendingPresentation = nil
        loadTask?.cancel()
        loadTask = nil
        operationTask?.cancel()
        closeHeadingMenu()
        actionMenuController.hide()
        closeSwitcher(focusEditor: false)
        windowController.hide(restoreFocus: false)
        Task { [weak self] in
            guard let self else { return }
            _ = await store.flush()
            guard generation == enablementGeneration, !settings.notesEnabled else { return }
            store.stop()
        }
    }

    func applyMenuBarItem() {
        let shows = settings.notesEnabled && settings.notesShowsInMenuBar
        guard shows != (menuBarController != nil) else { return }
        menuBarController?.remove()
        menuBarController = shows ? NotesMenuBarController(coordinator: self) : nil
    }

    func applyScreenSharing() {
        windowController.applySharing()
    }

    /// Quit waits on this so the 300 ms autosave debounce cannot swallow the last edit.
    func prepareForTermination() async {
        await store.flush()
    }

    func toggle() {
        if windowController.isVisible {
            hide()
        } else {
            request(.editor)
        }
    }

    func createNote() {
        createNote(text: "")
    }

    func createNote(text: String) {
        request(.create(source: text))
    }

    /// Today's note, created the first time it is asked for.
    func openDailyNote() {
        request(.daily)
    }

    func searchNotes() {
        request(.search)
    }

    func open(_ id: NoteID) {
        request(.note(id))
    }

    func copyDeepLink(to id: NoteID) {
        core.deepLinkCoordinator.copyLink(toNote: id)
    }

    func openActionMenu() {
        guard settings.notesEnabled, store.isLoaded else { return }
        closeHeadingMenu()
        windowController.presentActionMenu(
            actionMenuController, commands: NoteCommand.allCases.filter(isAvailable))
    }

    /// The title bar's button, whose own press has already closed an open menu.
    func toggleActionMenu() {
        guard !actionMenuWasOpenAtPress else {
            actionMenuWasOpenAtPress = false
            return
        }
        openActionMenu()
    }

    func isAvailable(_ command: NoteCommand) -> Bool {
        guard !command.needsNote || hasActiveNote else { return false }
        switch command {
        case .formatting: return showsFormattingBar
        case .fitWindow: return !fitsWindowToNote
        case .back: return store.canStep(.back)
        case .forward: return store.canStep(.forward)
        case .moveLineUp, .moveLineDown: return rendersMarkdown
        case .zoomIn: return zoom < Self.zoomRange.upperBound
        case .zoomOut: return zoom > Self.zoomRange.lowerBound
        case .actualSize: return zoom != 1
        default: return true
        }
    }

    @discardableResult
    func perform(_ command: NoteCommand) -> Bool {
        guard isAvailable(command) else { return false }
        switch command {
        case .create: createNote()
        case .daily: openDailyNote()
        case .browse: searchNotes()
        case .back: step(.back)
        case .forward: step(.forward)
        case .find: windowController.find()
        case .reload: reloadNote()
        case .rename, .duplicate, .pin, .copyMarkdown, .copyPlainText, .copyHTML, .copyDeepLink,
            .export, .trash:
            if let id = store.activeID { perform(command, on: id) }
        case .moveLineUp: format(.moveLines(up: true))
        case .moveLineDown: format(.moveLines(up: false))
        case .zoomIn: setZoom(Self.zoom(from: zoom, steps: 1))
        case .zoomOut: setZoom(Self.zoom(from: zoom, steps: -1))
        case .actualSize: setZoom(1)
        case .openFolder: openNotesFolder()
        case .formatting: toggleFormattingBar()
        case .hideFromSharing: toggleScreenSharing()
        case .fitWindow: fitWindowToNote()
        }
        return true
    }

    private func perform(_ command: NoteCommand, on id: NoteID) {
        switch command {
        case .rename: renameNote(id)
        case .duplicate: duplicateNote(id)
        case .pin: togglePin(id)
        case .copyMarkdown: copyNote(id, as: .markdown)
        case .copyPlainText: copyNote(id, as: .plainText)
        case .copyHTML: copyNote(id, as: .html)
        case .export: exportNote(id)
        case .copyDeepLink: copyDeepLink(to: id)
        case .trash: trash(id)
        default: break
        }
    }

    /// The menu states these as checkmarks rather than changing the row's title.
    func isOn(_ command: NoteCommand) -> Bool {
        switch command {
        case .formatting: isFormattingBarExpanded
        case .hideFromSharing: settings.notesHidesWhileScreenSharing
        case .pin: (isSwitcherPresented ? switcherSelection : store.activeID).map(isPinned) ?? false
        default: false
        }
    }

    var isActionMenuPresented: Bool { actionMenuController.isPresented }

    func openSwitcherActionMenu() {
        guard isSwitcherPresented, !switcherRename.isActive,
            let note = visibleNotes.first(where: { $0.id == switcherSelection })
        else { return }
        let perform: (NoteCommand) -> Void = { [weak self] in self?.perform($0, on: note.id) }
        switcherController.presentActionMenu(
            actionMenuController, header: note.displayTitle, perform: perform)
    }

    func performOnSwitcherNote(_ command: NoteCommand) -> Bool {
        guard isSwitcherPresented, !switcherRename.isActive, command.actsOnListedNote,
            let id = switcherSelection
        else { return false }
        perform(command, on: id)
        return true
    }

    /// Clicking past the menu leaves the list under it too, unless the click landed in the list.
    func actionMenuDismissed(leaving host: NSWindow?) {
        guard switcherController.isPanel(host), !switcherController.isKey else { return }
        closeSwitcher(focusEditor: false)
    }

    /// The setting's own observer applies it, so the menu, Settings and the file share one path.
    private func toggleScreenSharing() {
        settings.notesHidesWhileScreenSharing.toggle()
        core.showMessage(
            settings.notesHidesWhileScreenSharing
                ? String(localized: "Hide While Screen Sharing on")
                : String(localized: "Hide While Screen Sharing off"))
    }

    private func copyNote(_ id: NoteID, as format: NoteTextFormat) {
        runOperation { [weak self] _ in
            guard let self, let source = await store.currentSource(of: id), !Task.isCancelled,
                Paster.copyPlainText(format.render(source))
            else { return }
            core.showMessage(String(localized: "Note copied"))
        }
    }

    /// The panel's own format menu picks the type, which comes back as the file's extension.
    private func exportNote(_ id: NoteID) {
        guard let note = store.summaries.first(where: { $0.id == id }) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes =
            [UTType(filenameExtension: "md"), .plainText, .pdf].compactMap(\.self)
        panel.showsContentTypes = true
        // A title may hold a slash or a colon, neither of which a file name can.
        let title = id == store.activeID ? store.activeTitle : note.displayTitle
        panel.nameFieldStringValue = title.replacing(/[\/:]/, with: "-")
        panel.sharingType = windowSharing
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        runOperation { [weak self] _ in
            guard let self, let source = await store.currentSource(of: id) else { return }
            let data: Data? =
                switch url.pathExtension.lowercased() {
                case "pdf": await NotePDF.data(source: source, imageDirectory: store.notesDirectory)
                case "txt": Data(NoteTextFormat.plainText.render(source).utf8)
                default: Data(source.utf8)
                }
            do {
                guard let data else { throw CocoaError(.fileWriteUnknown) }
                try data.write(to: url, options: .atomic)
                core.showMessage(String(localized: "Note exported"))
            } catch {
                core.showMessage(String(localized: "The note could not be exported."), tone: .danger)
            }
        }
    }

    private func togglePin(_ id: NoteID) {
        let isPinned = !isPinned(id)
        store.setPinned(isPinned, id)
        core.showMessage(
            isPinned ? String(localized: "Note pinned") : String(localized: "Note unpinned"))
    }

    /// Unsaved edits are written first, so reloading can only bring in what changed on disk.
    private func reloadNote() {
        runOperation { [weak self] _ in
            guard let self, await store.flush(), await store.reload(), !Task.isCancelled else { return }
            core.showMessage(String(localized: "Note reloaded"))
        }
    }

    private func step(_ direction: NoteHistory.Direction) {
        runOperation { [weak self] generation in
            guard let self else { return }
            let stepped = await store.step(direction) { [weak self] in
                self?.permitsCompletion(generation) ?? false
            }
            guard stepped, settings.notesEnabled, !Task.isCancelled, permitsCompletion(generation)
            else { return }
            windowController.show(focusEditor: true)
        }
    }

    private static let zoomRange = 0.6...2.5

    /// In whole tenths, so stepping back always lands on 100% again.
    static func zoom(from zoom: Double, steps: Int) -> Double {
        let stepped = ((zoom * 10).rounded() + Double(steps)) / 10
        return min(zoomRange.upperBound, max(zoomRange.lowerBound, stepped))
    }

    private func setZoom(_ updated: Double) {
        zoom = updated
        saveZoom(updated)
        windowController.applyZoom()
        let percent = updated.formatted(.percent.precision(.fractionLength(0)))
        core.showMessage(String(localized: "Zoom \(percent)"))
    }

    private func duplicateNote(_ id: NoteID) {
        runOperation { [weak self] generation in
            guard let self else { return }
            guard await store.duplicate(id), settings.notesEnabled, !Task.isCancelled,
                permitsCompletion(generation)
            else { return }
            closeSwitcher()
            windowController.show(focusEditor: true)
            // The copy reads exactly like the original, so only this says it happened.
            core.showMessage(String(localized: "Note duplicated"))
        }
    }

    private func renameNote(_ id: NoteID) {
        guard let note = store.summaries.first(where: { $0.id == id }) else { return }
        let fromEditor = !isSwitcherPresented
        if fromEditor { openSwitcher() }
        guard isSwitcherPresented else { return }
        beginSwitcherRename(note)
        renameReturnsToEditor = fromEditor
    }

    func openSwitcher() {
        guard settings.notesEnabled, store.isLoaded else { return }
        closeHeadingMenu()
        actionMenuController.hide()
        if isSwitcherPresented {
            switcherFocusRevision &+= 1
            return
        }
        isSwitcherPresented = true
        switcherSelection = store.activeID ?? store.summaries.first?.id
        switcherFocusRevision &+= 1
        windowController.presentSwitcher(switcherController)
    }

    func closeSwitcher(focusEditor: Bool = true) {
        guard isSwitcherPresented || !store.searchQuery.isEmpty else { return }
        switcherRename.cancel()
        renameReturnsToEditor = false
        isSwitcherPresented = false
        switcherSelection = nil
        store.cancelSearch()
        switcherController.hide()
        if focusEditor { windowController.focusEditor() }
    }

    func hide() {
        closeHeadingMenu()
        actionMenuController.hide()
        presentationGeneration &+= 1
        pendingPresentation = nil
        closeSwitcher(focusEditor: false)
        windowController.hide(restoreFocus: true)
        // The note holds its own compressed pictures, so the decoded copies can go.
        ImageThumbnail.purgePreviews()
        Task { await store.flush() }
    }

    func handleEscape() {
        if isHeadingMenuPresented {
            closeHeadingMenu()
        } else if isSwitcherPresented {
            closeSwitcher()
        } else {
            hide()
        }
    }

    func reconcileSwitcherSelection() {
        let notes = visibleNotes
        guard !notes.isEmpty else {
            switcherSelection = nil
            return
        }
        if let switcherSelection, notes.contains(where: { $0.id == switcherSelection }) { return }
        switcherSelection = notes.first?.id
    }

    func moveSwitcherSelection(by offset: Int) {
        let notes = visibleNotes
        guard !notes.isEmpty else {
            switcherSelection = nil
            return
        }
        guard let current = switcherSelection,
            let index = notes.firstIndex(where: { $0.id == current })
        else {
            switcherSelection = notes[offset < 0 ? notes.count - 1 : 0].id
            return
        }
        switcherSelection = notes[(index + offset + notes.count) % notes.count].id
    }

    func selectSwitcherNote() {
        guard let switcherSelection else { return }
        select(switcherSelection)
    }

    func activateSwitcherNote(_ id: NoteID) {
        switcherRename.cancel()
        select(id)
    }

    /// Renaming edits the filename, so the field starts from that and never from a derived line.
    func beginSwitcherRename(_ summary: NoteSummary) {
        renameReturnsToEditor = false
        switcherRename.begin(id: summary.id, title: summary.title)
    }

    func commitSwitcherRename() {
        guard let committed = switcherRename.commit() else { return }
        rename(committed.id, to: committed.title)
        finishSwitcherRename()
    }

    func cancelSwitcherRename() {
        guard switcherRename.isActive else { return }
        switcherRename.cancel()
        finishSwitcherRename()
    }

    private func finishSwitcherRename() {
        if renameReturnsToEditor {
            closeSwitcher()
        } else {
            switcherFocusRevision &+= 1
        }
    }

    func select(_ id: NoteID) {
        runOperation { [weak self] generation in
            guard let self else { return }
            let selected = await store.select(id) { [weak self] in
                self?.permitsCompletion(generation) ?? false
            }
            guard selected, settings.notesEnabled, !Task.isCancelled else {
                if !settings.notesEnabled { store.stop() }
                return
            }
            guard permitsCompletion(generation) else { return }
            closeSwitcher()
            windowController.show(focusEditor: true)
        }
    }

    func rename(_ id: NoteID, to title: String) {
        runOperation { [weak self] generation in
            guard let self else { return }
            let renamedID = await store.rename(id, to: title)
            guard let renamedID, settings.notesEnabled, !Task.isCancelled else {
                if !settings.notesEnabled { store.stop() }
                return
            }
            switcherSelection = renamedID
            if renamedID == store.activeID, permitsCompletion(generation) {
                windowController.show(focusEditor: false)
            }
        }
    }

    func trashSwitcherSelection() {
        guard let id = switcherSelection ?? store.activeID else { return }
        trash(id)
    }

    func handleDeleteShortcut() -> Bool {
        guard isSwitcherPresented, !switcherRename.isActive else { return false }
        trashSwitcherSelection()
        return true
    }

    func trash(_ id: NoteID) {
        guard !isTrashing, let note = store.summaries.first(where: { $0.id == id }) else { return }
        let title = id == store.activeID ? store.activeTitle : note.displayTitle
        isTrashing = true
        runOperation { [weak self] generation in
            guard let self else { return }
            let switcherOrder = visibleNotes.map(\.id)
            let removed = await store.trash(id)
            isTrashing = false
            // Said even when a newer operation has taken over: this is the only offer to undo.
            if removed { reportTrashed(title) }
            guard removed, settings.notesEnabled, !Task.isCancelled else {
                if !settings.notesEnabled { store.stop() }
                return
            }
            switcherSelection = NoteSwitcherSelection.replacement(
                afterRemoving: id,
                from: switcherOrder,
                fallback: store.activeID ?? store.summaries.first?.id)
            // Nothing left to browse, so the empty state owns the window rather than a bare list.
            if store.summaries.isEmpty { closeSwitcher(focusEditor: false) }
            guard permitsCompletion(generation) else { return }
            windowController.show(focusEditor: !isSwitcherPresented)
        }
    }

    /// The HUD is no Notes window, so while those hide from sharing it leaves the title out.
    private func reportTrashed(_ title: String) {
        let trashed = store.lastTrashed
        core.showMessage(
            settings.notesHidesWhileScreenSharing
                ? String(localized: "Moved to Trash")
                : String(localized: "Moved “\(title)” to Trash"),
            action: trashed.map { trashed in
                (String(localized: "Undo"), { [weak self] in self?.restore(trashed) })
            })
    }

    private func restore(_ trashed: NotesStore.TrashedNote) {
        guard settings.notesEnabled else { return }
        runOperation { [weak self] generation in
            guard let self, await store.restore(trashed) else { return }
            core.showMessage(String(localized: "Note restored"))
            guard settings.notesEnabled, !Task.isCancelled, permitsCompletion(generation) else { return }
            if isSwitcherPresented {
                switcherSelection = trashed.document.id
            } else {
                windowController.show(focusEditor: true)
            }
        }
    }

    /// Points Notes at a folder as it is; nothing is moved out of the old one.
    func chooseNotesFolder() {
        guard
            let url = FolderPicker.choose(
                message: String(localized: "Choose the folder your notes are kept in."),
                startingAt: store.notesDirectory)
        else { return }
        settings.notesFolder = AppPaths.contentFolderSetting(for: url, named: "Notes")
    }

    func resetNotesFolder() {
        settings.notesFolder = nil
    }

    func openNotesFolder() {
        guard let fileURL = store.activeFileURL else {
            NSWorkspace.shared.open(store.notesDirectory)
            return
        }
        AppLauncher.showInFinder(fileURL)
    }

    func moveToTopRight() {
        windowController.moveToTopRight()
    }

    func keepWindowHeight() {
        guard fitsWindowToNote else { return }
        fitsWindowToNote = false
        saveFitsWindowToNote(false)
    }

    func fitWindowToNote() {
        guard !fitsWindowToNote else { return }
        fitsWindowToNote = true
        saveFitsWindowToNote(true)
        windowController.fitToEditor()
    }

    var imageDirectory: URL { store.notesDirectory }

    func addImages(_ images: [NotesRepository.ImageSource]) async -> [String] {
        await store.addImages(images)
    }

    func updateSource(_ source: String) {
        closeHeadingMenu()
        store.updateSource(source)
    }

    func updateCounts(_ input: NoteEditorInput, _ characterCount: Int) {
        guard input == editorInput else { return }
        self.characterCount = characterCount
        wordCountTask?.cancel()
        wordCountTask = Task { [weak self] in
            let wordCount = await NoteWordCount.count(in: input.source)
            guard let self, !Task.isCancelled, input == editorInput else { return }
            self.wordCount = wordCount
        }
    }

    /// Id and epoch, not the whole input: comparing a long source on every caret move is not free.
    func updateFormatting(_ input: NoteEditorInput, _ formatting: NoteFormatting) {
        let current = editorInput
        guard input.id == current.id, input.epoch == current.epoch, formatting != self.formatting else {
            return
        }
        self.formatting = formatting
    }

    func format(_ action: NoteEditAction) {
        windowController.format(action)
    }

    /// Collapsing takes the heading button with it, so its menu cannot outlive it.
    func toggleFormattingBar() {
        guard showsFormattingBar else { return }
        closeHeadingMenu()
        // Explicit, because the chord changes this from outside any view's transaction.
        withAnimation(Self.barMotion) { isFormattingBarExpanded.toggle() }
        saveFormattingBarExpanded(isFormattingBarExpanded)
    }

    private static var barMotion: Animation? {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? nil : Theme.MenuMotion.chevronAnimation
    }

    func toggleHeadingMenu() {
        guard !headingMenuWasOpenAtPress else {
            headingMenuWasOpenAtPress = false
            return
        }
        guard !isHeadingMenuPresented else { return closeHeadingMenu() }
        isHeadingMenuPresented = true
        windowController.presentHeadingMenu(headingMenuController)
    }

    func chooseHeading(_ level: Int) {
        closeHeadingMenu()
        format(.setHeading(level: level))
    }

    func closeHeadingMenu() {
        guard isHeadingMenuPresented else { return }
        isHeadingMenuPresented = false
        headingMenuController.hide()
    }

    func noteWindowMouseDown() {
        headingMenuWasOpenAtPress = isHeadingMenuPresented
        actionMenuWasOpenAtPress = actionMenuController.isPresented
        actionMenuController.hide()
        // Hidden here, the menu no longer reports the click that leaves the list beneath it.
        if actionMenuWasOpenAtPress { closeSwitcher(focusEditor: false) }
        closeHeadingMenu()
    }

    func editorReady(_ textView: NoteTextView) {
        windowController.editorReady(textView)
    }

    private func request(_ presentation: Presentation) {
        guard settings.notesEnabled else { return }
        closeHeadingMenu()
        actionMenuController.hide()
        pendingPresentation = presentation
        guard loadTask == nil else { return }
        let generation = enablementGeneration
        loadTask = Task { [weak self] in
            guard let self else { return }
            // Create is its own load: the collection it would wait for is the one it adds to.
            let loaded =
                if case .create(let source) = presentation {
                    await store.create(source: source)
                } else {
                    await store.start()
                }
            guard generation == enablementGeneration else {
                if !settings.notesEnabled { store.stop() }
                return
            }
            loadTask = nil
            guard loaded, settings.notesEnabled, !Task.isCancelled else { return }
            // The note this task just made satisfies a create still pending; never make a second.
            if case .create = presentation,
                pendingPresentation == presentation || pendingPresentation == .create(source: "")
            {
                pendingPresentation = .editor
            }
            guard let next = pendingPresentation else { return }
            pendingPresentation = nil
            await present(next)
        }
    }

    private func present(_ presentation: Presentation) async {
        switch presentation {
        case .editor:
            closeSwitcher()
            windowController.show(focusEditor: true)
        case .create(let source):
            await showEditor { await store.create(source: source) }
        case .daily:
            await showEditor { await store.open(titled: NoteTitle.daily(on: .now, in: .current)) }
        case .note(let id):
            await showEditor { await store.select(id) }
        case .search:
            // The switcher hangs off the note window, so that window has to exist first.
            windowController.show(focusEditor: false)
            openSwitcher()
        }
    }

    /// Shown only if the change landed and no newer show or hide claimed the window meanwhile.
    private func showEditor(after change: () async -> Bool) async {
        let generation = presentationGeneration
        guard await change(), settings.notesEnabled, !Task.isCancelled,
            generation == presentationGeneration
        else { return }
        closeSwitcher()
        windowController.show(focusEditor: true)
    }

    /// A newer show or hide retires an older operation's right to put what it loaded on screen.
    private func permitsCompletion(_ generation: Int) -> Bool {
        windowController.isVisible && generation == presentationGeneration
    }

    /// One collection operation at a time: a newer request cancels and supersedes an in-flight one.
    private func runOperation(_ body: @escaping @MainActor (Int) async -> Void) {
        operationTask?.cancel()
        operationID &+= 1
        let id = operationID
        let generation = presentationGeneration
        operationTask = Task { [weak self] in
            guard let self else { return }
            await body(generation)
            if self.operationID == id { self.operationTask = nil }
        }
    }

    private func present(_ issue: NotesStore.Issue) {
        guard issueTask == nil else {
            pendingIssue = issue
            return
        }
        issueTask = Task { [weak self] in
            guard let self else { return }
            switch issue {
            case .load(let failure):
                let retry = await core.reportFailure(
                    title: String(localized: "Couldn't Open Note"),
                    message: failure.localizedDescription,
                    symbol: "text.page",
                    recovery: String(localized: "Retry"))
                if retry { _ = await store.reload() }
            case .save(let failure):
                let retry = await core.reportFailure(
                    title: String(localized: "Couldn't Save Note"),
                    message: failure.localizedDescription,
                    symbol: "text.page",
                    recovery: String(localized: "Retry"))
                if retry { await store.retrySave() }
            case .operation(let failure):
                _ = await core.reportFailure(
                    title: String(localized: "Couldn't Update Note"),
                    message: failure.localizedDescription,
                    symbol: "text.page",
                    recovery: nil)
            }
            issueTask = nil
            if let pendingIssue {
                self.pendingIssue = nil
                present(pendingIssue)
            }
        }
    }
}
