import Foundation

/// What the action menu and the note window's chords can do, so the two can never disagree.
enum NoteCommand: CaseIterable, Sendable {
    case create
    case daily
    case browse
    case back
    case forward
    case find
    case reload
    case rename
    case duplicate
    case pin
    case copyMarkdown
    case copyPlainText
    case copyHTML
    case copyDeepLink
    case export
    case moveLineUp
    case moveLineDown
    case formatting
    case zoomIn
    case zoomOut
    case actualSize
    case fitWindow
    case openFolder
    case hideFromSharing
    case trash

    struct Chord: Equatable, Sendable {
        /// The function-key characters AppKit reports for the arrows.
        static let upArrow: Character = "\u{F700}"
        static let downArrow: Character = "\u{F701}"

        /// Lowercased.
        let key: Character
        var command = true
        var control = false
        var option = false
        var shift = false

        /// The glyphs follow the order macOS draws them in.
        var label: String {
            let name =
                switch key {
                case Self.upArrow: "↑"
                case Self.downArrow: "↓"
                default: key.uppercased()
                }
            return (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + (command ? "⌘" : "")
                + name
        }
    }

    init?(chord: Chord) {
        guard let command = Self.allCases.first(where: { $0.chord == chord }) else { return nil }
        self = command
    }

    var chord: Chord? {
        switch self {
        case .create: Chord(key: "n")
        case .daily: Chord(key: "n", shift: true)
        case .browse: Chord(key: "p")
        case .back: Chord(key: "[")
        case .forward: Chord(key: "]")
        case .find: Chord(key: "f")
        case .reload: Chord(key: "r")
        case .rename: Chord(key: "r", shift: true)
        case .duplicate: Chord(key: "d")
        case .pin: Chord(key: "p", shift: true)
        case .copyMarkdown: Chord(key: "c", shift: true)
        case .copyDeepLink: Chord(key: "d", shift: true)
        case .export: Chord(key: "e", shift: true)
        case .moveLineUp: Chord(key: Chord.upArrow, control: true)
        case .moveLineDown: Chord(key: Chord.downArrow, control: true)
        case .formatting: Chord(key: "t", option: true)
        case .zoomIn: Chord(key: "=")
        case .zoomOut: Chord(key: "-")
        case .actualSize: Chord(key: "0")
        case .openFolder: Chord(key: "o")
        case .hideFromSharing: Chord(key: "h", option: true)
        case .copyPlainText, .copyHTML, .fitWindow: nil
        // ⌘⌫ stays the editor's delete to the start of the line.
        case .trash: Chord(key: "x", command: false, control: true)
        }
    }

    var title: String {
        switch self {
        case .create: String(localized: "Create Note")
        case .daily: String(localized: "Daily Note")
        case .browse: String(localized: "Browse Notes")
        case .back: String(localized: "Back")
        case .forward: String(localized: "Forward")
        case .find: String(localized: "Find in Note")
        case .reload: String(localized: "Reload Note")
        case .rename: String(localized: "Rename…")
        case .duplicate: String(localized: "Duplicate")
        case .pin: String(localized: "Pin Note")
        case .copyMarkdown: String(localized: "Copy as Markdown")
        case .copyPlainText: String(localized: "Copy as Plain Text")
        case .copyHTML: String(localized: "Copy as HTML")
        case .copyDeepLink: String(localized: "Copy Deeplink")
        case .export: String(localized: "Export…")
        case .moveLineUp: String(localized: "Move Line Up")
        case .moveLineDown: String(localized: "Move Line Down")
        case .formatting: String(localized: "Formatting")
        case .zoomIn: String(localized: "Zoom In")
        case .zoomOut: String(localized: "Zoom Out")
        case .actualSize: String(localized: "Actual Size")
        case .fitWindow: String(localized: "Fit Window to Note")
        case .openFolder: String(localized: "Open Notes Folder")
        case .hideFromSharing: String(localized: "Hide While Screen Sharing")
        case .trash: String(localized: "Move to Trash")
        }
    }

    var symbol: String {
        switch self {
        case .create: "plus"
        case .daily: "sun.max"
        case .browse: "rectangle.stack"
        case .back: "chevron.left"
        case .forward: "chevron.right"
        case .find: "magnifyingglass"
        case .reload: "arrow.clockwise"
        case .rename: "pencil"
        case .duplicate: "plus.square.on.square"
        case .pin: "pin"
        case .copyMarkdown: "doc.on.doc"
        case .copyPlainText: "doc.plaintext"
        case .copyHTML: "chevron.left.forwardslash.chevron.right"
        case .copyDeepLink: "link"
        case .export: "square.and.arrow.up"
        case .moveLineUp: "arrow.up"
        case .moveLineDown: "arrow.down"
        case .formatting: "paintbrush"
        case .zoomIn: "plus.magnifyingglass"
        case .zoomOut: "minus.magnifyingglass"
        case .actualSize: "1.magnifyingglass"
        case .fitWindow: "arrow.up.and.down.text.horizontal"
        case .openFolder: "folder"
        case .hideFromSharing: "video.slash"
        case .trash: "trash"
        }
    }

    var needsNote: Bool {
        switch self {
        case .create, .daily, .browse, .back, .forward, .openFolder, .hideFromSharing, .fitWindow: false
        default: true
        }
    }

    /// What the notes list can do to its selected row without opening it first.
    var actsOnListedNote: Bool {
        switch self {
        case .rename, .duplicate, .pin, .copyMarkdown, .copyPlainText, .copyHTML, .copyDeepLink,
            .export, .trash:
            true
        default: false
        }
    }

    var startsSection: Bool {
        switch self {
        case .find, .copyMarkdown, .moveLineUp, .zoomIn, .openFolder, .trash: true
        default: false
        }
    }
}
