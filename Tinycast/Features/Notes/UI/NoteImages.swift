import AppKit
import ImageIO
import UniformTypeIdentifiers

/// The pictures the open note shows, decoded off the main actor and drawn once they arrive.
@MainActor
final class NoteImages {
    /// The narrowest window's text width, so a picture never has to be laid out again on a resize.
    private static let bounds = CGSize(
        width: Theme.Size.noteWindow.width - Theme.Size.noteEditorInset * 2, height: 480)
    /// `bounds` at 2x. Much more, and ImageIO decodes a large photo at twice the size to get there.
    private static let maxPixel: CGFloat = 960

    /// Destinations are relative to it, and nothing outside it is ever read.
    var directory: URL? {
        didSet { if directory != oldValue { removeAll() } }
    }
    var onLoad: (() -> Void)?

    private var pictures: [String: NotePicture] = [:]
    private var loads: [String: Task<Void, Never>] = [:]
    /// Each load waits for the one before, so a note full of photos decodes one at a time.
    private var lastLoad: Task<Void, Never>?

    isolated deinit {
        for load in loads.values { load.cancel() }
    }

    func removeAll() {
        for load in loads.values { load.cancel() }
        loads = [:]
        lastLoad = nil
        pictures = [:]
    }

    /// Nil for a file that is missing or no image, whose line then stays text.
    func picture(for destination: String) -> NotePicture? {
        if let picture = pictures[destination] { return picture }
        guard let url = fileURL(for: destination) else { return nil }
        if let image = ImageThumbnail.cached(url, maxPixel: Self.maxPixel) {
            guard let image = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                return nil
            }
            let picture = Self.picture(of: image)
            pictures[destination] = picture
            return picture
        }
        guard let pixels = ImageThumbnail.pixelSize(of: url) else { return nil }
        let placeholder = NotePicture(size: Self.fitted(pixels), image: nil)
        pictures[destination] = placeholder
        let load = Task { [weak self, lastLoad] in
            await lastLoad?.value
            guard !Task.isCancelled,
                let decoded = await ImageThumbnail.loadAsync(url, maxPixel: Self.maxPixel)?
                    .cgImage(forProposedRect: nil, context: nil, hints: nil)
            else { return }
            let image = await Self.compact(decoded)
            guard !Task.isCancelled, let self else { return }
            loads[destination] = nil
            pictures[destination] = Self.picture(of: image)
            onLoad?()
        }
        loads[destination] = load
        lastLoad = load
        return placeholder
    }

    /// For the PDF, which draws once and cannot wait for a picture afterwards.
    func load(_ destinations: [String]) async {
        for destination in destinations {
            _ = picture(for: destination)
            await loads[destination]?.value
        }
    }

    /// Sized from the decoded image, since the file's own size ignores a photo's rotation.
    private static func picture(of image: CGImage) -> NotePicture {
        NotePicture(size: fitted(CGSize(width: image.width, height: image.height)), image: image)
    }

    /// Holds a picture compressed and decodes it as it is drawn: about 100 KB each, not 3 MB.
    @concurrent
    nonisolated static func compact(_ image: CGImage) async -> CGImage {
        let isOpaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let type = isOpaque ? UTType.jpeg : .png
        let data = NSMutableData()
        guard
            let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
        else { return image }
        CGImageDestinationAddImage(
            destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination),
            let source = CGImageSourceCreateWithData(data, nil)
        else { return image }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        return CGImageSourceCreateImageAtIndex(source, 0, options) ?? image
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
