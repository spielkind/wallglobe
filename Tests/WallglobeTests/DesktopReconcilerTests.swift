import Foundation
import Testing

@testable import Wallglobe

@Suite @MainActor struct DesktopReconcilerTests {
    /// macOS still reports the picture before for a moment.
    @Test func aPictureJustSetCountsAtOnce() {
        let (a, b, c, other) = (URL(filePath: "/a"), URL(filePath: "/b"), URL(filePath: "/c"), URL(filePath: "/other"))
        let start = ContinuousClock.now
        let first = JustSet(b, reported: a, after: nil, now: start)
        #expect(first.shown(reported: a, now: start) == b && first.shown(reported: b, now: start) == b)
        #expect(first.shown(reported: other, now: start) == other, "set by someone else, or another Space")
        #expect(first.shown(reported: a, now: start + .seconds(3)) == a, "it didn't take effect")

        // Changed again before macOS reported the first change
        let second = JustSet(c, reported: a, after: first, now: start + .milliseconds(50))
        #expect([a, b, c].allSatisfy { second.shown(reported: $0, now: start + .milliseconds(100)) == c })
        let back = JustSet(a, reported: a, after: first, now: start + .milliseconds(50))
        #expect([a, b].allSatisfy { back.shown(reported: $0, now: start + .milliseconds(100)) == a })
    }

    @Test func identicalMonitorsGetTheirPositionAppended() {
        #expect(Desktop.keys(for: ["U", "V", "U", "U"]) == ["U", "V", "U#2", "U#3"])
        #expect(Desktop.keys(for: ["U", "V"]) == ["U", "V"], "one of them was unplugged")
    }

    @Test func aDisplayWithoutAnEntryGetsTheFallback() {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        sandbox.desktop.setScreens(["Main", "Side"])
        let intent = DesktopIntent(fallback: "/a.jpg", displays: ["display-1": "/b.jpg"])
        #expect(sandbox.desktop.screens.map { intent.file(for: $0)?.lastPathComponent } == ["a.jpg", "b.jpg"])
    }

    @Test(arguments: [
        // One image everywhere: the fallback is enough
        (["m": "/n", "s": "/n"], false, DesktopIntent(fallback: "/n", displays: [:])),
        // … unless an unplugged display keeps its own
        (["m": "/n", "s": "/n"], true, DesktopIntent(fallback: "/n", displays: ["m": "/n", "s": "/n", "unplugged": "/u"])),
        (["m": "/n", "s": "/o"], false, DesktopIntent(fallback: "/n", displays: ["m": "/n", "s": "/o"])),
        // The side display failed
        (["m": "/n"], true, DesktopIntent(fallback: "/n", displays: ["m": "/n", "s": "/s", "unplugged": "/u"])),
        // The main display failed: what new displays get stays
        (["s": "/n"], true, DesktopIntent(fallback: "/f", displays: ["s": "/n", "unplugged": "/u"])),
    ])
    func aChoiceForAllDisplaysChangesTheIntent(_ files: [String: String], _ perDisplay: Bool, _ expected: DesktopIntent) {
        var intent = DesktopIntent(fallback: "/f", displays: ["s": "/s", "unplugged": "/u"])
        intent.showEverywhere(files, on: ["m", "s"], keepingOthers: perDisplay)
        #expect(intent == expected)
    }

    @Test(arguments: [("/f", "/f"), (nil, "/n")] as [(String?, String)])
    func aChoiceForSomeDisplaysLeavesTheOthers(_ old: String?, _ fallback: String) {
        var intent = DesktopIntent(fallback: old, displays: ["m": "/m", "s": "/s"])
        intent.show(["s": "/n"], on: ["m", "s"])
        #expect(intent == DesktopIntent(fallback: fallback, displays: ["m": "/m", "s": "/n"]))
    }

    /// Two screens showing the macOS default, and an image of Wallglobe's meant for both.
    private func newSpace(_ sandbox: TestSandbox, image data: Data = Data("image".utf8)) async throws -> (
        store: WallpaperStore, image: URL, vacant: URL
    ) {
        sandbox.desktop.setScreens(["Main", "Side"])
        let store = sandbox.store(image: data)
        await store.waitForLibrary()
        let image = try #require(await store.images.image(sample("a"))).url
        let vacant = URL(filePath: "/System/Library/CoreServices/DefaultDesktop.heic")
        sandbox.desktop.images = ["display-0": vacant, "display-1": vacant]
        return (store, image, vacant)
    }

    @Test func aPictureThatChangedDuringTheChecksStays() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let (store, image, vacant) = try await newSpace(sandbox)
        let other = URL(filePath: "/System/Library/Wallpapers/.default/DefaultAerial.heic")
        sandbox.desktop.images["display-1"] = other
        await DesktopReconciler(desktop: sandbox.desktop)
            .showOnNewlyVisible(DesktopIntent(fallback: image.path, displays: [:]), from: store.images) {
                // Checked and replaceable, but on the other screen
                sandbox.desktop.images["display-1"] = vacant
                return true
            }
        #expect(sandbox.desktop.images == ["display-0": image, "display-1": vacant])
    }

    @Test func nothingIsSetOnceTheIntentIsOutdated() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let (store, image, vacant) = try await newSpace(sandbox)
        await DesktopReconciler(desktop: sandbox.desktop)
            .showOnNewlyVisible(DesktopIntent(fallback: image.path, displays: [:]), from: store.images) { false }
        #expect(sandbox.desktop.images == ["display-0": vacant, "display-1": vacant])
    }

    @Test func aStoredPathOutsideTheFolderIsNeverShown() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let (store, image, vacant) = try await newSpace(sandbox)
        let edited = sandbox.directory.appending(path: image.lastPathComponent)
        try FileManager.default.copyItem(at: image, to: edited)
        await DesktopReconciler(desktop: sandbox.desktop)
            .showOnNewlyVisible(DesktopIntent(fallback: image.path, displays: ["display-1": edited.path]), from: store.images) { true }
        #expect(sandbox.desktop.images == ["display-0": image, "display-1": vacant])
    }

    /// Also for a display that is unplugged right now, and never for a picture or image chosen meanwhile.
    @Test func replacingFilesTouchesNothingElse() {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        sandbox.desktop.setScreens(["Main", "Side"])
        let mine = URL(filePath: "/holiday.jpg"), new = URL(filePath: "/new/a.jpg")
        sandbox.desktop.images = ["display-0": URL(filePath: "/old/a.jpg"), "display-1": mine]
        var intent = DesktopIntent(fallback: "/old/a.jpg", displays: ["display-1": "/newer.jpg", "unplugged": "/old/a.jpg"])
        #expect(DesktopReconciler(desktop: sandbox.desktop).replace(["/old/a.jpg": new], in: &intent) == nil)
        #expect(sandbox.desktop.images == ["display-0": new, "display-1": mine])
        #expect(intent == DesktopIntent(fallback: new.path, displays: ["display-1": "/newer.jpg", "unplugged": new.path]))
    }
}
