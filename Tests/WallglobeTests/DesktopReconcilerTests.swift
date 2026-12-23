import Foundation
import Testing

@testable import Wallglobe

@Suite @MainActor struct DesktopReconcilerTests {
    @Test(arguments: [
        (DesktopReconciler.Trigger.newlyVisible, ShownPicture.own, true),
        (.newlyVisible, .vacant, true),
        (.newlyVisible, .foreign, false),
        (.newlyVisible, .unknown, false),
        (.dimming, .own, true),
        (.dimming, .vacant, true),
        (.dimming, .foreign, false),
        (.dimming, .unknown, false),
    ])
    func theTriggerDecidesWhatMayBeReplaced(_ trigger: DesktopReconciler.Trigger, _ shown: ShownPicture, _ replaced: Bool) {
        #expect(trigger.mayReplace(shown) == replaced)
    }

    @Test func aDisplayWithoutAnEntryGetsTheFallback() {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        sandbox.desktop.setScreens(["Main", "Side"])
        let intent = DesktopIntent(fallback: "/a.jpg", displays: ["display-1": "/b.jpg"])
        #expect(sandbox.desktop.screens.map { intent.file(for: $0)?.lastPathComponent } == ["a.jpg", "b.jpg"])
    }

    /// Two screens showing the macOS default, and an image of Wallglobe's meant for both.
    private func newSpace(_ sandbox: TestSandbox) async throws -> (store: WallpaperStore, image: URL, vacant: URL) {
        sandbox.desktop.setScreens(["Main", "Side"])
        let store = sandbox.store()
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
}
