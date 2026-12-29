import Foundation

/// The pictures beside the notes, by file name; one deleted on another Mac goes to the Trash here.
@MainActor
final class NoteImageSyncSource: SyncSource {
    let id = SyncSourceID.noteImages
    private let store: NotesStore
    /// Vouches for the notes folder, so a replaced one pauses the pictures too.
    private let notes: NoteSyncSource
    /// Kept between snapshots, so saving a note never reads every picture again.
    private var held: [String: Held] = [:]

    private struct Held: Sendable {
        let stamp: NotesRepository.ImageStamp
        let version: String
    }

    init(store: NotesStore, notes: NoteSyncSource) {
        self.store = store
        self.notes = notes
    }

    func observe() {
        _ = store.summaries
        _ = store.notesDirectory
        _ = store.imagesRevision
    }

    /// No folder means no pictures yet, unless this Mac synced one: then it is missing, not empty.
    func snapshot() async -> [String: String]? {
        let folder = notes.directory
        guard await notes.isCurrentFolder(folder) else { return nil }
        let repository = NotesRepository(notesDirectory: folder)
        let identity = await NoteSyncSource.folderID(at: repository.imagesDirectory)
        let previous = notes.syncState.state.ledger.folderIDs[id.rawValue]
        guard previous == nil || previous == identity else { return nil }
        guard let identity else { return [:] }
        guard let images = await Self.read(repository, known: held),
            await notes.isCurrentFolder(folder)
        else { return nil }
        held = images
        if previous == nil { notes.syncState.update { $0.ledger.folderIDs[id.rawValue] = identity } }
        return images.mapValues(\.version)
    }

    func payload(for key: String) async -> Data? {
        let folder = notes.directory
        guard await notes.isCurrentFolder(folder) else { return nil }
        return await Self.data(of: key, in: NotesRepository(notesDirectory: folder))
    }

    func apply(_ changes: SyncChanges) async -> Set<String> {
        let everything = Set(changes.upserts.keys).union(changes.deletions)
        guard await notes.isCurrentFolder(notes.directory) else { return everything }
        let images = changes.upserts.filter { NotesRepository.isImageName($0.key) }
        return await store.applySyncedImages(images, trashing: changes.deletions) ? [] : everything
    }

    @concurrent
    private static func read(
        _ repository: NotesRepository, known: [String: Held]
    ) async -> [String: Held]? {
        guard let stamps = try? repository.imageStamps() else { return nil }
        var images: [String: Held] = [:]
        for (name, stamp) in stamps {
            if let old = known[name], old.stamp == stamp {
                images[name] = old
            } else {
                guard let data = try? repository.imageData(named: name) else { return nil }
                images[name] = Held(stamp: stamp, version: SyncVersion.of(data))
            }
        }
        return images
    }

    @concurrent
    private static func data(of name: String, in repository: NotesRepository) async -> Data? {
        try? repository.imageData(named: name)
    }
}
