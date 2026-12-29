import AppKit
import Carbon.HIToolbox
import Testing
@testable import Tinycast

extension NotesSuite.NotesEditorTests {
    @Test(arguments: [
        ("-", NoteMarkdown.Line.Kind.bullet), ("1.", .ordered(number: 1))
    ])
    func aListMarkerRemainsLiteralUntilSpaceIsTyped(marker: String, kind: NoteMarkdown.Line.Kind) throws {
        let editor = try EditorFixture(rendering: true, id: marker == "-" ? "ListMarkers.md" : "Numbered.md")
        editor.type(marker)
        #expect(editor.coordinator.renderer.markdown.lines.first?.kind == .paragraph)

        editor.type(" ")

        #expect(editor.coordinator.renderer.markdown.lines.first?.kind == kind)
        if kind == .bullet {
            #expect(editor.decoration(at: 0)?.shape == .bullet(level: 0))
        }
    }

    @Test func returnContinuesAListInOneUndoableEditAndTabNestsTheNewItem() throws {
        let editor = try EditorFixture(source: "- item", rendering: true, id: "Keys.md")
        editor.caret(at: 6)

        editor.text.insertNewline(nil)
        #expect(editor.text.string == "- item\n- ")
        #expect(editor.changes.sources == ["- item\n- "])
        #expect(editor.text.selectedRange() == NSRange(location: 9, length: 0))
        #expect(editor.decoration(at: 7)?.shape == .bullet(level: 0))

        editor.undo.undo()
        #expect(editor.text.string == "- item")
        editor.undo.redo()

        editor.text.insertTab(nil)
        #expect(editor.text.string == "- item\n    - ")
    }

    @Test func tabInAParagraphInsertsATabCharacter() throws {
        let editor = try EditorFixture(source: "plain", rendering: true, id: "Tab.md", epoch: 2)
        editor.caret(at: 5)

        editor.text.insertTab(nil)

        #expect(editor.text.string == "plain\t")
    }

    @Test func boldChordWrapsTheSelectionAndShiftCommandEightUsesTheDigitKeyCode() throws {
        let editor = try EditorFixture(source: "make bold", rendering: true, id: "Chord.md", epoch: 3)
        editor.text.setSelectedRange(NSRange(location: 5, length: 4))
        // As an Arabic keyboard types it.
        let bold = try editor.key("لا", code: EditorFixture.code(for: "b"))
        #expect(editor.text.performKeyEquivalent(with: bold))
        #expect(editor.text.string == "make **bold**")
        editor.undo.undo()
        #expect(editor.text.string == "make bold")

        editor.text.setSelectedRange(NSRange(location: 0, length: 4))
        let bullet = try editor.key("8", code: kVK_ANSI_8, modifiers: [.command, .shift])
        #expect(editor.text.performKeyEquivalent(with: bullet))
        #expect(editor.text.string == "- make bold")
    }

    @Test func shiftCommandKMakesALinkAndCommandKIsLeftToTheWindow() throws {
        let editor = try EditorFixture(source: "site", rendering: true, id: "Link.md")
        editor.text.setSelectedRange(NSRange(location: 0, length: 4))

        #expect(!editor.text.performKeyEquivalent(with: try editor.key("k", code: kVK_ANSI_K)))
        #expect(editor.text.string == "site")
        #expect(
            editor.text.performKeyEquivalent(
                with: try editor.key("k", code: kVK_ANSI_K, modifiers: [.command, .shift])))
        #expect(editor.text.string == "[site](url)")
    }

    /// The editor sees every chord first, so one it claims would never reach the window.
    @Test func windowCommandsResolveFromKeysTheEditorDoesNotClaim() throws {
        let editor = try EditorFixture(source: "note", rendering: true, id: "Window.md")
        for command in NoteCommand.allCases {
            guard let chord = command.chord else { continue }
            var modifiers: NSEvent.ModifierFlags = chord.command ? .command : []
            if chord.control { modifiers.insert(.control) }
            if chord.option { modifiers.insert(.option) }
            if chord.shift { modifiers.insert(.shift) }
            let code = EditorFixture.code(for: chord.key)
            let event = try editor.key(String(chord.key), code: code, modifiers: modifiers)
            #expect(NoteCommand(event: event) == command)
            #expect(!editor.text.performKeyEquivalent(with: event))
        }
        #expect(NoteCommand(event: try editor.key("\u{7F}", code: kVK_Delete)) == nil)
        #expect(NoteCommand(event: try editor.key("+", code: 0, modifiers: [.command, .shift])) == .zoomIn)
        // An Arabic, Russian or Hebrew keyboard types these where a Latin one has N, X, R and W.
        let foreign: [(typed: String, key: Character, modifiers: NSEvent.ModifierFlags, NoteCommand?)] = [
            ("ى", "n", .command, .create), ("ч", "x", .control, .trash),
            ("К", "r", [.command, .shift], .rename), ("'", "w", .command, nil)
        ]
        for (typed, key, modifiers, command) in foreign {
            let event = try editor.key(typed, code: EditorFixture.code(for: key), modifiers: modifiers)
            #expect(ASCIIKeyboardLayout.chordKey(for: event) == key)
            #expect(NoteCommand(event: event) == command)
        }
        #expect(NoteCommand.trash.chord?.label == "⌃X")
        #expect(NoteCommand.moveLineUp.chord?.label == "⌃⌘↑")
        #expect(editor.text.string == "note")
    }

    @Test func codeBlockAndQuoteChordsEditOneLineAndAreUndoable() throws {
        let editor = try EditorFixture(source: "code", rendering: true, id: "Block.md", epoch: 4)
        editor.caret(at: 2)
        let fence = try editor.key("c", code: kVK_ANSI_C, modifiers: [.command, .option])
        #expect(editor.text.performKeyEquivalent(with: fence))
        #expect(editor.text.string == "```\ncode\n```")
        editor.undo.undo()
        #expect(editor.text.string == "code")

        let quote = try editor.key("B", code: kVK_ANSI_B, modifiers: [.command, .shift])
        #expect(editor.text.performKeyEquivalent(with: quote))
        #expect(editor.text.string == "> code")
        editor.undo.undo()
        #expect(editor.text.string == "code")
    }

    @Test func literalModeLeavesFormattingChordsAloneAndReturnNative() throws {
        let editor = try EditorFixture(source: "code", rendering: true, id: "Block.md", epoch: 4)
        editor.coordinator.setRendersMarkdown(false)
        editor.text.setSelectedRange(NSRange(location: 2, length: 4))
        let bold = try editor.key("b", code: kVK_ANSI_B)
        #expect(!editor.text.performKeyEquivalent(with: bold))
        #expect(editor.text.string == "code")

        editor.caret(at: editor.length)
        editor.text.insertNewline(nil)
        #expect(editor.text.string == "code\n")
    }

    @Test func formattingReportsFollowSelectionAndTheFormattingBarAction() throws {
        let source = "plain **bold**"
        let editor = try EditorFixture(source: source, rendering: true, id: "Formatting.md")
        #expect(editor.changes.formatting.last?.input.id == NoteID(rawValue: "Formatting.md"))

        editor.caret(at: 10)
        #expect(editor.changes.formatting.last?.formatting.inlineStyles == [.bold])
        editor.caret(at: 1)
        #expect(editor.changes.formatting.last?.formatting.inlineStyles == [])
        #expect(editor.changes.formatting.last?.formatting.headingLevel == 0)

        editor.text.format(.toggleQuote)
        #expect(editor.text.string == "> plain **bold**")
        #expect(editor.changes.formatting.last?.formatting.isQuote == true)
        editor.undo.undo()
        #expect(editor.text.string == source)

        editor.coordinator.setRendersMarkdown(false)
        #expect(editor.changes.formatting.last?.formatting == .plain)
        editor.text.format(.toggleQuote)
        #expect(editor.text.string == source)
    }

    @Test(arguments: [("/etc/hosts", false), ("https://example.com", true)])
    func clickingALinkOnlyOpensWebURLs(target: String, opens: Bool) throws {
        let editor = try EditorFixture(
            source: "- [ ] first\n- [ ] second\nend", rendering: true, id: "Boxes.md", epoch: 2)
        var opened: [URL] = []
        editor.coordinator.openURL = { opened.append($0) }
        let url = opens ? try #require(URL(string: target)) : URL(fileURLWithPath: target)

        _ = editor.coordinator.textView(editor.text, clickedOnLink: url, at: 0)

        #expect(opened == (opens ? [url] : []))
    }

    @Test func pastingAnHTTPSURLWrapsTheSelectionAndPlainTextDoesNotClaimThePaste() throws {
        let editor = try EditorFixture(source: "see docs", rendering: true, id: "Paste.md", epoch: 3)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        editor.text.setSelectedRange(NSRange(location: 4, length: 4))
        board.clearContents()
        try #require(board.setString("https://a.com", forType: .string))

        #expect(editor.text.pasteLink(from: board))
        #expect(editor.text.string == "see [docs](https://a.com)")

        board.clearContents()
        try #require(board.setString("plain words", forType: .string))
        #expect(!editor.text.pasteLink(from: board))
    }

    @Test func markedTextCommitsBesideRenderedMarkdownAndReturnLeavesCompositionAlone() throws {
        let editor = try EditorFixture(
            source: "**bold**\n- item ", rendering: true, id: "Marked.md", epoch: 4)
        editor.caret(at: editor.length)
        editor.mark("語")
        editor.text.unmarkText()
        #expect(editor.text.string == "**bold**\n- item 語")
        #expect(editor.changes.sources.last == editor.text.string)
        #expect(editor.font(at: 0)?.pointSize == 0.01)

        editor.mark("語")
        editor.text.insertNewline(nil)
        #expect(!editor.text.string.hasSuffix("- "))
    }
}
