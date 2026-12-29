import Foundation

@MainActor
protocol NoteTextViewEditing: AnyObject {
    var rendersMarkdown: Bool { get }
    var markdown: NoteMarkdown { get }
    var acceptsImages: Bool { get }
    func addImages(_ images: [NotesRepository.ImageSource])
    func focusChanged()
    func appearanceChanged()
    func dragSelectionEnded()
}
