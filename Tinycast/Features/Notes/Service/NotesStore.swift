import Foundation

@MainActor
@Observable
final class NotesStore {
    enum Issue: Sendable {
        case load(NotesRepository.Failure)
        case save(NotesRepository.Failure)
        case operation(NotesRepository.Failure)
    }

    /// What an undo needs to put a trashed note back; the file itself stays in the Trash.
    struct TrashedNote: Sendable, Equatable {
        let document: NoteDocument
        let wasActive: Bool
        let wasPinned: Bool
        /// The pictures that went with it, by file name.
        let images: [String: Data]
    }

    private(set) var summaries: [NoteSummary] = []
    /// By filename, like the active note, so a rename has to carry the pin along.
    private(set) var pinned: Set<NoteID>
    private(set) var history = NoteHistory()
    @ObservationIgnored private(set) var lastTrashed: TrashedNote?
    private(set) var activeID: NoteID?
    private(set) var source = ""
    private(set) var editorEpoch = 0
    /// Bumped when sync changes the pictures, which the open note then shows again.
    private(set) var imagesRevision = 0
    private(set) var isDirty = false
    private(set) var isLoaded = false
    private(set) var searchQuery = ""
    private(set) var searchResults: [NoteSearchResult] = []
    private(set) var isSearching = false
    /// Derived from the live draft, not the last listing, so an unnamed note titles itself as typed.
    var activeTitle: String {
        guard let activeID else { return String(localized: "Notes") }
        let title =
            summaries.first(where: { $0.id == activeID })?.title
            ?? URL(fileURLWithPath: activeID.rawValue).deletingPathExtension().lastPathComponent
        guard NoteTitle.isUnnamed(title) else { return title }
        return NoteTitle.firstLine(of: source) ?? NoteTitle.displayName(title)
    }
    var activeFileURL: URL? { activeID.map(repository.fileURL(for:)) }
    private(set) var notesDirectory: URL
    var onIssue: ((Issue) -> Void)?

    private var repository: NotesRepository
    private let loadSelection: @Sendable () -> NoteID?
    private let saveSelection: @Sendable (NoteID?) -> Void
    private let savePinned: @Sendable (Set<NoteID>) -> Void
    @ObservationIgnored private var saveDebounce: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var searchWorker: Task<[NoteSearchResult], Never>?
    private var saveFailed = false
    /// A folder change that waits on a draft the old folder could not take yet.
    @ObservationIgnored private var pendingRelocation: NotesRepository?
    /// A create already committed to disk whose selection was blocked by a late edit.
    @ObservationIgnored private var pendingCreation: NoteDocument?
    private var searchGeneration = 0
    @ObservationIgnored private var sourceRevision = 0

    private var selection: (URL, NoteID?, Int) { (notesDirectory, activeID, editorEpoch) }

    init(
        repository: NotesRepository,
        loadSelection: @escaping @Sendable () -> NoteID? = { nil },
        saveSelection: @escaping @Sendable (NoteID?) -> Void = { _ in },
        pinned: Set<NoteID> = [],
        savePinned: @escaping @Sendable (Set<NoteID>) -> Void = { _ in }
    ) {
        self.repository = repository
        self.loadSelection = loadSelection
        self.saveSelection = saveSelection
        self.pinned = pinned
        self.savePinned = savePinned
        notesDirectory = repository.notesDirectory
    }

    isolated deinit {
        saveDebounce?.cancel()
        searchTask?.cancel()
        searchWorker?.cancel()
    }

    func start() async -> Bool {
        if let saveTask { await saveTask.value }
        return await reload()
    }

    /// Moves to another folder once the open draft is saved where it was, then the new one lists.
    func relocate(to repository: NotesRepository) async {
        pendingRelocation = nil
        guard repository.notesDirectory != notesDirectory else { return }
        guard await flush() else {
            pendingRelocation = repository
            return
        }
        cancelSearch()
        self.repository = repository
        notesDirectory = repository.notesDirectory
        guard isLoaded else { return }
        // Cleared first, so a folder that fails to load leaves no old note to save into it.
        apply(nil, summaries: [])
        history = NoteHistory()
        _ = await reload(preferredID: nil)
    }

    func reload() async -> Bool {
        await reload(preferredID: activeID ?? loadSelection())
    }

    func updateSource(_ updated: String) {
        guard activeID != nil, updated != source else { return }
        source = updated
        sourceRevision &+= 1
        isDirty = true
        saveFailed = false
        scheduleSave()
    }

    @discardableResult
    func retrySave() async -> Bool {
        saveFailed = false
        return await flush()
    }

    /// The one place a write starts, so a debounced save and a flush can never overlap on one file.
    @discardableResult
    func flush() async -> Bool {
        saveDebounce?.cancel()
        saveDebounce = nil
        // Two rounds: one for a write already in flight, one for an edit that landed while it ran.
        for _ in 0..<2 {
            if let saveTask {
                await saveTask.value
                continue
            }
            guard isDirty, !saveFailed else { break }
            let task = Task { [weak self] in
                await self?.write()
                self?.saveTask = nil
            }
            saveTask = task
            await task.value
        }
        return !isDirty
    }

    @discardableResult
    func create(title: String = NoteTitle.untitled, source: String = "") async -> Bool {
        if let pendingCreation, pendingCreation.source == source,
            pendingCreation.id.rawValue.hasPrefix(title),
            summaries.contains(where: { $0.id == pendingCreation.id })
        {
            return await select(pendingCreation.id)
        }
        let original = selection
        guard await flush(), original == selection, !Task.isCancelled else { return false }
        cancelSearch()
        let repository = repository
        let revision = sourceRevision
        let result = await detached {
            let document = try repository.create(title: title, source: source)
            return (document, try repository.list())
        } recover: {
            repository.notesDirectory
        }
        guard original == selection, !Task.isCancelled else { return false }
        switch result {
        case .success(let (document, listing)):
            if revision != sourceRevision {
                pendingCreation = document
                summaries = listing
                guard await flush(), original == selection, !Task.isCancelled else { return false }
                apply(document, summaries: summaries)
            } else {
                apply(document, summaries: listing)
            }
            return true
        case .failure(let failure):
            publish(.operation(failure))
            return false
        }
    }

    /// Opens the note already named `title`, or creates it.
    func open(titled title: String) async -> Bool {
        if let existing = summaries.first(where: { $0.title == title }) { return await select(existing.id) }
        return await create(title: title)
    }

    /// Opens a copy beside the original, live draft included; an unnamed copy stays unnamed.
    func duplicate(_ id: NoteID) async -> Bool {
        guard let original = summaries.first(where: { $0.id == id }), let source = await currentSource(of: id)
        else { return false }
        let title = NoteTitle.isUnnamed(original.title) ? NoteTitle.untitled : original.title
        return await create(title: title, source: source)
    }

    /// The live draft for the active note, the file for any other.
    func currentSource(of id: NoteID) async -> String? {
        guard id != activeID else { return source }
        let repository = repository
        let result = await detached {
            try repository.load(id).source
        } recover: {
            repository.fileURL(for: id)
        }
        guard repository.notesDirectory == notesDirectory, !Task.isCancelled else { return nil }
        switch result {
        case .success(let source): return source
        case .failure(let failure):
            publish(.operation(failure))
            return nil
        }
    }

    /// The destinations of what landed; one unreadable picture never costs the others.
    func addImages(_ images: [NotesRepository.ImageSource]) async -> [String] {
        let repository = repository
        var destinations: [String] = []
        for image in images {
            let result = await detached {
                try repository.addImage(image)
            } recover: {
                repository.notesDirectory
            }
            guard repository.notesDirectory == notesDirectory else { return [] }
            switch result {
            case .success(let destination): destinations.append(destination)
            case .failure(let failure): publish(.operation(failure))
            }
        }
        return destinations
    }

    /// Writes imported notes as new files and re-lists, leaving the open draft where it was.
    func importNotes(_ notes: [NotesRepository.Incoming]) async -> Int {
        guard !notes.isEmpty else { return 0 }
        let repository = repository
        let result = await detached {
            (try repository.importNotes(notes), try repository.list())
        } recover: {
            repository.notesDirectory
        }
        guard repository.notesDirectory == notesDirectory, !Task.isCancelled else { return 0 }
        switch result {
        case .success(let payload):
            summaries = payload.1
            return payload.0
        case .failure(let failure):
            publish(.operation(failure))
            return 0
        }
    }

    @discardableResult
    func select(
        _ id: NoteID,
        permitsApply: @MainActor () -> Bool = { true }
    ) async -> Bool {
        guard id != activeID else { return true }
        let original = selection
        guard await flush(), original == selection, !Task.isCancelled else { return false }
        guard permitsApply() else { return false }
        cancelSearch()
        let repository = repository
        let result = await detached {
            try repository.load(id)
        } recover: {
            repository.fileURL(for: id)
        }
        guard permitsApply(), original == selection, !Task.isCancelled else { return false }
        switch result {
        case .success(let document):
            if isDirty {
                guard await flush(), permitsApply(), original == selection, !Task.isCancelled else {
                    return false
                }
            }
            apply(document, summaries: summaries)
            return true
        case .failure(let failure):
            publish(.load(failure))
            return false
        }
    }

    /// Opens the note a step away in the history, which only moves once that note has loaded.
    func step(
        _ direction: NoteHistory.Direction, permitsApply: @MainActor () -> Bool = { true }
    ) async -> Bool {
        guard let (id, stepped) = destination(direction),
            await select(id, permitsApply: permitsApply)
        else { return false }
        history = stepped
        return true
    }

    func canStep(_ direction: NoteHistory.Direction) -> Bool { destination(direction) != nil }

    private func destination(
        _ direction: NoteHistory.Direction
    ) -> (id: NoteID, history: NoteHistory)? {
        history.stepping(direction, from: activeID) { id in summaries.contains { $0.id == id } }
    }

    func setPinned(_ isPinned: Bool, _ id: NoteID) {
        guard isPinned != pinned.contains(id) else { return }
        if isPinned { pinned.insert(id) } else { pinned.remove(id) }
        savePinned(pinned)
    }

    @discardableResult
    func rename(_ id: NoteID, to title: String) async -> NoteID? {
        let repository = repository
        guard await flush(), repository.notesDirectory == notesDirectory, !Task.isCancelled else {
            return nil
        }
        cancelSearch()
        let result = await detached {
            let renamed = try repository.rename(id: id, title: title)
            return (renamed, try repository.list())
        } recover: {
            repository.fileURL(for: id)
        }
        guard repository.notesDirectory == notesDirectory else { return nil }
        switch result {
        case .success(let payload):
            summaries = payload.1
            history.replace(id, with: payload.0)
            if pinned.contains(id) {
                setPinned(false, id)
                setPinned(true, payload.0)
            }
            if id == activeID {
                activeID = payload.0
                saveSelection(payload.0)
            }
            return payload.0
        case .failure(let failure):
            publish(.operation(failure))
            return nil
        }
    }

    @discardableResult
    func trash(_ id: NoteID) async -> Bool {
        guard await flush() else { return false }
        let repository = repository
        let replacesActive = id == activeID
        let result = await detached {
            // An unreadable file can still be trashed; it only has no undo.
            let trashed = try? repository.load(id)
            try repository.trash(id: id)
            let images = trashed.map { repository.trashImages(linkedOnlyBy: $0.source) } ?? [:]
            let summaries = try repository.list()
            let successor = replacesActive ? summaries.first : nil
            return (try successor.map { try repository.load($0.id) }, summaries, trashed, images)
        } recover: {
            repository.fileURL(for: id)
        }
        switch result {
        case .success(let payload):
            cancelSearch()
            // An empty collection is a legal resting state; only creating brings a note back.
            if replacesActive {
                apply(payload.0, summaries: payload.1)
            } else {
                summaries = payload.1
            }
            lastTrashed = payload.2.map {
                TrashedNote(
                    document: $0, wasActive: replacesActive, wasPinned: pinned.contains(id),
                    images: payload.3)
            }
            forget(id)
            return true
        case .failure(let failure):
            publish(.operation(failure))
            return false
        }
    }

    /// Written again rather than taken out of the Trash, which macOS guards; reopened if it was open.
    func restore(_ trashed: TrashedNote) async -> Bool {
        let id = trashed.document.id
        let title = URL(filePath: id.rawValue).deletingPathExtension().lastPathComponent
        // A note that took the name meanwhile keeps it, so the pin must not land on that one.
        let nameIsFree = !summaries.contains { $0.id == id }
        let source = trashed.document.source
        // First, so the note never opens on missing pictures.
        let repository = repository
        let images = await detached {
            try repository.restoreImages(trashed.images)
        } recover: {
            repository.notesDirectory
        }
        if case .failure(let failure) = images {
            publish(.operation(failure))
            return false
        }
        let restored =
            if trashed.wasActive {
                await create(title: title, source: source)
            } else {
                await importNotes([.init(title: title, source: source)]) == 1
            }
        if restored, trashed.wasPinned, nameIsFree { setPinned(true, id) }
        return restored
    }

    private func forget(_ id: NoteID) {
        history.replace(id, with: nil)
        setPinned(false, id)
    }

    // MARK: - Sync

    func syncedSources(createIfMissing: Bool = false) async -> [NoteID: String]? {
        let repository = repository
        let result = await detached {
            let notes = try repository.list(createIfMissing: createIfMissing)
            return try notes.reduce(into: [NoteID: String]()) { sources, summary in
                sources[summary.id] = try repository.load(summary.id).source
            }
        } recover: {
            repository.notesDirectory
        }
        guard repository.notesDirectory == notesDirectory, !Task.isCancelled else { return nil }
        return try? result.get()
    }

    func syncedSource(of id: NoteID) async -> String? {
        let repository = repository
        return try? await detached {
            try repository.load(id).source
        } recover: {
            repository.fileURL(for: id)
        }.get()
    }

    /// Writes what another Mac changed; the open note with unsaved edits keeps them, and wins.
    func applySynced(_ sources: [NoteID: String], trashing trashed: Set<NoteID>) async -> Bool {
        let held = isDirty || saveTask != nil ? activeID : nil
        let writes = sources.filter { $0.key != held }
        let trashing = trashed.filter { $0 != held }
        let repository = repository
        let preferredID = activeID
        let result = await detached {
            for (id, source) in writes { try repository.save(id: id, source: source) }
            for id in trashing where FileManager.default.fileExists(atPath: repository.fileURL(for: id).path)
            {
                try repository.trash(id: id)
            }
            return try repository.load(preferredID: preferredID)
        } recover: {
            repository.notesDirectory
        }
        guard case .success(let (summaries, document)) = result else { return false }
        guard repository.notesDirectory == notesDirectory else { return true }
        for id in trashing { forget(id) }
        guard isLoaded else { return true }
        let touchesActive = preferredID.map { writes[$0] != nil || trashing.contains($0) } ?? false
        if touchesActive, !isDirty, saveTask == nil, preferredID == activeID {
            apply(document, summaries: summaries)
        } else {
            self.summaries = summaries
        }
        return true
    }

    func applySyncedImages(_ images: [String: Data], trashing names: Set<String>) async -> Bool {
        let repository = repository
        let result = await detached {
            try repository.applySyncedImages(images, trashing: names)
        } recover: {
            repository.imagesDirectory
        }
        imagesRevision &+= 1
        guard case .success = result else { return false }
        return true
    }

    /// Renames a note out of the way, so one from another Mac can take its file name.
    func setAside(_ id: NoteID) async -> Bool {
        let title = SyncFileName.conflictStem(id.rawValue)
        return await rename(id, to: String(localized: "\(title) (This Mac)")) != nil
    }

    func updateSearchQuery(_ updated: String) {
        searchQuery = updated
        searchTask?.cancel()
        searchWorker?.cancel()
        searchGeneration &+= 1
        let generation = searchGeneration
        let query = NoteSearch.Query(updated)
        guard !query.isEmpty else {
            searchResults = []
            isSearching = false
            searchTask = nil
            searchWorker = nil
            return
        }
        isSearching = true
        // The previous query's rows must not linger under the new query text.
        searchResults = []
        let repository = repository
        let summaries = summaries
        searchTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(120))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            let worker = Task.detached(priority: .userInitiated) {
                Signposts.interval("Notes.search") {
                    repository.search(query, summaries: summaries)
                }
            }
            self.searchWorker = worker
            let results = await worker.value
            guard !Task.isCancelled, generation == self.searchGeneration else { return }
            self.searchResults = results
            self.isSearching = false
            self.searchWorker = nil
            self.searchTask = nil
        }
    }

    func cancelSearch() {
        searchTask?.cancel()
        searchTask = nil
        searchWorker?.cancel()
        searchWorker = nil
        searchGeneration &+= 1
        searchQuery = ""
        searchResults = []
        isSearching = false
    }

    /// Never cancels an in-flight write; every caller flushes first.
    func stop() {
        saveDebounce?.cancel()
        saveDebounce = nil
        cancelSearch()
    }

    private func reload(preferredID: NoteID?) async -> Bool {
        let repository = repository
        let original = selection
        let revision = sourceRevision
        let reloadSource = !isDirty
        let result = await detached {
            if reloadSource { return try repository.load(preferredID: preferredID) }
            return (try repository.list(), nil)
        } recover: {
            repository.notesDirectory
        }
        guard !Task.isCancelled else { return false }
        guard original == selection, revision == sourceRevision else { return true }
        switch result {
        case .success(let (summaries, document)):
            if reloadSource, !isDirty, saveTask == nil,
                !isLoaded || document?.id != activeID || (document?.source ?? "") != source
            {
                apply(document, summaries: summaries)
            } else {
                self.summaries = summaries
            }
            return true
        case .failure(let failure):
            publish(.load(failure))
            // Only a first load may keep the window shut; a loaded store can still show its draft.
            return isLoaded
        }
    }

    private func scheduleSave() {
        saveDebounce?.cancel()
        saveDebounce = Task { [weak self] in
            guard (try? await Task.sleep(for: .milliseconds(300))) != nil, let self else { return }
            saveDebounce = nil
            await flush()
        }
    }

    private func write() async {
        guard isDirty, let activeID else { return }
        let savedSource = source
        let repository = repository
        let result = await detached {
            try repository.save(id: activeID, source: savedSource)
            return try repository.list()
        } recover: {
            repository.fileURL(for: activeID)
        }
        switch result {
        case .success(let summaries):
            self.summaries = summaries
            isDirty = savedSource != source
            if !isDirty, let pending = pendingRelocation {
                Task { [weak self] in await self?.relocate(to: pending) }
            }
        case .failure(let failure):
            saveFailed = true
            publish(.save(failure))
        }
    }

    private func apply(_ document: NoteDocument?, summaries: [NoteSummary]) {
        pendingCreation = nil
        self.summaries = summaries
        if let activeID, activeID != document?.id { history.left(activeID) }
        activeID = document?.id
        source = document?.source ?? ""
        editorEpoch &+= 1
        isDirty = false
        saveFailed = false
        isLoaded = true
        saveSelection(document?.id)
    }

    private func publish(_ issue: Issue) {
        onIssue?(issue)
    }

    /// Every repository call is blocking IO, so it runs off-main and reports one typed failure.
    private func detached<Value: Sendable>(
        _ work: @escaping @Sendable () throws -> Value,
        recover fileURL: @escaping @Sendable () -> URL
    ) async -> Result<Value, NotesRepository.Failure> {
        await Task.detached(priority: .utility) {
            do {
                return .success(try work())
            } catch let failure as NotesRepository.Failure {
                return .failure(failure)
            } catch {
                return .failure(.io(fileURL: fileURL(), message: error.localizedDescription))
            }
        }.value
    }
}
