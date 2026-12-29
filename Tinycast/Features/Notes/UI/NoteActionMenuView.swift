import SwiftUI

/// One presentation of the menu. The private `PaletteState` is what `PopoverMenu` reads.
@MainActor
@Observable
final class NoteActionMenuState {
    let header: String?
    let items: [PopoverMenuItem]
    let visibleRows: CGFloat
    let palette = PaletteState()
    var selection = 0

    init(
        header: String? = nil, items: [PopoverMenuItem],
        visibleRows: CGFloat = Theme.Size.noteActionMenuVisibleRows
    ) {
        self.header = header
        self.visibleRows = visibleRows
        self.items = items
    }

    private var matches: (content: PopoverMenuContent, bestMatch: Int?) {
        PopoverMenuContent(items: items).matching(ActionMenuSearchQuery(palette.menuQuery))
    }

    var visibleItems: [PopoverMenuItem] { matches.content.items }

    func queryChanged() {
        selection = matches.bestMatch ?? 0
    }

    func move(by offset: Int) {
        let count = visibleItems.count
        guard count > 0 else { return }
        selection = (selection + offset + count) % count
    }

    func activate(_ index: Int) {
        let items = visibleItems
        guard items.indices.contains(index) else { return }
        items[index].action()
    }
}

struct NoteActionMenuView: View {
    @Bindable var state: NoteActionMenuState
    let onSizeChange: (CGSize) -> Void

    var body: some View {
        PopoverMenu(
            header: state.header, items: state.visibleItems, selection: $state.selection,
            visibleRows: state.visibleRows, onActivate: state.activate,
            search: PopoverMenu.Search(
                placeholder: String(localized: "Search for actions…"), placement: .top)
        )
        .fixedSize()
        .onGeometryChange(for: CGSize.self, of: \.size) { onSizeChange($0) }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onChange(of: state.palette.menuQuery) { state.queryChanged() }
        .environment(state.palette)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Actions")
    }
}
