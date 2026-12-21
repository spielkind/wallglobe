import Testing

@testable import Wallglobe

@Suite @MainActor struct GalleryStateTests {
    @Test func restoringTheDesktopCannotUndoNavigationEvenAfterBrowsingBack() {
        let history = [sample("a"), sample("b"), sample("c")]
        var state = GalleryState()
        let start = state.revision
        state.restore(history[1].id, in: history, ifUnchangedSince: start)
        #expect(state.current(in: history) == history[1])
        state.select(offset: 1, in: history)
        state.select(offset: -1, in: history)
        state.restore(history[0].id, in: history, ifUnchangedSince: start)
        #expect(state.current(in: history) == history[1])
    }

    @Test func anArchivePickReturnsToTheActiveCollection() {
        let a = sample("a"), b = sample("b"), archive = sample("archive")
        let favorites = [a, b]
        var state = GalleryState()
        state.show(.favorites, hasFavorites: true)
        state.focus(b, history: [b], favorites: favorites)
        state.focus(archive, history: [b], favorites: favorites)
        #expect(state.current(in: favorites) == archive && state.canShowOlder(in: favorites) && !state.canShowNewer)
        state.select(offset: 1, in: favorites)
        #expect(state.collection == .favorites && state.current(in: favorites) == b)
    }

    @Test func listChangesKeepTheSelectionOrChooseTheClosestRemainingImage() {
        let a = sample("a"), b = sample("b"), c = sample("c")
        var state = GalleryState()
        state.show(.favorites, hasFavorites: false)
        state.selectRecent(b.id, in: [a, b])
        #expect(state.collection == .recent && state.current(in: [a, b]) == b)
        state.selectRecent(b.id, in: [c, a])
        #expect(state.current(in: [c, a]) == c)
        state.show(.favorites, hasFavorites: true)
        state.favoriteAdded()
        #expect(state.current(in: [a, b]) == b)
        state.updateFavorites([b, c], keeping: b.id)
        #expect(state.current(in: [b, c]) == b)
        state.select(offset: 1, in: [b, c])
        state.updateFavorites([b], keeping: c.id)
        #expect(state.current(in: [b]) == b)
        state.updateFavorites([])
        #expect(state.collection == .recent && state.index == 0)
    }
}
