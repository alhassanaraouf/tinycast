import Foundation
import ImageIO
import UniformTypeIdentifiers

struct NotesRepository: Sendable {
    typealias TrashOperation = @Sendable (URL) throws -> Void

    enum Failure: Error, LocalizedError, Sendable, Equatable {
        case invalidTitle(String)
        case unreadable(URL)
        case invalidLocation(URL)
        case io(fileURL: URL, message: String)
        case notAnImage

        var errorDescription: String? {
            switch self {
            case .invalidTitle(let title):
                return String(localized: "“\(title)” can't be used as a note title.")
            case .unreadable(let fileURL):
                return String(localized: "The note isn't valid UTF-8. (\(fileURL.lastPathComponent))")
            case .invalidLocation(let fileURL):
                return String(localized: "The note file is outside the notes folder. (\(fileURL.path))")
            case .io(let fileURL, let message):
                return String(localized: "Could not access \(fileURL.path): \(message)")
            case .notAnImage:
                return String(localized: "Tinycast can't read this image.")
            }
        }
    }

    let notesDirectory: URL
    private let trashOperation: TrashOperation

    init(
        notesDirectory: URL,
        trashOperation: @escaping TrashOperation = { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    ) {
        self.notesDirectory = notesDirectory
        self.trashOperation = trashOperation
    }

    func list(createIfMissing: Bool = true) throws(Failure) -> [NoteSummary] {
        try mappedError(at: notesDirectory) {
            if createIfMissing { try ensureDirectory() }
            let keys: Set<URLResourceKey> = [
                .contentModificationDateKey, .isHiddenKey, .isRegularFileKey,
                .isSymbolicLinkKey
            ]
            return try FileManager.default.contentsOfDirectory(
                at: notesDirectory,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles]
            )
            // An unreadable entry is skipped: one bad file must not hide the rest.
            .compactMap { candidate -> NoteSummary? in
                guard candidate.pathExtension.caseInsensitiveCompare("md") == .orderedSame,
                    let values = try? candidate.resourceValues(forKeys: keys),
                    values.isRegularFile == true, values.isSymbolicLink != true,
                    values.isHidden != true,
                    let url = try? validatedFileURL(candidate)
                else { return nil }
                let title = url.deletingPathExtension().lastPathComponent
                return NoteSummary(
                    id: NoteID(rawValue: url.lastPathComponent),
                    title: title,
                    firstLine: NoteTitle.isUnnamed(title) ? firstLine(of: url) : nil,
                    modifiedAt: values.contentModificationDate ?? .distantPast)
            }
            .sorted(by: summaryPrecedes)
        }
    }

    /// A `nil` document is an empty collection, not a failure: creating is always the user's move.
    func load(preferredID: NoteID?) throws(Failure) -> ([NoteSummary], NoteDocument?) {
        let summaries = try list()
        if let preferredID, summaries.contains(where: { $0.id == preferredID }) {
            return (summaries, try load(preferredID))
        }
        guard let first = summaries.first else { return (summaries, nil) }
        return (summaries, try load(first.id))
    }

    func load(_ id: NoteID) throws(Failure) -> NoteDocument {
        let candidate = fileURL(for: id)
        return try mappedError(at: candidate) {
            let url = try validatedFileURL(candidate)
            let data = try Data(contentsOf: url)
            guard let source = String(data: data, encoding: .utf8) else {
                throw Failure.unreadable(url)
            }
            return NoteDocument(id: NoteID(rawValue: url.lastPathComponent), source: source)
        }
    }

    func create(title: String = "Untitled", source: String = "") throws(Failure) -> NoteDocument {
        try mappedError(at: notesDirectory) {
            let url = try claimUniqueURL(base: try validatedTitle(title)) {
                try writeNewFileAtomically(Data(source.utf8), to: $0)
            }
            return try load(NoteID(rawValue: url.lastPathComponent))
        }
    }

    /// One note as a backup carries it, before it has a file to live in.
    struct Incoming: Sendable, Equatable {
        let title: String
        let source: String
    }

    /// Beside the existing notes, never over them; an unusable title is skipped, not fatal.
    func importNotes(_ notes: [Incoming]) throws(Failure) -> Int {
        try mappedError(at: notesDirectory) {
            var imported = 0
            for note in notes {
                guard let base = try? validatedTitle(note.title) else { continue }
                _ = try claimUniqueURL(base: base) {
                    try writeNewFileAtomically(Data(note.source.utf8), to: $0)
                }
                imported += 1
            }
            return imported
        }
    }

    func save(id: NoteID, source: String) throws(Failure) {
        let candidate = fileURL(for: id)
        try mappedError(at: candidate) {
            let url = try validatedFileURL(candidate)
            let data = Data(source.utf8)
            try coordinatedWrite(at: url, options: .forReplacing) { coordinatedURL in
                try data.write(to: try validatedFileURL(coordinatedURL), options: .atomic)
            }
        }
    }

    func rename(id: NoteID, title: String) throws(Failure) -> NoteID {
        let candidate = fileURL(for: id)
        return try mappedError(at: candidate) {
            let sourceURL = try validatedFileURL(candidate)
            let base = try validatedTitle(title)
            // Exact, not folded: a change of case or accents alone is a rename the user asked for.
            guard base + ".md" != id.rawValue else { return id }
            let destination = try claimUniqueURL(base: base, renaming: id) { destination in
                try coordinatedWrite(at: sourceURL, options: .forMoving) { coordinatedURL in
                    try FileManager.default.moveItem(
                        at: try validatedFileURL(coordinatedURL), to: destination)
                }
            }
            return NoteID(rawValue: destination.lastPathComponent)
        }
    }

    func trash(id: NoteID) throws(Failure) {
        let candidate = fileURL(for: id)
        try mappedError(at: candidate) {
            let url = try validatedFileURL(candidate)
            try coordinatedWrite(at: url, options: .forDeleting) { coordinatedURL in
                try trashOperation(try validatedFileURL(coordinatedURL))
            }
        }
    }

    // MARK: - Images

    /// Beside the notes in a folder of its own, which the note listing never enters.
    static let imagesFolder = "Attachments"

    var imagesDirectory: URL {
        notesDirectory.appending(path: Self.imagesFolder, directoryHint: .isDirectory)
    }

    enum ImageSource: Sendable, Equatable {
        case file(URL)
        case data(Data)
    }

    /// Copies a picture in under a name of its own and returns the destination a note links it by.
    func addImage(_ image: ImageSource) throws(Failure) -> String {
        let folder = imagesDirectory
        return try mappedError(at: folder) {
            var data =
                switch image {
                case .file(let url): try Data(contentsOf: url, options: .mappedIfSafe)
                case .data(let data): data
                }
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                CGImageSourceGetCount(source) > 0, let type = CGImageSourceGetType(source)
            else { throw Failure.notAnImage }
            var fileExtension = UTType(type as String)?.preferredFilenameExtension ?? "png"
            // Pasteboards hand screenshots over as uncompressed TIFF.
            if case .data = image, type as String != UTType.png.identifier {
                data = try Self.png(from: source)
                fileExtension = "png"
            }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let name = "\(UUID().uuidString).\(fileExtension)"
            try data.write(to: folder.appending(path: name), options: .atomic)
            return "\(Self.imagesFolder)/\(name)"
        }
    }

    /// Trashes what only the trashed note linked, and returns the contents for an undo.
    func trashImages(linkedOnlyBy source: String) -> [String: Data] {
        guard let files = try? imageFiles() else { return [:] }
        return trashUnlinked(
            files.filter { file in
                Self.spellings(of: file).contains {
                    source.localizedCaseInsensitiveContains("\(Self.imagesFolder)/\($0)")
                }
            })
    }

    private func trashUnlinked(_ files: [URL]) -> [String: Data] {
        // A note that can't be read may link any of them, so then every picture stays.
        guard !files.isEmpty, let notes = try? list().map({ try load($0.id).source }) else { return [:] }
        var trashed: [String: Data] = [:]
        for file in files {
            let names = Self.spellings(of: file)
            guard
                !notes.contains(where: { note in
                    names.contains(where: note.localizedCaseInsensitiveContains)
                }),
                // Mapped, so holding pictures for an undo costs no memory; it outlives the move.
                let data = try? Data(contentsOf: file, options: .mappedIfSafe),
                (try? coordinatedWrite(at: file, options: .forDeleting, trashOperation)) != nil
            else { continue }
            trashed[file.lastPathComponent] = data
        }
        return trashed
    }

    /// Throws when the folder is missing or a link, which would lead outside the notes folder.
    private func imageFiles() throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let folder = imagesDirectory
        guard try folder.resourceValues(forKeys: keys).isSymbolicLink == false else {
            throw Failure.invalidLocation(folder)
        }
        return try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        ).filter { try $0.resourceValues(forKeys: keys).isRegularFile == true }
    }

    /// Changes whenever a picture's contents might have.
    struct ImageStamp: Sendable, Equatable {
        let size: Int?
        let modifiedAt: Date?
    }

    func imageStamps() throws -> [String: ImageStamp] {
        try imageFiles().reduce(into: [:]) { stamps, file in
            guard Self.isImageName(file.lastPathComponent) else { return }
            let values = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            stamps[file.lastPathComponent] = ImageStamp(
                size: values.fileSize, modifiedAt: values.contentModificationDate)
        }
    }

    func imageData(named name: String) throws -> Data {
        guard let file = try imageFiles().first(where: { $0.lastPathComponent == name }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return try Data(contentsOf: file, options: .mappedIfSafe)
    }

    /// Checked before a name from another Mac may become a file here.
    static func isImageName(_ name: String) -> Bool {
        !name.hasPrefix(".") && !name.contains("/") && !name.contains("\0") && name.utf8.count < 255
            && UTType(filenameExtension: (name as NSString).pathExtension)?.conforms(to: .image) == true
    }

    /// A picture replaced goes to the Trash, and one a note here still links is never trashed.
    func applySyncedImages(_ images: [String: Data], trashing names: Set<String>) throws(Failure) {
        let folder = imagesDirectory
        try mappedError(at: folder) {
            if !images.isEmpty {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            guard FileManager.default.fileExists(atPath: folder.path) else { return }
            let files = try imageFiles()
            for (name, data) in images {
                let file = folder.appending(path: name, directoryHint: .notDirectory)
                if FileManager.default.fileExists(atPath: file.path) {
                    guard try Data(contentsOf: file, options: .mappedIfSafe) != data else { continue }
                    try coordinatedWrite(at: file, options: .forDeleting, trashOperation)
                }
                try data.write(to: file, options: .atomic)
            }
            _ = trashUnlinked(files.filter { names.contains($0.lastPathComponent) })
        }
    }

    /// Puts pictures back under their own names, never over one already there.
    func restoreImages(_ images: [String: Data]) throws(Failure) {
        guard !images.isEmpty else { return }
        let folder = imagesDirectory
        try mappedError(at: folder) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (name, data) in images {
                let file = folder.appending(path: name)
                guard !FileManager.default.fileExists(atPath: file.path) else { continue }
                try data.write(to: file, options: .atomic)
            }
        }
    }

    /// A link may carry the name as it is or percent-encoded.
    private static func spellings(of file: URL) -> [String] {
        let name = file.lastPathComponent
        return [name, name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name]
    }

    private static func png(from source: CGImageSource) throws -> Data {
        let data = NSMutableData()
        guard
            let destination = CGImageDestinationCreateWithData(
                data, UTType.png.identifier as CFString, 1, nil)
        else { throw Failure.notAnImage }
        CGImageDestinationAddImageFromSource(destination, source, 0, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure.notAnImage }
        return data as Data
    }

    func search(
        _ query: NoteSearch.Query,
        summaries: [NoteSummary],
        limit: Int = 200
    ) -> [NoteSearchResult] {
        guard !query.isEmpty, limit > 0 else { return [] }
        var results: [NoteSearchResult] = []
        for summary in summaries {
            if Task.isCancelled { break }
            let source = try? load(summary.id).source
            if let result = NoteSearch.match(query: query, summary: summary, source: source) {
                results.append(result)
            }
        }
        return Array(results.sorted(by: NoteSearch.precedes).prefix(limit))
    }

    func fileURL(for id: NoteID) -> URL {
        notesDirectory.appendingPathComponent(id.rawValue)
    }

    /// Only an unnamed note pays for this, and only for the head of its file.
    private func firstLine(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: NoteTitle.headByteCount), !head.isEmpty
        else { return nil }
        // A fixed-size read can land mid-character, so back off to the last complete one.
        for dropped in 0...3 where head.count > dropped {
            if let text = String(bytes: head.dropLast(dropped), encoding: .utf8) {
                return NoteTitle.firstLine(of: text)
            }
        }
        return nil
    }

    private func ensureDirectory() throws {
        try FileManager.default.createDirectory(
            at: notesDirectory, withIntermediateDirectories: true)
    }

    /// Claims the first free `<base>.md`, `<base> 2.md`, …; a lost race only advances the suffix.
    private func claimUniqueURL(
        base: String,
        renaming id: NoteID? = nil,
        _ claim: (URL) throws -> Void
    ) throws -> URL {
        let occupied = Set(try list().lazy.filter { $0.id != id }.map { folded($0.id.rawValue) })
        var suffix = 1
        while true {
            let candidate = uniqueCandidate(base: base, suffix: suffix)
            let name = folded(candidate.lastPathComponent)
            // A case-only rename collides with its own file, which the move then replaces in place.
            let isSelf = id.map { name == folded($0.rawValue) } ?? false
            guard !occupied.contains(name),
                isSelf || !FileManager.default.fileExists(atPath: candidate.path)
            else {
                suffix += 1
                continue
            }
            do {
                try claim(candidate)
                return candidate
            } catch {
                guard !isSelf, FileManager.default.fileExists(atPath: candidate.path) else {
                    throw error
                }
                suffix += 1
            }
        }
    }

    private func validatedFileURL(_ candidate: URL) throws -> URL {
        let standardized = candidate.standardizedFileURL
        let resolved = standardized.resolvingSymlinksInPath()
        let expectedParent = notesDirectory.standardizedFileURL.resolvingSymlinksInPath()
        guard resolved.deletingLastPathComponent().path == expectedParent.path,
            standardized.lastPathComponent == candidate.lastPathComponent,
            standardized.pathExtension.caseInsensitiveCompare("md") == .orderedSame
        else { throw Failure.invalidLocation(candidate) }
        return standardized
    }

    private func validatedTitle(_ raw: String) throws -> String {
        var title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.lowercased().hasSuffix(".md") { title.removeLast(3) }
        title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title != ".", title != "..", !title.hasPrefix("."),
            !title.contains("/"), !title.contains("\0")
        else { throw Failure.invalidTitle(raw) }
        return title
    }

    private func uniqueCandidate(base: String, suffix: Int) -> URL {
        let suffixText = suffix == 1 ? "" : " \(suffix)"
        return notesDirectory.appendingPathComponent("\(base)\(suffixText).md")
    }

    private func summaryPrecedes(_ lhs: NoteSummary, _ rhs: NoteSummary) -> Bool {
        if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt > rhs.modifiedAt }
        return lhs.displayTitle.localizedCaseInsensitiveCompare(rhs.displayTitle) == .orderedAscending
    }

    private func folded(_ value: String) -> String {
        value.folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: Locale(identifier: "en_US_POSIX"))
    }

    private func writeNewFileAtomically(_ data: Data, to destination: URL) throws {
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(
            ".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporary, options: .atomic)
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private func coordinatedWrite<Value>(
        at fileURL: URL,
        options: NSFileCoordinator.WritingOptions,
        _ mutation: (URL) throws -> Value
    ) throws -> Value {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var result: Result<Value, Swift.Error>?
        coordinator.coordinate(
            writingItemAt: fileURL,
            options: options,
            error: &coordinationError
        ) { coordinatedURL in
            result = Result { try mutation(coordinatedURL) }
        }
        if let result { return try result.get() }
        if let coordinationError { throw coordinationError }
        throw CocoaError(.fileWriteUnknown)
    }

    private func mappedError<Value>(
        at fileURL: URL,
        _ operation: () throws -> Value
    ) throws(Failure) -> Value {
        do {
            return try operation()
        } catch let failure as Failure {
            throw failure
        } catch {
            throw .io(fileURL: fileURL, message: error.localizedDescription)
        }
    }
}
