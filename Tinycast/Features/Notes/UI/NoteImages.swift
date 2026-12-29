import AppKit
import ImageIO

/// The pictures the open note shows, shrunk outside the app and shown once they arrive.
@MainActor
final class NoteImages {
    /// The narrowest window's text width, so a picture never has to be laid out again on a resize.
    private static let bounds = CGSize(
        width: Theme.Size.noteWindow.width - Theme.Size.noteEditorInset * 2, height: 480)
    /// `bounds` at 2x.
    private nonisolated static let maxPixel = 960

    /// Destinations are relative to it, and nothing outside it is ever read.
    var directory: URL? {
        didSet { if directory != oldValue { removeAll() } }
    }
    var onLoad: (() -> Void)?

    private var pictures: [String: NotePicture] = [:]
    private var loads: [String: Task<Void, Never>] = [:]

    isolated deinit {
        for load in loads.values { load.cancel() }
    }

    func removeAll() {
        for load in loads.values { load.cancel() }
        loads = [:]
        pictures = [:]
    }

    /// Nil for a file that is missing or no image, whose line then stays text.
    func picture(for destination: String) -> NotePicture? {
        if let picture = pictures[destination] { return picture }
        guard let url = fileURL(for: destination) else { return nil }
        guard let pixels = ImageThumbnail.pixelSize(of: url) else { return nil }
        let placeholder = NotePicture(size: Self.fitted(pixels), image: nil)
        pictures[destination] = placeholder
        loads[destination] = Task { [weak self] in
            guard let image = await Self.shrunk(url), !Task.isCancelled, let self else { return }
            loads[destination] = nil
            // From the decoded image, since the file's own size ignores a photo's rotation.
            let size = Self.fitted(CGSize(width: image.width, height: image.height))
            pictures[destination] = NotePicture(size: size, image: image)
            onLoad?()
        }
        return placeholder
    }

    /// For the PDF, which draws once and cannot wait for a picture afterwards.
    func load(_ destinations: [String]) async {
        for destination in destinations {
            _ = picture(for: destination)
            await loads[destination]?.value
        }
    }

    /// The helper decodes the original, so a large photo never fills this app's memory.
    @concurrent
    nonisolated static func shrunk(_ url: URL) async -> CGImage? {
        let file = FileManager.default.temporaryDirectory
            .appending(path: "NoteImages/\(UUID().uuidString).png")
        // The mapping outlives the file, so nothing is left on disk to clean up later.
        defer { try? FileManager.default.removeItem(at: file) }
        let copy = ImageDerivative(at: file, edge: maxPixel, copiesSmaller: true)
        guard await ImageThumbnail.makeCopy(copy, of: url, helper: HelperExecutable.clipboard),
            let data = try? Data(contentsOf: file, options: .alwaysMapped),
            let source = CGImageSourceCreateWithData(data as CFData, nil)
        else { return nil }
        // Decoded only to be shown, so only the mapped file stays behind it.
        return CGImageSourceCreateImageAtIndex(
            source, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    private func fileURL(for destination: String) -> URL? {
        guard let directory, let path = destination.removingPercentEncoding, !path.hasPrefix("/"),
            URL(string: destination)?.scheme == nil
        else { return nil }
        let root = directory.resolvingSymlinksInPath().path(percentEncoded: false)
        let url = directory.appending(path: path).standardizedFileURL.resolvingSymlinksInPath()
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return url.path(percentEncoded: false).hasPrefix(prefix) ? url : nil
    }

    private static func fitted(_ size: CGSize) -> CGSize {
        let scale = min(1, bounds.width / max(1, size.width), bounds.height / max(1, size.height))
        return CGSize(
            width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
    }
}

/// Its laid-out size, and the image once decoded.
struct NotePicture: Sendable, Hashable {
    let size: CGSize
    let image: CGImage?

    func hash(into hasher: inout Hasher) {
        hasher.combine(size.width)
        hasher.combine(size.height)
    }
}
