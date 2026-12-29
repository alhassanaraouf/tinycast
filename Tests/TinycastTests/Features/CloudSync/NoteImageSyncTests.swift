import Foundation
import Testing

@testable import Tinycast

extension CloudSyncTests {
    @MainActor
    @Suite("Pictures in notes")
    struct NoteImageSyncTests {
        private let scratch: ScratchDirectory
        private let library: PictureLibrary

        init() throws {
            scratch = try ScratchDirectory("note-images")
            library = try PictureLibrary(in: scratch.url)
        }

        @Test func aPictureArrivesOnceAndNeverEchoes() async throws {
            let revision = library.store.imagesRevision
            try await library.receive(
                notes: ["Trip.md": "![](Attachments/a.png)"],
                images: ["a.png": "one", "../b.png": "outside", "run.sh": "code", ".c.png": "hidden"])

            #expect(library.pictures() == ["a.png": "one"])
            #expect(library.store.imagesRevision > revision)
            #expect(try await library.pendingUploads().isEmpty)
            #expect(library.state.state.deferred.isEmpty)
            #expect(library.state.state.ledger.overview().counts[.notes]?.local == 1)
        }

        @Test func aPictureAddedHereUploadsWithItsContents() async throws {
            try await library.receive(notes: ["Trip.md": "text"])
            try library.write("two", to: "b.png")
            let name = SyncSourceID.noteImages.recordName(for: "b.png")
            #expect(try await library.pendingUploads() == [name: .save])
            #expect(await library.images.payload(for: "b.png") == Data("two".utf8))
            #expect(await library.images.payload(for: "../Trip.md") == nil)
        }

        @Test func aNoteTrashedElsewhereTakesItsPicture() async throws {
            try await library.receive(
                notes: ["Trip.md": "![](Attachments/a.png)", "Other.md": "text"], images: ["a.png": "one"])
            try await library.receive(deletingNotes: ["Trip.md"], deletingImages: ["a.png"])

            #expect(library.pictures().isEmpty)
            #expect(try library.trashed() == ["Trip.md", "a.png"])
            #expect(try await library.pendingUploads().isEmpty)
        }

        @Test func aPictureStillLinkedHereOutlivesItsDeletionAndUploadsAgain() async throws {
            try await library.receive(
                notes: ["Trip.md": "![](Attachments/a.png)"], images: ["a.png": "one"])
            try await library.receive(deletingImages: ["a.png"])

            #expect(library.pictures() == ["a.png": "one"])
            #expect(
                try await library.pendingUploads()
                    == [SyncSourceID.noteImages.recordName(for: "a.png"): .save])
        }

        @Test func aReplacedPictureGoesToTheTrash() async throws {
            try await library.receive(notes: ["Trip.md": "text"])
            try library.write("mine", to: "a.png")
            try await library.receive(images: ["a.png": "theirs"])

            #expect(library.pictures() == ["a.png": "theirs"])
            #expect(try library.trashed() == ["a.png"])
        }

        @Test func aMissingOrReplacedFolderPausesInsteadOfDeleting() async throws {
            #expect(await library.images.snapshot() == nil)
            _ = await library.notes.snapshot()
            #expect(await library.images.snapshot() == [:])
            try await library.receive(images: ["a.png": "one"])
            let folder = library.directory.appending(path: "Attachments")
            try FileManager.default.moveItem(at: folder, to: scratch.url.appending(path: "Away"))
            #expect(await library.images.snapshot() == nil)
            try library.write("two", to: "b.png")
            #expect(await library.images.snapshot() == nil)

            library.state.update { $0.ledger.forget(.notes) }
            _ = await library.notes.snapshot()
            #expect(await library.images.snapshot()?.keys.sorted() == ["b.png"])
        }

        @Test func anArrivingPictureShowsInTheOpenNote() async throws {
            let editor = try EditorFixture(rendering: true, id: "Open.md")
            editor.coordinator.renderer.images.directory = library.directory
            editor.install(source: "![](Attachments/a.png)\nafter", id: "Open.md", epoch: 2)
            editor.caret(at: editor.length)
            #expect(editor.decoration(at: 0) == nil)

            #expect(await library.store.applySyncedImages(["a.png": ImageFixture.png], trashing: []))
            editor.coordinator.renderer.reloadImages()
            #expect(editor.decoration(at: 0) != nil)
        }
    }
}

@MainActor
private struct PictureLibrary {
    let directory: URL
    let store: NotesStore
    let state: CloudSyncStateStore
    let notes: NoteSyncSource
    let images: NoteImageSyncSource
    private let trash: URL
    private let assets: URL

    init(in root: URL) throws {
        directory = root.appending(path: "Notes", directoryHint: .isDirectory)
        assets = root.appending(path: "Assets", directoryHint: .isDirectory)
        let trash = root.appending(path: "Trash", directoryHint: .isDirectory)
        self.trash = trash
        for folder in [directory, trash] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        state = CloudSyncStateStore(directory: root.appending(path: "CloudSync"))
        store = NotesStore(
            repository: NotesRepository(notesDirectory: directory) { url in
                try FileManager.default.moveItem(at: url, to: trash.appending(path: url.lastPathComponent))
            })
        notes = NoteSyncSource(store: store, syncState: state)
        images = NoteImageSyncSource(store: store, notes: notes)
        state.update { $0.ledger.join([.notes]) }
    }

    func receive(
        notes: [String: String] = [:], images: [String: String] = [:], deletingNotes: [String] = [],
        deletingImages: [String] = []
    ) async throws {
        // Pictures first, as nothing promises the order they are fetched in.
        let items =
            images.map { (SyncSourceID.noteImages, $0.key, $0.value) }
            + notes.map { (SyncSourceID.notes, $0.key, $0.value) }
        let records = try items.map { source, key, text in
            try CloudSyncRecordCodec.record(
                named: source.recordName(for: key), systemFields: nil, key: key, payload: Data(text.utf8),
                modifiedAt: .distantPast, assetDirectory: assets)
        }
        let session = CloudSyncSession(
            store: state, sources: [self.notes, self.images], isEnabled: { _ in true }, onEvent: { _ in })
        _ = await self.notes.snapshot()
        await session.receive(
            records,
            deletions: deletingImages.map(SyncSourceID.noteImages.recordName(for:))
                + deletingNotes.map(SyncSourceID.notes.recordName(for:)))
    }

    /// What the next scan would send to iCloud.
    func pendingUploads() async throws -> [String: SyncLedger.Pending] {
        var ledger = state.state.ledger
        for source in [notes, images] as [any SyncSource] {
            let snapshot = try #require(await source.snapshot())
            _ = ledger.record(snapshot, of: source.id, now: .now, includes: { _ in true })
        }
        return ledger.pendingChanges
    }

    func write(_ text: String, to name: String) throws {
        let folder = directory.appending(path: "Attachments", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: folder.appending(path: name))
    }

    func pictures() -> [String: String] {
        let folder = directory.appending(path: "Attachments", directoryHint: .isDirectory)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.reduce(into: [:]) {
            $0[$1] = try? String(contentsOf: folder.appending(path: $1), encoding: .utf8)
        }
    }

    func trashed() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: trash.path).sorted()
    }
}
