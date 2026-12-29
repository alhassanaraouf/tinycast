import AppKit
import SwiftUI
import Testing
@testable import Tinycast

extension NotesSuite {
    @MainActor
    @Suite("Action Menu")
    struct NoteActionMenuTests {
        @Test func filteringSelectsTheBestMatchAndActivatesTheVisibleRow() {
            var ran: [NoteCommand] = []
            let state = NoteActionMenuState(
                items: NoteCommand.allCases.map { command in
                    PopoverMenuItem(title: command.title, systemImage: command.symbol) { ran.append(command) }
                })
            state.move(by: -1)
            #expect(state.selection == NoteCommand.allCases.count - 1)
            state.move(by: 1)
            #expect(state.selection == 0)

            state.palette.menuQuery = "dupl"
            state.queryChanged()
            state.activate(state.selection)
            #expect(ran == [.duplicate])

            state.palette.menuQuery = "zzzz"
            state.queryChanged()
            state.move(by: 1)
            state.activate(state.selection)
            #expect(ran == [.duplicate])
        }

        @Test func theSearchFieldTakesFocusFromTheRowsSoTypingFilters() throws {
            let state = NoteActionMenuState(
                items: NoteCommand.allCases.map {
                    PopoverMenuItem(title: $0.title, systemImage: $0.symbol, action: {})
                })
            let panel = MenuPanel()
            panel.isReleasedWhenClosed = false
            defer { panel.close() }
            panel.contentView = NSHostingView(rootView: NoteActionMenuView(state: state) { _ in })
            panel.setContentSize(Theme.Size.noteActionMenu)
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.makeFirstResponder(nil)

            NoteActionMenuWindowController.focusSearch(in: panel)

            let editor = try #require(panel.firstResponder as? NSTextView)
            #expect(editor.isFieldEditor)
            editor.insertText("dupl", replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(state.palette.menuQuery == "dupl")
        }

        @Test(arguments: [100.0, -200.0])
        func menusStayInsideTheNoteAndTheScreen(noteBottom: CGFloat) {
            let note = CGRect(x: 50, y: noteBottom, width: 440, height: 500)
            let screen = CGRect(x: 0, y: 0, width: 1400, height: 900)
            let area = NoteWindowPlacement.menuArea(
                in: note, titlebar: 52, gap: 4, inset: 8, floor: 240, visibleFrame: screen)
            #expect(area.maxY == note.maxY - 56)
            #expect(area.minY == max(noteBottom, 0) + 8)
            #expect(note.contains(area) && screen.contains(area))
        }

        @Test func aNoteHangingOffTheScreenStillGivesItsMenuRoom() {
            let area = NoteWindowPlacement.menuArea(
                in: CGRect(x: 50, y: -400, width: 440, height: 440), titlebar: 52, gap: 4, inset: 8,
                floor: 240, visibleFrame: CGRect(x: 0, y: 0, width: 1400, height: 900))
            #expect(area.minY == 8 && area.height == 176)
        }

        @Test(.timeLimit(.minutes(1)), arguments: [nil, "A note"], [176.0, 420.0, 700.0])
        func theMenuFitsTheHeightItIsGiven(header: String?, height: CGFloat) async throws {
            let state = NoteActionMenuState(
                header: header,
                items: NoteCommand.allCases.map {
                    PopoverMenuItem(
                        title: $0.title, icon: .symbol($0.symbol), startsSection: $0.startsSection)
                },
                visibleRows: NoteActionMenuWindowController.visibleRows(
                    in: height, hasHeader: header != nil))
            let (sizes, report) = AsyncStream.makeStream(of: CGSize.self)
            let hosting = NSHostingView(rootView: NoteActionMenuView(state: state) { report.yield($0) })
            hosting.sizingOptions = []
            hosting.frame = NSRect(origin: .zero, size: Theme.Size.noteActionMenu)
            let window = NSWindow(
                contentRect: hosting.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()

            var reported = sizes.makeAsyncIterator()
            let size = try #require(await reported.next())
            #expect(size.height <= height)
            #expect(size.height > height - Theme.Size.menuRowHeight * 2)
        }

        @Test func thePanelsOwnChordsWorkOnAnArabicKeyboard() throws {
            let panel = NotesPanel(
                content: NSView(), size: Theme.Size.noteWindow, styleMask: .borderless, acceptsMain: false)
            defer { panel.close() }
            var opened = 0
            panel.commandChords = ["k": { opened += 1 }]
            let event = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                    windowNumber: 0, context: nil, characters: "ن", charactersIgnoringModifiers: "ن",
                    isARepeat: false, keyCode: UInt16(EditorFixture.code(for: "k"))))
            #expect(panel.performKeyEquivalent(with: event))
            #expect(opened == 1)
        }

        @Test func everyCommandHasADistinctChordAndASymbolThatExists() {
            let chords = NoteCommand.allCases.compactMap { $0.chord?.label }
            #expect(Set(chords).count == chords.count)
            for command in NoteCommand.allCases {
                #expect(NSImage(systemSymbolName: command.symbol, accessibilityDescription: nil) != nil)
            }
        }

        @Test(.timeLimit(.minutes(1)))
        func theMenuMeasuresItselfWhateverSizeItsWindowOpensAt() async throws {
            let state = NoteActionMenuState(
                items: NoteCommand.allCases.map { command in
                    PopoverMenuItem(
                        title: command.title, icon: .symbol(command.symbol),
                        startsSection: command.startsSection, shortcut: command.chord?.label,
                        isDestructive: command == .trash)
                })
            let (sizes, report) = AsyncStream.makeStream(of: CGSize.self)
            let hosting = NSHostingView(rootView: NoteActionMenuView(state: state) { report.yield($0) })
            hosting.sizingOptions = []
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: Theme.Size.noteActionMenu),
                styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()

            var reported = sizes.makeAsyncIterator()
            let full = try #require(await reported.next())
            #expect(full.width == Theme.Size.actionMenuWidth)
            #expect(full.height > Theme.Size.menuRowHeight * 8)

            state.palette.menuQuery = "dupl"
            hosting.layoutSubtreeIfNeeded()
            let filtered = try #require(await reported.next())
            #expect(filtered.width == full.width)
            #expect(filtered.height < full.height)
        }
    }
}
