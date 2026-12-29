import AppKit
import PDFKit
import Testing
@testable import Tinycast

enum ImageFixture {
    /// Wider than a note, so it is always scaled down.
    static let png = bitmap.representation(using: .png, properties: [:])!
    static let tiff = bitmap.tiffRepresentation!

    private static var bitmap: NSBitmapImageRep {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 816, pixelsHigh: 200, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemTeal.setFill()
        NSRect(x: 0, y: 0, width: 816, height: 200).fill()
        // The top half, so an upside-down drawing is visible.
        NSColor.systemOrange.setFill()
        NSRect(x: 0, y: 100, width: 816, height: 100).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }
}

extension NotesSuite {
    @MainActor
    @Suite("Images")
    struct NoteImageTests {
        private let files: NoteFiles
        private let repository: NotesRepository

        init() throws {
            files = try NoteFiles()
            repository = files.repository()
        }

        @Test(arguments: [
            ("![a b](x/y.png)", NoteMarkdown.Line.Kind.image(alt: "a b", destination: "x/y.png")),
            ("  ![](y.png) ", .image(alt: "", destination: "y.png")),
            ("see ![](y.png)", .paragraph), ("![](a b.png)", .paragraph), ("![]", .paragraph)
        ])
        func onlyAPictureAloneOnItsLineIsAnImage(source: String, kind: NoteMarkdown.Line.Kind) {
            #expect(NoteMarkdownParser.parse(source).lines.first?.kind == kind)
        }

        @Test func aPictureTitlesNothingAndExportsAsAnImageTag() {
            #expect(NoteTitle.firstLine(of: "![shot](a.png)\nReal title") == "Real title")
            #expect(
                NoteTextFormat.html.render("![a \"b\"](x.png)")
                    == "<p><img src=\"x.png\" alt=\"a &quot;b&quot;\"></p>")
        }

        @Test func addedPicturesStayOutOfTheListAndAScreenshotTIFFBecomesPNG() throws {
            _ = try repository.create(title: "Note")
            let destination = try repository.addImage(.data(ImageFixture.tiff))
            #expect(destination.hasPrefix("Attachments/"))
            #expect(destination.hasSuffix(".png"))
            let stored = repository.notesDirectory.appending(path: destination)
            #expect(NSImage(contentsOf: stored) != nil)
            #expect(try repository.list().map(\.title) == ["Note"])
            #expect(throws: NotesRepository.Failure.notAnImage) {
                try repository.addImage(.data(Data("text".utf8)))
            }
        }

        @Test func anImageLineReservesItsHeightUntilTheCaretReachesIt() async throws {
            let destination = try repository.addImage(.data(ImageFixture.png))
            let source = "![](\(destination))\nafter"
            let editor = try EditorFixture(rendering: true, id: "Images.md")
            editor.coordinator.renderer.images.directory = repository.notesDirectory
            editor.install(source: source, id: "Images.md", epoch: 2)
            await editor.coordinator.renderer.loadImages()
            editor.caret(at: editor.length)

            guard case .image(let picture) = editor.decoration(at: 0)?.shape else {
                Issue.record("no picture")
                return
            }
            #expect(picture.size == CGSize(width: 408, height: 100))
            #expect(picture.image != nil)
            #expect(editor.text.textHeight(upTo: 1000) > 100)

            editor.caret(at: 0)
            #expect(editor.decoration(at: 0) == nil)
            #expect(editor.text.string == source)
        }

        @Test func aPictureFollowsItsLineAndGoesAwayOffscreen() async throws {
            let destination = try repository.addImage(.data(ImageFixture.png))
            let editor = try EditorFixture(rendering: true, id: "Follow.md")
            editor.coordinator.renderer.images.directory = repository.notesDirectory
            let after = String(repeating: "after\n", count: 200)
            editor.install(source: "top\n![](\(destination))\n" + after, id: "Follow.md", epoch: 2)
            // AppKit lays out an edit on a later turn of the run loop.
            func shown(until matches: ([NotePictureView]) -> Bool) async throws -> NotePictureView? {
                for _ in 0..<200 {
                    editor.window.displayIfNeeded()
                    let views = editor.text.subviews.compactMap { $0 as? NotePictureView }
                    if matches(views) { return views.first }
                    try await Task.sleep(for: .milliseconds(10))
                }
                Issue.record("the pictures never matched")
                return nil
            }
            editor.caret(at: 0)
            _ = try await shown { $0.count == 1 && $0[0].image == nil }
            await editor.coordinator.renderer.loadImages()
            let start = try #require(try await shown { $0.count == 1 && $0[0].image != nil }).frame

            editor.type("one\ntwo\n")
            let moved = try #require(
                try await shown { $0.first.map { $0.frame.minY > start.minY + 20 } == true }
            )
            .frame
            #expect(moved.size == start.size)

            editor.text.scroll(CGPoint(x: 0, y: 2000))
            _ = try await shown { $0.isEmpty }
            editor.text.scroll(.zero)
            _ = try await shown { $0.map(\.frame) == [moved] }

            editor.caret(at: try editor.range(of: "![](").location)
            _ = try await shown { $0.isEmpty }
        }

        @Test(arguments: [(2000, 960), (300, 300)])
        func aPictureIsShrunkOutsideTheAppAndKeepsItsTransparency(width: Int, expected: Int) async throws {
            let context = try #require(
                CGContext(
                    data: nil, width: width, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let png = NSBitmapImageRep(cgImage: try #require(context.makeImage()))
            let url = files.root.appending(path: "shot.png")
            try #require(png.representation(using: .png, properties: [:])).write(to: url)

            let image = try #require(await NoteImages.shrunk(url))
            #expect(image.width == expected)
            let corner = NSBitmapImageRep(cgImage: image).colorAt(x: 0, y: 0)
            #expect(corner?.alphaComponent == 0)
        }

        @Test(arguments: [
            "Attachments/gone.png", "../secret.png", "https://example.com/a.png", "/etc/a.png"
        ])
        func aPictureOutsideTheFolderOrMissingStaysText(destination: String) throws {
            _ = try repository.create()
            try ImageFixture.png.write(to: files.root.appending(path: "secret.png"))
            let images = NoteImages()
            images.directory = repository.notesDirectory
            #expect(images.picture(for: destination) == nil)
        }

        @Test func pastingPrefersTextAndLinksEachPictureOnItsOwnLine() async throws {
            let editor = try EditorFixture(source: "before", rendering: true, id: "Paste.md")
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            board.clearContents()
            board.setData(ImageFixture.png, forType: .png)
            #expect(!editor.text.pasteImages(from: board))

            let (added, report) = AsyncStream.makeStream(of: [NotesRepository.ImageSource].self)
            editor.coordinator.parent.onImages = { images in
                report.yield(images)
                return []
            }
            #expect(editor.text.readablePasteboardTypes.contains(.png))
            #expect(editor.text.pasteImages(from: board))
            var received = added.makeAsyncIterator()
            #expect(await received.next() == [.data(ImageFixture.png)])
            board.setString("cells", forType: .string)
            #expect(!editor.text.pasteImages(from: board))

            editor.caret(at: editor.length)
            editor.text.insertImages(["a.png", "b.png"])
            #expect(editor.text.string == "before\n![](a.png)\n![](b.png)\n")
            #expect(editor.text.selectedRange().location == editor.length)
            editor.undo.undo()
            #expect(editor.text.string == "before")
        }

        @Test func aPDFCarriesThePicture() async throws {
            let destination = try repository.addImage(.data(ImageFixture.png))
            let data = try #require(
                await NotePDF.data(
                    source: "# Shot\n![](\(destination))\nafter", imageDirectory: repository.notesDirectory))
            let page = try #require(PDFDocument(data: data)?.page(at: 0))
            let bounds = page.bounds(for: .mediaBox)
            #expect(bounds.height > 200)
            #expect(page.string?.contains("Attachments") == false)
            let shot = page.thumbnail(of: bounds.size, for: .mediaBox)
            let bitmap = try #require(shot.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            let warm = (0..<bitmap.pixelsHigh).filter {
                guard let color = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: $0) else { return false }
                return color.redComponent > 0.8 && color.blueComponent < 0.4
            }
            let cool = (0..<bitmap.pixelsHigh).filter {
                guard let color = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: $0) else { return false }
                return color.redComponent < 0.5 && color.blueComponent > 0.6
            }
            // Orange is the picture's top half, so it comes first when drawn the right way up.
            #expect(try #require(warm.first) < #require(cool.first))
        }
    }
}
