import Foundation

/// The notes left behind, as a browser keeps pages; entries whose file is gone are skipped.
struct NoteHistory: Sendable, Equatable {
    enum Direction: Sendable { case back, forward }

    private var back: [NoteID] = []
    private var forward: [NoteID] = []

    mutating func left(_ id: NoteID) {
        back.append(id)
        forward = []
    }

    /// A rename carries the entry along; nil drops a trashed note.
    mutating func replace(_ id: NoteID, with updated: NoteID?) {
        back = back.compactMap { $0 == id ? updated : $0 }
        forward = forward.compactMap { $0 == id ? updated : $0 }
    }

    /// Where a step leads and the history once it has landed; nil when there is nowhere to go.
    func stepping(
        _ direction: Direction, from current: NoteID?, where isListed: (NoteID) -> Bool
    ) -> (id: NoteID, history: NoteHistory)? {
        var next = self
        while let id = direction == .back ? next.back.popLast() : next.forward.popLast() {
            guard id != current, isListed(id) else { continue }
            if let current {
                if direction == .back { next.forward.append(current) } else { next.back.append(current) }
            }
            return (id, next)
        }
        return nil
    }
}
