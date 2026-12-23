import Foundation
import Testing

@testable import Wallglobe

@Suite @MainActor struct PreviewCacheTests {
    @Test func archiveKeepsOnlyThePickAndItsReturnImage() {
        let list = [sample("a"), sample("b"), sample("c")]
        let archive = sample("archive")
        var state = GalleryState()
        state.select(offset: 1, in: list)
        #expect(PreviewCache.neighbourhood(in: list, selection: state) == Set(list.map(\.id)))
        state.focus(archive, history: list, favorites: [])
        #expect(PreviewCache.neighbourhood(in: list, selection: state) == [archive.id, list[1].id])
        #expect(PreviewCache.neighbourhood(in: [], selection: state) == [archive.id])
    }

    @Test func revisitingAnInFlightDownloadDoesNotOfferAnotherOne() async {
        let cache = PreviewCache(), image = sample("a")
        cache.waitForConsent(image.id)
        #expect(cache.needsDownload(image.id))
        _ = await cache.trackDownload(of: image) {
            cache.waitForConsent(image.id)
            #expect(cache.isLoading(image.id) && !cache.needsDownload(image.id))
            return nil as URL?
        }
        #expect(!cache.isLoading(image.id))
    }

    @Test func aLateWorkerCannotClearItsReplacementsSpinner() async throws {
        let cache = PreviewCache(), image = sample("replaced"), gate = Gate()
        defer { gate.open() }
        let first = Task {
            await cache.trackDownload(of: image) {
                await gate.wait(); return nil as URL?
            }
        }
        try #require(await eventually { gate.isWaiting })
        _ = await cache.trackDownload(of: image) {
            gate.open()
            _ = await first.value
            #expect(cache.isLoading(image.id))
            return nil as URL?
        }
        #expect(!cache.isLoading(image.id))
    }

    @Test func pruningAndClosingDoNotLoseAVisibleFavorite() async throws {
        let cache = PreviewCache()
        let a = sample("a"), b = sample("b"), c = sample("c")
        let data = try testJPEG()
        let keep = Set([a.id, b.id, c.id])
        for image in [a, b] { await cache.decode(image.id, file: nil, data: data, width: 32) { keep } }
        await cache.decode(c.id, file: nil, data: Data(), width: 32) { keep }
        cache.waitForConsent("missing")
        #expect(cache.failed == [c.id])
        cache.prune(history: [a], favorites: [b])
        #expect(cache.failed.isEmpty && !cache.needsDownload("missing"))
        #expect(Set(cache.images.keys) == [a.id, b.id])
        cache.release(keeping: b.id)
        #expect(Set(cache.images.keys) == [b.id])
    }
}
