import AppKit

/// The pictures the open note shows, decoded off the main actor and drawn once they arrive.
@MainActor
final class NoteImages {
    /// The narrowest window's text width, so a picture never has to be laid out again on a resize.
    private static let bounds = CGSize(
        width: Theme.Size.noteWindow.width - Theme.Size.noteEditorInset * 2, height: 480)
    private static let maxPixel: CGFloat = 1200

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
        if let image = ImageThumbnail.cached(url, maxPixel: Self.maxPixel) {
            return store(image, for: destination)
        }
        guard let pixels = ImageThumbnail.pixelSize(of: url) else { return nil }
        let placeholder = NotePicture(size: Self.fitted(pixels), image: nil)
        pictures[destination] = placeholder
        loads[destination] = Task { [weak self] in
            guard let image = await ImageThumbnail.loadAsync(url, maxPixel: Self.maxPixel),
                !Task.isCancelled, let self
            else { return }
            loads[destination] = nil
            _ = store(image, for: destination)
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

    private func store(_ image: NSImage, for destination: String) -> NotePicture? {
        guard let image = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        // From the decoded image, since the file's own size ignores a photo's rotation.
        let size = Self.fitted(CGSize(width: image.width, height: image.height))
        let picture = NotePicture(size: size, image: image)
        pictures[destination] = picture
        return picture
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
