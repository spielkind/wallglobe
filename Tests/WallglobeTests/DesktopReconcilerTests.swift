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

    @Test(
        arguments: [
            ("/f", ["m": "/n"], false, "/f"),
            ("/f", ["m": "/n"], true, "/n"),
            ("/f", ["s": "/n"], true, "/f"),
            (nil, ["s": "/n"], false, "/n"),
        ] as [(String?, [String: String], Bool, String)])
    func aChoiceForSomeDisplaysLeavesTheOthers(_ old: String?, _ files: [String: String], _ moving: Bool, _ fallback: String) {
        var intent = DesktopIntent(fallback: old, displays: ["m": "/m", "s": "/s"])
        intent.show(files, on: ["m", "s"], movingFallback: moving)
        #expect(intent == DesktopIntent(fallback: fallback, displays: ["m": "/m", "s": "/s"].merging(files) { $1 }))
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

    /// The user picks a picture in System Settings, and another image is recorded, while the variant is made.
    @Test func swappingVariantsKeepsWhatChangedMeanwhile() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let (store, image, _) = try await newSpace(sandbox, image: try testJPEG())
        let mine = sandbox.directory.appending(path: "holiday.jpg")
        try Data("mine".utf8).write(to: mine)
        sandbox.desktop.images = ["display-0": image, "display-1": image]
        var intent = DesktopIntent(fallback: image.path, displays: ["display-1": image.path])
        let error = await DesktopReconciler(desktop: sandbox.desktop)
            .swapVariants(of: { intent }, from: store.images, dimmed: { true }) {
                sandbox.desktop.images["display-1"] = mine
                intent.displays["display-1"] = "/newer.jpg"
                return true
            } record: { new, _ in
                intent = new
            }
        let dimmed = image.deletingLastPathComponent().appending(path: Desktop.dimmedName(image.lastPathComponent))
        #expect(error == nil)
        #expect(sandbox.desktop.images == ["display-0": dimmed, "display-1": mine])
        #expect(intent == DesktopIntent(fallback: dimmed.path, displays: ["display-1": "/newer.jpg"]))
    }
}
