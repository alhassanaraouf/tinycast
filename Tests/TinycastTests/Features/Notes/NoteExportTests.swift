import AppKit
import PDFKit
import Testing
@testable import Tinycast

extension NotesSuite {
    @MainActor
    @Suite("Export")
    struct NoteExportTests {
        private static let source = """
            # Title & more

            One **bold** and _it `x<y`_
            next [site](https://a.com?b=1&c="2")

            - a
                1. deep
            - [x] done

            > quote

            ```swift
              let a = 1 < 2
            ```
            ---
            """

        @Test func htmlNestsListsAndEscapesText() {
            #expect(
                NoteTextFormat.html.render(Self.source) == """
                    <h1>Title &amp; more</h1>
                    <p>One <strong>bold</strong> and <em>it <code>x&lt;y</code></em><br>
                    next <a href="https://a.com?b=1&amp;c=&quot;2&quot;">site</a></p>
                    <ul><li>a<ol><li>deep</li></ol></li>
                    <li><input type="checkbox" disabled checked> done</li></ul><blockquote>quote</blockquote>
                    <pre><code class="language-swift">  let a = 1 &lt; 2
                    </code></pre>
                    <hr>
                    """)
            #expect(NoteTextFormat.html.render("[x](javascript:alert)") == "<p>x</p>")
            #expect(
                NoteTextFormat.html.render("3. c\n- d")
                    == "<ol start=\"3\"><li>c</li></ol><ul><li>d</li></ul>")
        }

        @Test func plainTextDropsSyntaxButKeepsListsAndCode() {
            #expect(
                NoteTextFormat.plainText.render(Self.source) == """
                    Title & more

                    One bold and it x<y
                    next site

                    • a
                        1. deep
                    ☑ done

                    quote

                      let a = 1 < 2
                    ---
                    """)
        }

        @Test func thePDFHoldsTheRenderedTextOnOnePage() async throws {
            let data = try #require(await NotePDF.data(source: Self.source))
            let document = try #require(PDFDocument(data: data))
            #expect(document.pageCount == 1)
            let text = try #require(document.string)
            #expect(text.contains("Title & more"))
            #expect(!text.contains("**"))
        }

        @Test func zoomKeepsTheTextAsWideAsTheWindowAndReturnsToActualSize() throws {
            let editor = try EditorFixture(source: "words", rendering: true, id: "Zoom.md")
            editor.text.magnify(to: 1.5)
            #expect(abs(editor.text.frame.width - editor.scroll.contentView.bounds.width) < 0.5)
            editor.window.setContentSize(NSSize(width: 500, height: 240))
            #expect(abs(editor.text.frame.width - editor.scroll.contentView.bounds.width) < 0.5)

            var zoom = 1.0
            for _ in 0..<20 { zoom = NotesCoordinator.zoom(from: zoom, steps: 1) }
            #expect(zoom == 2.5)
            for _ in 0..<15 { zoom = NotesCoordinator.zoom(from: zoom, steps: -1) }
            #expect(zoom == 1)
            #expect(NotesCoordinator.zoom(from: 0, steps: 0) == 0.6)
        }
    }
}
