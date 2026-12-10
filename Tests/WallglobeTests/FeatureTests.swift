import AppKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import Wallglobe

// Favorites, archive, rotation, dimming and per-display planning. The store runs against a stub
// network, temporary folders and its own defaults – never the real desktop, ~/Pictures or settings.

nonisolated struct StubService: WallpaperService {
    var feed: [Wallpaper] = []
    var image = Data()

    func fetch(_ source: Source, market: String, automatic: Bool) async throws -> [Wallpaper] { feed }
    func download(_ wallpaper: Wallpaper, uhd: Bool, automatic: Bool) async throws -> (data: Data, uhd: Bool) { (image, uhd) }
    func getImage(_ url: URL, automatic: Bool) async throws -> Data { image }
}

@MainActor struct TestSandbox {
    let suite = "wallglobe-tests-\(UUID().uuidString)"
    let defaults: UserDefaults
    let directory = FileManager.default.temporaryDirectory.appending(path: "wallglobe-tests-\(UUID().uuidString)")

    init(defaults values: [String: Any] = [:]) {
        defaults = UserDefaults(suiteName: suite)!
        // Set in the suite, not registered: registered defaults are shared by the whole test process.
        // Never touch the real desktop: no automatic changes unless a test asks for them.
        for (key, value) in ["autoChange": false].merging(values, uniquingKeysWith: { $1 }) { defaults.set(value, forKey: key) }
    }

    var library: Library { Library(directory: directory.appending(path: "support")) }
    var folder: URL { directory.appending(path: "Pictures", directoryHint: .isDirectory) }

    func store(feed: [Wallpaper] = [], image: Data = Data("image".utf8)) -> WallpaperStore {
        WallpaperStore(
            preferences: Preferences(defaults), library: library, client: StubService(feed: feed, image: image), folder: folder)
    }

    func remove() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: URL.libraryDirectory.appending(path: "Preferences/\(suite).plist"))
    }
}

nonisolated func sample(_ name: String, day: String = "2026-12-09") -> Wallpaper {
    Wallpaper(
        source: .bing, id: "bing-OHR.\(name)", name: name, title: name, caption: "", credit: nil, infoURL: nil, day: day,
        uhdURL: URL(string: "https://www.bing.com/th?id=OHR.\(name)_UHD.jpg")!,
        hdURL: URL(string: "https://www.bing.com/th?id=OHR.\(name)_1920x1080.jpg")!, thumbnailURL: nil)
}

nonisolated func testJPEG(red: CGFloat = 1) throws -> Data {
    let ctx = try #require(
        CGContext(
            data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    ctx.setFillColor(red: red, green: red, blue: red, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
    let out = NSMutableData()
    let dest = try #require(CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(dest, try #require(ctx.makeImage()), nil)
    #expect(CGImageDestinationFinalize(dest))
    return out as Data
}

/// Waits for background work (a download started by the store) without sleeping a fixed time.
@MainActor func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<200 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

@Suite struct PlanTests {
    @Test func cleanupKeepsFavoritesShownAndReplacedFiles() {
        let owned = ["/p/fav.jpg": "1:1", "/p/old.jpg": "1:2", "/p/replaced.jpg": "1:3", "/p/shown.jpg": "1:4", "/p/link.jpg": "1:5"]
        let removable = Plan.removableFiles(
            owned: owned, keepNames: ["fav.jpg"], keepPaths: ["/p/shown.jpg"],
            identity: { $0.lastPathComponent == "replaced.jpg" ? "9:9" : owned[$0.path] },
            isOwnFile: { $0.lastPathComponent != "link.jpg" })
        #expect(removable == ["/p/old.jpg"])
    }

    @Test func randomPicksAvoidWhatIsShownAndDifferPerDisplay() {
        let pool = ["a", "b", "c", "d"].map { sample($0) }
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<20 {
            let picks = Plan.randomPick(from: pool, count: 3, avoiding: ["bing-OHR.a"], using: &generator)
            #expect(picks.count == 3 && Set(picks.map(\.id)).count == 3 && !picks.contains { $0.name == "a" })
        }
    }

    @Test func randomPicksRepeatOnlyWhenThePoolIsTooSmall() {
        var generator = SystemRandomNumberGenerator()
        #expect(Plan.randomPick(from: [sample("a")], count: 2, avoiding: ["bing-OHR.a"], using: &generator).map(\.name) == ["a", "a"])
        #expect(Plan.randomPick(from: [], count: 2, avoiding: [], using: &generator).isEmpty)
    }

    @Test func dailyImagesGoNewestFirstAcrossDisplays() {
        let history = [sample("new"), sample("old")]
        #expect(Plan.daily(history, count: 3).map(\.name) == ["new", "old", "new"])
        #expect(Plan.daily(history, count: 0).map(\.name) == ["new"])
        #expect(Plan.daily([], count: 2).isEmpty)
    }

    @Test func rotationRunsOncePerInterval() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(!Plan.isRotationDue(last: nil, interval: 0, now: now), "off")
        #expect(Plan.isRotationDue(last: nil, interval: 3600, now: now))
        #expect(!Plan.isRotationDue(last: now.addingTimeInterval(-1800), interval: 3600, now: now))
        #expect(Plan.isRotationDue(last: now.addingTimeInterval(-3300), interval: 3600, now: now), "scheduler a little early")
        #expect(Plan.isRotationDue(last: now.addingTimeInterval(600), interval: 3600, now: now), "clock set back")
    }

    @Test func dimmedVariantsAreOwnFilesAndMapBack() {
        let name = sample("Deer").fileName(uhd: true)
        let dimmed = Desktop.dimmedName(name)
        #expect(dimmed.hasSuffix("_uhd_dim.heic") && Desktop.isOwnFileName(dimmed))
        #expect(Desktop.undimmedName(dimmed) == name)
        #expect(Desktop.dimmedName("photo.png") == "photo.png" && !Desktop.isOwnFileName("x_dim.heic"))
        #expect(sample("Deer").allFileNames.contains(dimmed))
    }
}

@Suite struct LibraryTests {
    @Test @MainActor func favoritesAndArchiveAreNotHistories() {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let library = sandbox.library
        library.saveHistory([sample("a")], source: .bing, market: "de-DE")
        library.favorites = [sample("b")]
        library.addToArchive([sample("a"), sample("b", day: "2026-12-10")])
        // Otherwise everything ever archived would count as "in a history" and never be cleaned up
        #expect(library.allHistories().map(\.name) == ["a"])
        #expect(library.favorites.map(\.name) == ["b"])
        #expect(library.archive.map(\.name) == ["b", "a"])
    }

    @Test func archiveKeepsOneEntryPerImageNewestFirst() {
        let merged = Library.merged(
            [sample("a", day: "2026-12-01")], into: [sample("a"), sample("b", day: "2026-12-05"), sample("c", day: "2026-11-01")], limit: 2)
        #expect(merged.map(\.name) == ["a", "b"])
        #expect(merged[0].day == "2026-12-09", "an archived image keeps its entry – its file is named after that day")
    }
}

@Suite @MainActor struct FavoriteTests {
    @Test func favoritesAreDownloadedPersistedAndBrowsable() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let store = sandbox.store(feed: [sample("a"), sample("b")])
        await store.refreshAndWait(force: true)
        #expect(store.history.count == 2 && Set(sandbox.library.archive.map(\.name)) == ["a", "b"])

        let b = sample("b")
        store.toggleFavorite(b)
        #expect(sandbox.library.favorites.map(\.name) == ["b"])
        let file = sandbox.folder.appending(path: b.fileName(uhd: true))
        #expect(await eventually { FileManager.default.fileExists(atPath: file.path) }, "kept offline")
        #expect(store.pool(.downloaded).map(\.name) == ["b"])

        store.show(.favorites)
        #expect(store.gallery.map(\.name) == ["b"] && store.current?.name == "b")
        store.toggleFavorite(b)
        #expect(store.collection == .recent && sandbox.library.favorites.isEmpty, "back to recent when none are left")
    }

    @Test func cleanupKeepsFavoritesUntilTheyAreRemoved() async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let store = sandbox.store(feed: [sample("a")])
        await store.refreshAndWait(force: true)
        let old = sample("old", day: "2026-11-01")
        store.toggleFavorite(old)
        let file = sandbox.folder.appending(path: old.fileName(uhd: true))
        // Wait until the download is recorded as Wallglobe's, not just until the file exists
        try #require(await eventually { store.prefs.ownedFiles[file.standardizedFileURL.path(percentEncoded: false)] != nil })

        store.cleanUp()
        #expect(FileManager.default.fileExists(atPath: file.path), "a favorite is never cleaned up")
        store.toggleFavorite(old)
        #expect(!FileManager.default.fileExists(atPath: file.path), "removed once it is neither a favorite nor in a history")
    }
}

@Suite struct DimmingTests {
    @Test func appearanceImageHasALightAndADarkerVariantTaggedLikeApples() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let jpeg = dir.appending(path: "a.jpg"), heic = dir.appending(path: "a_dim.heic")
        try testJPEG(red: 0.8).write(to: jpeg)

        try await Dimming.makeAppearanceImage(from: jpeg, to: heic)
        let source = try #require(CGImageSourceCreateWithURL(heic as CFURL, nil))
        #expect(CGImageSourceGetCount(source) == 2)
        let metadata = try #require(CGImageSourceCopyMetadataAtIndex(source, 0, nil))
        let value = try #require(CGImageMetadataCopyStringValueWithPath(metadata, nil, "apple_desktop:apr" as CFString) as String?)
        let plist = try PropertyListSerialization.propertyList(from: try #require(Data(base64Encoded: value)), format: nil)
        #expect(plist as? [String: Int] == ["l": 0, "d": 1])

        func brightness(_ index: Int) throws -> CGFloat {
            let image = try #require(CGImageSourceCreateImageAtIndex(source, index, nil))
            return try #require(NSBitmapImageRep(cgImage: image).colorAt(x: 16, y: 16)?.usingColorSpace(.sRGB)?.brightnessComponent)
        }
        #expect(try brightness(1) < brightness(0) - 0.15)

        // An existing file is left alone and reported as not created (so it is never adopted as Wallglobe's)
        let identity = Desktop.fileIdentity(heic)
        #expect(try await !Dimming.makeAppearanceImage(from: jpeg, to: heic))
        #expect(Desktop.fileIdentity(heic) == identity)
    }
}
