import AppKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import Wallglobe

// Hostile and odd input: feeds, URLs, file names, stored state. Many of these cases come from an
// adversarial test run against an earlier version.

private func spotlightFeed(_ ads: [[String: Any]]) throws -> Data {
    let items = try ads.map { ad in
        ["item": String(decoding: try JSONSerialization.data(withJSONObject: ["ad": ad]), as: UTF8.self)]
    }
    return try JSONSerialization.data(withJSONObject: ["batchrsp": ["items": items]])
}

private func asset(_ n: Int) -> [String: Any] {
    ["asset": "https://res.public.onecdn.static.microsoft/creativeservice/img\(n)_3840x2160.jpg"]
}

private func bingImage(_ start: String, _ id: String, title: Any = "t") -> [String: Any] {
    ["startdate": start, "urlbase": "/th?id=OHR.\(id)", "copyright": "c (© d)", "title": title]
}

private func jpeg(width: Int = 64, height: Int = 64) throws -> Data {
    let ctx = try #require(
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = try #require(ctx.makeImage())
    let out = NSMutableData()
    let dest = try #require(CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(dest, image, nil)
    #expect(CGImageDestinationFinalize(dest))
    return out as Data
}

@Suite struct FeedRobustnessTests {
    @Test func spotlightImagesOfOneDayGetDistinctFileNames() throws {
        let feed = try spotlightFeed([
            ["landscapeImage": asset(1), "entityId": "1"],  // no title, no link → "image"
            ["landscapeImage": asset(2), "entityId": "2"],
            ["landscapeImage": asset(3), "entityId": "3", "title": "Mont-Saint-Michel"],
            ["landscapeImage": asset(4), "entityId": "4", "title": "Mont Saint Michel!"],
        ])
        let names = Spotlight.parse(feed, day: "2026-12-09").map { $0.fileName(uhd: true) }
        #expect(names.count == 4 && Set(names).count == 4, "colliding file names: \(names)")
    }

    @Test func sameImageNameInTwoMarketsGetsTwoFiles() throws {
        let de = try JSONSerialization.data(withJSONObject: ["images": [bingImage("20261209", "TempleApollo_DE-DE5931597426")]])
        let us = try JSONSerialization.data(withJSONObject: ["images": [bingImage("20261209", "TempleApollo_EN-US1234567890")]])
        let a = try #require(Bing.parse(de).first), b = try #require(Bing.parse(us).first)
        #expect(a.name == b.name && a.fileName(uhd: true) != b.fileName(uhd: true))
    }

    @Test func oneBadBingItemDoesNotDropTheWholeFeed() throws {
        let feed = try JSONSerialization.data(withJSONObject: [
            "images": [bingImage("20261209", "Good_DE-DE1"), bingImage("20261208", "Bad_DE-DE2", title: 42)]
        ])
        #expect(Bing.parse(feed).map(\.name) == ["Good"])
    }

    @Test func missingTitleFallsBackToCaption() throws {
        let feed = try JSONSerialization.data(withJSONObject: ["images": [bingImage("20261209", "A_1", title: NSNull())]])
        #expect(Bing.parse(feed).first?.title == "c")
    }

    @Test func duplicateItemsAreDropped() throws {
        let feed = try JSONSerialization.data(withJSONObject: [
            "images": [bingImage("20261209", "Same_DE-DE1"), bingImage("20261209", "Same_DE-DE1")]
        ])
        #expect(Bing.parse(feed).count == 1)
    }

    @Test(arguments: [
        #"{"images":[]}"#, #"{"images":[{"startdate":"x"}]}"#, "not json", #"{"batchrsp":{"items":[]}}"#,
    ])
    func feedsWithoutUsableImagesAreEmpty(json: String) {
        #expect(Bing.parse(Data(json.utf8)).isEmpty)
        #expect(Spotlight.parse(Data(json.utf8), day: "2026-12-09").isEmpty)
    }

    @Test(
        arguments: [
            ("", "20261209", "2026-12-09"),  // empty full date falls back to the start date
            ("999912311200", "99991231", nil),  // far future: dropped instead of "10000-01-01"
            ("202302290000", "x", nil), ("202613090000", "x", nil), ("202612092460", "x", nil),
            ("202402290000", "x", "2024-02-29"),
        ] as [(String, String, String?)])
    func implausibleDatesAreDropped(full: String, start: String, day: String?) {
        #expect(Bing.day(fullStartDate: full, startDate: start) == day)
    }

    @Test func copyrightSplitsAtTheFirstCredit() {
        let (caption, credit) = Wallpaper.splitCopyright("Burg (© Photo (© Archive) GmbH)")
        #expect(caption == "Burg" && credit == "© Photo (© Archive) GmbH")
    }

    @Test func copyrightSplittingNeverCrashes() {
        let alphabet = [" (©", ")", " ", "©", "\u{301}", "(", "🇩🇪", "\u{0}", "a"]
        for _ in 0..<20_000 {
            let s = (0..<Int.random(in: 0...6)).map { _ in alphabet.randomElement()! }.joined()
            let (caption, credit) = Wallpaper.splitCopyright(s)
            #expect(caption.count <= s.count && (credit?.count ?? 0) <= s.count)
        }
    }

    @Test(arguments: [
        "//evil.com/th?id=X_1", "https://evil.com/th?id=X_1", "/th?id=../../../x_1", "/th?id=OHR.A%2F..%2F..%2Fy_1",
        "/th?id=OHR.A&host=evil.com", "/th?id=OHR.\u{202E}gpj.exe_1",
    ])
    func bingURLBaseCannotEscape(urlbase: String) throws {
        let feed = try JSONSerialization.data(withJSONObject: [
            "images": [["startdate": "20261209", "urlbase": urlbase, "copyright": "c", "title": "t"]]
        ])
        for image in Bing.parse(feed) {
            #expect(image.uhdURL.host() == "www.bing.com" && image.hdURL.host() == "www.bing.com")
            #expect(Desktop.isOwnFileName(image.fileName(uhd: true)) && !image.fileName(uhd: true).contains("/"))
        }
    }

    @Test func storedHistoryIsValidated() throws {
        let json = #"""
            [{"source":"bing","id":"bing-x","name":"x","title":"t","caption":"c","day":"../../../../Library/LaunchAgents/evil",
              "uhdURL":"https://www.bing.com/a","hdURL":"https://www.bing.com/b"},
             {"source":"bing","id":"bing-y","name":"y","title":"t","caption":"c","day":"2026-12-09",
              "infoURL":"file:///System/Applications/Calculator.app","uhdURL":"https://www.bing.com/a","hdURL":"https://www.bing.com/b"},
             {"source":"bing","id":"bing-z","name":"../z","title":"t","caption":"c","day":"2026-12-09",
              "uhdURL":"https://www.bing.com/a","hdURL":"https://www.bing.com/b"},
             {"source":"bing","id":"bing-ok","name":"ok","title":"t","caption":"c","day":"2026-12-09",
              "uhdURL":"https://www.bing.com/a","hdURL":"https://www.bing.com/b"}]
            """#
        let items = try JSONDecoder().decode([Wallpaper].self, from: Data(json.utf8))
        #expect(items.filter(\.isValid).map(\.id) == ["bing-ok"])
    }

    /// The next check is planned after the newest start: one entry dated a year ahead stopped the
    /// automatic checks for a year.
    @Test func bingEntriesDatedInTheFutureAreSkipped() throws {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyyMMddHHmm"
        let now = Date.now
        func entry(_ offset: TimeInterval, _ id: String) -> [String: Any] {
            let start = format.string(from: now.addingTimeInterval(offset))
            return ["startdate": String(start.prefix(8)), "fullstartdate": start, "urlbase": "/th?id=OHR.\(id)", "title": "t"]
        }
        let feed = try JSONSerialization.data(withJSONObject: [
            "images": [entry(365 * 86_400, "Typo_DE-DE1"), entry(30 * 3600, "Tomorrow_DE-DE2"), entry(-3600, "Today_DE-DE3")]
        ])
        let images = Bing.parse(feed, now: now)
        #expect(images.map(\.name) == ["Tomorrow", "Today"], "an image published in the next day and a half is fine")

        let next = try #require(images.compactMap(\.published).max()).addingTimeInterval(24 * 3600)
        #expect(Plan.isFeedDue(source: .bing, lastCheck: now, nextPublication: next, now: now + 3 * 86_400))
    }

    /// Text limits also count bytes: one character can carry a megabyte of combining marks, and five such
    /// favorites made the favorites file too large to be read.
    @Test func feedTextIsLimitedInBytes() throws {
        let piledUp = "a" + String(repeating: "\u{0301}", count: 950_000)
        let feed = try JSONSerialization.data(withJSONObject: ["images": [bingImage("20261209", "Z_DE-DE1", title: piledUp)]])
        #expect(feed.count < WallpaperClient.maxFeedBytes)
        let image = try #require(Bing.parse(feed).first)
        #expect(image.title.unicodeScalars.first == "a" && image.title.utf8.count <= Wallpaper.maxTextBytes)

        let stored = Wallpaper(
            source: .bing, id: "bing-z", name: "z", title: piledUp, caption: "", credit: nil, infoURL: nil, day: "2026-12-09",
            uhdURL: image.uhdURL, hdURL: image.hdURL, thumbnailURL: nil)
        #expect(!stored.isValid, "an edited stored list can't bring it back")
    }

    /// Bing serves 8 images; an oversized feed made a history file larger than the read limit.
    @Test func theBingHistoryIsCapped() throws {
        let feed = try JSONSerialization.data(withJSONObject: [
            "images": (0..<100).map { bingImage("20261209", "N\($0)_DE-DE\($0)") }
        ])
        #expect(Plan.mergeHistory(Bing.parse(feed), into: [], source: .bing, archive: []).count == Plan.historyLimit(.bing))
    }

    @Test func deeplyNestedFeedsAreRejected() throws {
        let deep = Data((String(repeating: "[", count: 1_000_000) + String(repeating: "]", count: 1_000_000)).utf8)
        #expect(Bing.parse(deep).isEmpty && Spotlight.parse(deep, day: "2026-12-09").isEmpty)
        let inner = String(repeating: "{\"a\":", count: 400_000) + "1" + String(repeating: "}", count: 400_000)
        let spotlight = try JSONSerialization.data(withJSONObject: ["batchrsp": ["items": [["item": inner]]]])
        #expect(Spotlight.parse(spotlight, day: "2026-12-09").isEmpty)
    }
}

/// Stored lists that are damaged, or that a later version reads differently: their images are kept.
@Suite @MainActor struct StoredListRobustnessTests {
    private func favoriteDownloaded(_ sandbox: TestSandbox, _ wallpaper: Wallpaper) async throws {
        let store = sandbox.store(feed: [sample("a")])
        await store.refreshAndWait(force: true)
        try #require(await store.addFavorite(wallpaper))
        Library.waitForPendingWrites()
        OwnedFiles.waitForPendingWrites()
    }

    @Test func aDamagedFavoritesFileKeepsTheFavoriteImages() async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let old = sample("old", day: "2026-11-01"), unwanted = sample("unwanted", day: "2026-11-02")
        try await favoriteDownloaded(sandbox, old)
        do {
            // A favorite removed again: its image is no longer needed
            let store = sandbox.store(feed: [sample("a")])
            try #require(await store.addFavorite(unwanted))
            store.toggleFavorite(unwanted)
            Library.waitForPendingWrites()
        }
        // One byte missing at the end (a hand edit, a partial restore, a sync conflict)
        let favorites = sandbox.directory.appending(path: "support/favorites.json")
        try Data(contentsOf: favorites).dropLast().write(to: favorites)

        let store = sandbox.store(feed: [sample("a")])
        #expect(store.favorites.isEmpty, "set aside")
        await store.cleanUpAndWait()
        #expect(FileManager.default.fileExists(atPath: sandbox.file(old).path), "named in the set-aside copy: kept")
        #expect(Desktop.isMissing(sandbox.file(unwanted)), "the cleanup goes on for everything else")
        // Next launch: still kept while the set-aside copy is there
        let later = sandbox.store(feed: [sample("a")])
        await later.cleanUpAndWait()
        #expect(FileManager.default.fileExists(atPath: sandbox.file(old).path))
    }

    /// A history entry this version doesn't accept (here: a title over the byte limit, stored by an earlier
    /// version) keeps its image.
    @Test func aRejectedHistoryEntryKeepsItsImage() async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let old = sample("old", day: "2026-11-01")
        try await favoriteDownloaded(sandbox, old)
        let long = Wallpaper(
            source: .bing, id: old.id, name: old.name, title: String(repeating: "a\u{0301}\u{0302}\u{0303}\u{0304}\u{0305}", count: 200),
            caption: "",
            credit: nil, infoURL: nil, day: old.day, uhdURL: old.uhdURL, hdURL: old.hdURL, thumbnailURL: nil)
        #expect(!long.isValid)
        try JSONEncoder().encode([long]).write(to: sandbox.directory.appending(path: "support/bing-en-GB.json"))
        let store = sandbox.store(feed: [sample("a")])
        store.toggleFavorite(old)
        await store.cleanUpAndWait()
        #expect(FileManager.default.fileExists(atPath: sandbox.file(old).path))
    }

    /// Next checks were planned from a feed entry dated a year ahead that an earlier version stored.
    @Test func aStoredFutureEntryDoesntPostponeTheChecks() async throws {
        let sandbox = TestSandbox(defaults: ["market": "de-DE"])
        defer { sandbox.remove() }
        var typo = sample("typo", day: "2027-12-10"), today = sample("today")
        typo.published = Date.now.addingTimeInterval(365 * 86_400)
        today.published = Date.now.addingTimeInterval(-3600)
        sandbox.library.saveHistory([typo, today], source: .bing, market: "de-DE")
        Library.waitForPendingWrites()
        let store = sandbox.store()
        await store.waitForLibrary()
        let next = try #require(Plan.nextPublication(in: store.history, source: store.source, now: .now))
        #expect(abs(next.timeIntervalSince(Date.now.addingTimeInterval(23 * 3600))) < 60)
    }

    /// The cap also applies to a longer history an earlier version stored.
    @Test func aLongStoredBingHistoryIsCapped() async throws {
        let sandbox = TestSandbox(defaults: ["market": "de-DE"])
        defer { sandbox.remove() }
        let long = (1...20).map { sample("n\($0)", day: String(format: "2026-11-%02d", 30 - $0)) }
        sandbox.library.saveHistory(long, source: .bing, market: "de-DE")
        Library.waitForPendingWrites()
        let store = sandbox.store()
        await store.waitForLibrary()
        #expect(store.history.map(\.name) == Array(long.prefix(Plan.historyLimit(.bing))).map(\.name))
    }

    /// A favorite this version doesn't accept (e.g. an image host no longer allowed – Spotlight's changed
    /// before) stays in the file, and so does its image.
    @Test func aFavoriteTheCurrentVersionRejectsIsKept() async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let old = sample("old", day: "2026-11-01")
        try await favoriteDownloaded(sandbox, old)
        let favorites = sandbox.directory.appending(path: "support/favorites.json")
        let text = try String(contentsOf: favorites, encoding: .utf8).replacingOccurrences(of: "www.bing.com", with: "old-cdn.bing.net")
        try text.write(to: favorites, atomically: true, encoding: .utf8)

        let store = sandbox.store(feed: [sample("a")])
        #expect(store.favorites.isEmpty)
        store.toggleFavorite(sample("a"))  // saves the favorites
        Library.waitForPendingWrites()
        #expect(try String(contentsOf: favorites, encoding: .utf8).contains("old-cdn.bing.net"), "kept in the file")
        await store.cleanUpAndWait()
        #expect(FileManager.default.fileExists(atPath: sandbox.file(old).path), "and its image")
    }

    @Test func entriesThatCantBeReadAreKeptInACopy() async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let old = sample("old", day: "2026-11-01")
        try await favoriteDownloaded(sandbox, old)
        let favorites = sandbox.directory.appending(path: "support/favorites.json")
        let text = try String(contentsOf: favorites, encoding: .utf8).replacingOccurrences(of: #""source":"bing""#, with: #""source":7"#)
        try text.write(to: favorites, atomically: true, encoding: .utf8)

        let store = sandbox.store(feed: [sample("a")])
        let names = try FileManager.default.contentsOfDirectory(atPath: favorites.deletingLastPathComponent().path)
        #expect(store.favorites.isEmpty && names.contains { $0.hasPrefix("favorites.json.broken-") })
        await store.cleanUpAndWait()
        #expect(FileManager.default.fileExists(atPath: sandbox.file(old).path))
    }

    @Test func onlyTheNewestSetAsideCopiesAreKept() throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let support = sandbox.directory.appending(path: "support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        for stamp in [100, 300, 200, 400, 500] { try Data().write(to: support.appending(path: "favorites.json.broken-\(stamp)")) }
        try Data().write(to: support.appending(path: "archive.json.broken-100"))
        try Data("not a list".utf8).write(to: support.appending(path: "favorites.json"))
        #expect(sandbox.library.favorites.isEmpty)
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: support.path))
        let copies = names.filter { $0.hasPrefix("favorites.json.broken-") }
        #expect(copies.count == Library.brokenCopiesKept && !copies.contains("favorites.json.broken-300"))
        #expect(names.contains("archive.json.broken-100"), "other files' copies are left alone")
    }

    /// Identities recorded by earlier versions (`<device>:<file number>`) never allow a deletion: device
    /// numbers are handed out again per mount. On the startup disk they are upgraded first.
    @Test func earlierRecordsAreUpgradedBeforeAnythingIsDeleted() async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let old = sample("old", day: "2026-11-01"), other = sample("other", day: "2026-11-02")
        try sandbox.download(old)
        try sandbox.download(other)
        var info = stat()
        try #require(lstat(sandbox.file(old).path, &info) == 0)
        #expect(!Desktop.removeOwnFile(sandbox.file(old), identity: "\(info.st_dev):\(info.st_ino)"), "never deletes on its own")
        let store = sandbox.store(feed: [sample("a")])
        try await store.ownedFiles.update {
            $0[Desktop.canonicalPath(sandbox.file(old))] = "\(info.st_dev):\(info.st_ino)"
            $0[Desktop.canonicalPath(sandbox.file(other))] = "1:1"  // another file by now
        }

        await store.cleanUpAndWait()
        #expect(FileManager.default.fileExists(atPath: sandbox.file(old).path), "not deleted on the old record")
        #expect(store.ownedFiles.files[Desktop.canonicalPath(sandbox.file(old))] == Desktop.fileIdentity(sandbox.file(old)), "upgraded")
        #expect(FileManager.default.fileExists(atPath: sandbox.file(other).path))
        #expect(store.ownedFiles.files[Desktop.canonicalPath(sandbox.file(other))] == nil, "not ours: forgotten")
        await store.cleanUpAndWait()
        #expect(Desktop.isMissing(sandbox.file(old)), "deleted once upgraded")
    }

    /// A crash between recording a file and giving it its name (no file), or before the copy made on exFAT and
    /// FAT was recorded (a file with another identity).
    @Test(arguments: [true, false])
    func aRecordWithoutItsFileIsForgottenAndNothingDeleted(copied: Bool) async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let old = sample("old", day: "2026-11-01")
        let file = sandbox.file(old), partial = sandbox.folder.appending(path: "\(UUID().uuidString).partial")
        try sandbox.download(old)
        try FileManager.default.copyItem(at: file, to: partial)
        if !copied { try FileManager.default.removeItem(at: file) }
        let store = sandbox.store()
        let identity = try #require(Desktop.fileIdentity(partial))
        try await store.ownedFiles.update { $0[Desktop.canonicalPath(file)] = identity }
        for _ in 0..<2 { await store.cleanUpAndWait() }
        #expect(store.ownedFiles.files.isEmpty && Desktop.isMissing(file) == !copied)
    }

    /// A history the cleanup itself finds damaged (another region's, not read before) and sets aside: the
    /// images it names are kept – that time and, by its set-aside copy, afterwards.
    @Test func aListSetAsideByTheCleanupKeepsItsImages() async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let old = sample("old", day: "2026-11-01")
        try await favoriteDownloaded(sandbox, old)
        let other = sandbox.directory.appending(path: "support/bing-en-GB.json")
        try JSONEncoder().encode([old]).dropLast().write(to: other)
        let store = sandbox.store(feed: [sample("a")])
        store.toggleFavorite(old)
        await store.cleanUpAndWait()
        #expect(FileManager.default.fileExists(atPath: sandbox.file(old).path), "set aside during this cleanup")
        await store.cleanUpAndWait()
        #expect(FileManager.default.fileExists(atPath: sandbox.file(old).path), "named in the set-aside copy")
    }

    /// An entry of the current history this version doesn't accept stays in the file when the history is
    /// saved again – and so does its image.
    @Test func aRejectedEntryOutlivesARefresh() async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false, "market": "de-DE"])
        defer { sandbox.remove() }
        let old = sample("old", day: "2026-11-01")
        try await favoriteDownloaded(sandbox, old)
        let long = Wallpaper(
            source: .bing, id: old.id, name: old.name, title: String(repeating: "a\u{0301}\u{0302}\u{0303}\u{0304}\u{0305}", count: 200),
            caption: "", credit: nil, infoURL: nil, day: old.day, uhdURL: old.uhdURL, hdURL: old.hdURL, thumbnailURL: nil)
        try JSONEncoder().encode([sample("a"), long]).write(to: sandbox.directory.appending(path: "support/bing-de-DE.json"))
        let store = sandbox.store(feed: [sample("b", day: "2026-12-10")])
        store.toggleFavorite(old)
        await store.refreshAndWait(force: true)
        Library.waitForPendingWrites()
        #expect(store.history.map(\.name) == ["b"])
        await store.cleanUpAndWait()
        #expect(FileManager.default.fileExists(atPath: sandbox.file(old).path))
        // Next launch: still in the file
        await sandbox.store(feed: [sample("b", day: "2026-12-10")]).cleanUpAndWait()
        #expect(FileManager.default.fileExists(atPath: sandbox.file(old).path))
    }

    /// `/var/…` and `/private/var/…` are the same file: a picture in use is kept whichever way its path is
    /// spelled, and a record of an earlier version's spelling is taken over once both name the same file.
    @Test func bothSpellingsOfAPathAreTheSameFile() async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let old = sample("old", day: "2026-11-01"), other = sample("other", day: "2026-11-02")
        let unused = sample("unused", day: "2026-11-03")
        for image in [old, other, unused] { try sandbox.download(image) }
        let short = sandbox.file(old).path, long = "/private" + sandbox.file(old).path
        try #require(short.hasPrefix("/var/"))
        let store = sandbox.store(feed: [sample("a")])
        let identity = try #require(Desktop.fileIdentity(sandbox.file(old)))
        let otherShort = sandbox.file(other).path, otherIdentity = try #require(Desktop.fileIdentity(sandbox.file(other)))
        let unusedShort = sandbox.file(unused).path, unusedIdentity = try #require(Desktop.fileIdentity(sandbox.file(unused)))
        try await store.ownedFiles.update {
            $0[long] = identity
            // As 0.3.x spelled them
            $0[otherShort] = otherIdentity
            $0[unusedShort] = unusedIdentity
        }
        store.prefs.set([short, otherShort], .appliedFiles)  // in use, spelled the other way
        await store.cleanUpAndWait()
        #expect(FileManager.default.fileExists(atPath: short), "in use: kept")
        #expect(FileManager.default.fileExists(atPath: otherShort), "in use: kept")
        #expect(store.ownedFiles.files[otherShort] == nil && store.ownedFiles.files["/private" + otherShort] == otherIdentity, "taken over")
        #expect(Desktop.isMissing(sandbox.file(unused)), "not in use: deleted")
        #expect(store.ownedFiles.files[unusedShort] == nil && store.ownedFiles.files["/private" + unusedShort] == nil, "and forgotten")
        #expect(Desktop.canonicalPath(URL(filePath: short)) == Desktop.canonicalPath(URL(filePath: long)))
    }

    /// A set-aside copy that can't be read might name any image: nothing is deleted.
    @Test func anUnreadableSetAsideCopyStopsTheCleanup() async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let old = sample("old", day: "2026-11-01")
        try await favoriteDownloaded(sandbox, old)
        let copy = sandbox.directory.appending(path: "support/favorites.json.broken-1-\(UUID().uuidString)")
        try JSONEncoder().encode([old]).write(to: copy)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: copy.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: copy.path) }
        let store = sandbox.store(feed: [sample("a")])
        store.toggleFavorite(old)
        await store.cleanUpAndWait()
        #expect(FileManager.default.fileExists(atPath: sandbox.file(old).path))
    }

    /// Entries that can't be decoded are kept in a copy before the list is saved without them. If that
    /// copy can't be written, the list isn't saved at all.
    @Test func aListIsntSavedWithoutTheCopyOfItsBrokenEntries() async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let old = sample("old", day: "2026-11-01")
        try await favoriteDownloaded(sandbox, old)
        let support = sandbox.directory.appending(path: "support")
        let favorites = support.appending(path: "favorites.json")
        let damaged = try String(contentsOf: favorites, encoding: .utf8).replacingOccurrences(of: #""source":"bing""#, with: #""source":7"#)
        try damaged.write(to: favorites, atomically: true, encoding: .utf8)
        // No copy can be written while the store reads the list, nor when it reads it again for a change
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: support.path)
        let store = sandbox.store(feed: [sample("a")])
        let changed = await store.setFavorite(sample("a"), true)
        Library.waitForPendingWrites()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: support.path)
        #expect(!changed && store.errorMessage != nil, "refused, and the user is told")
        #expect(try String(contentsOf: favorites, encoding: .utf8) == damaged, "not saved without the broken entry")
        #expect(try !FileManager.default.contentsOfDirectory(atPath: support.path).contains { $0.contains(".broken-") })
        await store.cleanUpAndWait()
        #expect(FileManager.default.fileExists(atPath: sandbox.file(old).path))
    }

    /// The copy that keeps a list's broken entries is never pruned right away – not even when other copies
    /// look newer (a clock set back, names from another machine).
    @Test func theCopyJustMadeIsKept() throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let support = sandbox.directory.appending(path: "support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let future = Date(timeIntervalSince1970: 4_102_444_800)  // 2100
        for n in 0..<Library.brokenCopiesKept {
            let copy = support.appending(path: "favorites.json.broken-9999999999-\(n)")
            try Data("older".utf8).write(to: copy)
            try FileManager.default.setAttributes([.creationDate: future], ofItemAtPath: copy.path)
        }
        let damaged = Data(#"[{"source":7,"id":"bing-x"}]"#.utf8)
        try damaged.write(to: support.appending(path: "favorites.json"))
        let library = sandbox.library
        #expect(library.favorites.isEmpty && !library.favoritesUnreadable, "the copy was made: the list may be saved")
        let copies = try FileManager.default.contentsOfDirectory(atPath: support.path).filter { $0.contains(".broken-") }
        #expect(copies.count == Library.brokenCopiesKept)
        #expect(try copies.contains { try Data(contentsOf: support.appending(path: $0)) == damaged })
    }

    /// A set-aside copy too large to scan isn't trusted in part: nothing is deleted while it is there.
    @Test func aCopyTooLargeToScanStopsTheCleanup() async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let old = sample("old", day: "2026-11-01")
        try await favoriteDownloaded(sandbox, old)
        let copy = sandbox.directory.appending(path: "support/favorites.json.broken-1-\(UUID().uuidString)")
        // What it names lies beyond what is scanned (sparse: no time or space taken)
        try Data().write(to: copy)
        let handle = try FileHandle(forWritingTo: copy)
        try handle.truncate(atOffset: UInt64(Library.maxScanBytes + 1))
        try handle.close()
        let store = sandbox.store(feed: [sample("a")])
        store.toggleFavorite(old)
        await store.cleanUpAndWait()
        #expect(FileManager.default.fileExists(atPath: sandbox.file(old).path))
    }

    /// Whether an image is downloaded already is checked off the main actor (a network drive may hang):
    /// the menu keeps working meanwhile, and a cleanup that runs then leaves the files being checked alone.
    @Test func checkingForADownloadedImageDoesntBlockTheMainActor() async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let old = sample("old", day: "2026-11-01")
        try await favoriteDownloaded(sandbox, old)
        let store = sandbox.store(feed: [sample("a")])
        store.toggleFavorite(old)  // no longer needed: the cleanup would delete it
        let gate = Gate(), onMain = Flag()
        defer { gate.open() }
        let check = Task {
            await FileTestSeams.$beforeCachedImageCheck.withValue({ await gate.wait() }) {
                await FileTestSeams.$duringCachedImageCheck.withValue({ if pthread_main_np() != 0 { onMain.set() } }) {
                    await store.ensureDownloaded(old, anySize: true)
                }
            }
        }
        // The main actor goes on while the check is held
        try #require(await eventually { gate.isWaiting })
        await store.cleanUpAndWait()
        #expect(FileManager.default.fileExists(atPath: sandbox.file(old).path), "being checked: not deleted")
        gate.open()
        #expect(await check.value == sandbox.file(old))
        #expect(!onMain.isSet, "the files are looked at off the main thread")
        await store.cleanUpAndWait()
        #expect(Desktop.isMissing(sandbox.file(old)), "then cleaned up as usual")
    }

    /// The folder changes while a downloaded image's name is looked at: it is written to the new folder.
    @Test func aDownloadLandsInTheFolderChosenMeanwhile() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let custom = sandbox.directory.appending(path: "Custom", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        sandbox.defaults.set(try custom.bookmarkData(options: .withSecurityScope), forKey: "folderBookmark")
        let a = sample("a")
        let store = sandbox.store(client: ScriptedService(feed: [a], image: try testJPEG()))
        store.startWork()
        try #require(ImageRepository.isSameFolder(store.folder, custom))
        let gate = Gate()
        defer { gate.open() }
        let download = Task {
            await FileTestSeams.$beforePublicationCheck.withValue({ await gate.wait() }) {
                await store.ensureDownloaded(a)
            }
        }
        try #require(await eventually { gate.isWaiting })
        store.resetFolder()
        gate.open()
        let file = await download.value
        #expect(file?.path == sandbox.file(a).path && FileManager.default.fileExists(atPath: sandbox.file(a).path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: custom.path).isEmpty, "nothing in the old folder")
    }

    /// While the cleanup deletes files, looking for an image waits: it never returns a file being deleted.
    @Test func lookingForAnImageWaitsForARunningDeletion() async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let old = sample("old", day: "2026-11-01")
        try await favoriteDownloaded(sandbox, old)
        let store = sandbox.store(client: ScriptedService(feed: [sample("a")], image: try testJPEG()))
        let deleting = Gate(), looked = Flag(), waiting = Flag()
        defer { deleting.open() }
        // No longer a favorite: the cleanup deletes it – held just before
        let cleanup = Task {
            await FileTestSeams.$beforeDeleting.withValue({ await deleting.wait() }) {
                store.toggleFavorite(old)
                await store.cleanUpAndWait()
            }
        }
        try #require(await eventually { deleting.isWaiting })
        let request = Task {
            await FileTestSeams.$waitingForDeletion.withValue({ waiting.set() }) {
                await FileTestSeams.$duringCachedImageCheck.withValue({ looked.set() }) { await store.ensureDownloaded(old, anySize: true) }
            }
        }
        try #require(await eventually { waiting.isSet || looked.isSet })
        #expect(waiting.isSet && !looked.isSet, "not looked at while deleting")
        deleting.open()
        await cleanup.value
        let file = try #require(await request.value)
        #expect(FileManager.default.fileExists(atPath: file.path), "downloaded again, not the deleted file")
    }

    @Test func aLookupWaitingForDeletionDoesNotUseThePreviousFolder() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let custom = sandbox.directory.appending(path: "Custom", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        sandbox.defaults.set(try custom.bookmarkData(options: .withSecurityScope), forKey: "folderBookmark")
        let image = sample("old")
        try sandbox.download(image)
        let store = sandbox.store(feed: [sample("new")])
        store.startWork()
        await store.refreshAndWait()
        _ = try #require(await store.ensureDownloaded(image))
        let deleting = Gate(), waiting = Flag()
        defer { deleting.open() }
        let cleanup = Task {
            await FileTestSeams.$beforeDeleting.withValue({ await deleting.wait() }) {
                store.retention = .current
                await store.cleanUpAndWait()
            }
        }
        try #require(await eventually { deleting.isWaiting })
        let lookup = Task {
            await FileTestSeams.$waitingForDeletion.withValue({ waiting.set() }) {
                await store.ensureDownloaded(image, anySize: true)
            }
        }
        try #require(await eventually { waiting.isSet })
        store.resetFolder()
        deleting.open()
        await cleanup.value
        #expect(await lookup.value == sandbox.file(image))
    }

    /// A download given up while its name is looked at (sleep) writes nothing and reports nothing.
    @Test func aDownloadCancelledWhileLookedAtWritesNothing() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let a = sample("a")
        let store = sandbox.store(client: ScriptedService(feed: [a], image: try testJPEG()))
        store.startWork()
        let gate = Gate()
        defer { gate.open() }
        let download = Task {
            await FileTestSeams.$beforePublicationCheck.withValue({ await gate.wait() }) {
                await store.ensureDownloaded(a, for: .automatic)
            }
        }
        try #require(await eventually { gate.isWaiting })
        sandbox.system.post(NSWorkspace.willSleepNotification)  // cancels background downloads
        gate.open()
        #expect(await download.value == nil)
        #expect(Desktop.isMissing(sandbox.file(a)) && store.errorMessage == nil)
    }

    /// A request that found nothing resumes only after another one has downloaded the image and is done:
    /// it uses that file instead of downloading the image again.
    @Test func anImageDownloadedMeanwhileIsntDownloadedAgain() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let a = sample("a")
        let service = ControlledService()
        let store = sandbox.store(client: service)
        let first = Task { await store.ensureDownloaded(a) }
        try #require(await eventually { service.started == 1 })
        // The second request misses the file and is held right after looking
        let gate = Gate(), once = Once()
        defer { gate.open() }
        let second = Task {
            await FileTestSeams.$afterCachedImageCheck.withValue({ if once.first() { await gate.wait() } }) {
                await store.ensureDownloaded(a)
            }
        }
        try #require(await eventually { gate.isWaiting })
        service.release(1)
        #expect(await first.value == sandbox.file(a))
        service.releaseAll()  // a second download wouldn't wait – it would be counted
        gate.open()
        #expect(await second.value == sandbox.file(a))
        #expect(service.started == 1, "not downloaded again")
    }

    /// A file that can't be looked at right now (no access, an I/O error) is unknown: its record stays.
    @Test func aRecordIsntForgottenWhenItsFileCantBeOpened() async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let old = sample("old", day: "2026-11-01")
        try await favoriteDownloaded(sandbox, old)
        let store = sandbox.store(feed: [sample("a")])
        let path = sandbox.file(old).path
        let recorded = try #require(store.ownedFiles.files[Desktop.canonicalPath(sandbox.file(old))])
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }
        store.toggleFavorite(old)
        await store.cleanUpAndWait()
        #expect(
            store.ownedFiles.files[Desktop.canonicalPath(sandbox.file(old))] == recorded && FileManager.default.fileExists(atPath: path))
    }
}

@Suite struct NetworkRobustnessTests {
    @Test(arguments: [
        "https://www.bing.com:8443/x", "https://res.public.onecdn.static.microsoft:1/x", "https://user@www.bing.com/x",
        "https://user:pw@www.bing.com/x", "HTTPS://evil.com", "https://www.bing.com.", "https://www.bing.com@evil.com/",
        "https://www%2Ebing.com/", "https://www.bıng.com/", "https://[::1]/", "https:///x", "https://www.bing.com.evil.com/",
        "file://www.bing.com/etc/passwd",
    ])
    func notAllowed(url: String) {
        #expect(!WallpaperClient.isAllowed(URL(string: url)))
    }

    @Test(arguments: ["https://www.bing.com:443/x", "HTTPS://WWW.BING.COM/x"])
    func allowed(url: String) {
        #expect(WallpaperClient.isAllowed(URL(string: url)))
    }

    @Test(arguments: ["javascript:alert(1)", "https:javascript:alert(1)", "data:text/html,x", "vnd.ms-edge:https://x"])
    func webLinkRejectsNonWeb(link: String) {
        #expect(WallpaperClient.webLink(link) == nil)
    }

    @Test func backgroundChecksStayQuietOnNetworkProblemsOnly() {
        #expect(WallpaperClient.isTransient(URLError(.notConnectedToInternet)))
        #expect(WallpaperClient.isTransient(URLError(.timedOut)))
        #expect(!WallpaperClient.isTransient(URLError(.badServerResponse)))
        #expect(!WallpaperClient.isTransient(URLError(.cannotParseResponse)))
        #expect(!WallpaperClient.isTransient(CocoaError(.fileWriteNoPermission)))
    }

    /// The transfer may end (completion, cancellation) before or after the caller starts waiting – it
    /// must be resumed exactly once either way, never left hanging.
    @Test func aTransferThatEndedBeforeWaitingStillReturns() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        // Never resumed: nothing is sent
        let task = session.dataTask(with: URL(string: "https://www.bing.com/")!)
        let collector = LimitedCollector(limit: 10)
        collector.urlSession(session, task: task, didCompleteWithError: URLError(.timedOut))
        collector.cancel()  // too late: the first end counts
        await #expect(throws: URLError(.timedOut)) { try await collector.run(task) }
        #expect(task.state == .suspended, "not started after it ended")

        let cancelled = LimitedCollector(limit: 10)
        cancelled.cancel()
        await #expect(throws: URLError(.cancelled)) { try await cancelled.run(task) }
    }

    @Test func onlyCompleteJPEGsOfSaneSizeAreImages() throws {
        let full = try jpeg()
        #expect(WallpaperClient.imageSize(full) != nil)
        #expect(WallpaperClient.imageSize(Data(full.prefix(full.count / 3))) == nil, "truncated JPEG")
        let gif = Data([
            0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 1, 0, 1, 0, 0x80, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF,
            0x21, 0xF9, 4, 1, 0, 0, 0, 0, 0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0, 2, 2, 0x44, 1, 0, 0x3B,
        ])
        #expect(WallpaperClient.imageSize(gif) == nil, "GIF")
        #expect(WallpaperClient.imageSize(try jpeg(width: 12_000, height: 8)) == nil, "wider than 10,000 px")
    }
}

/// Runs something once, from any thread.
nonisolated final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ work: () -> Void) { if first() { work() } }
    /// `true` the first time only.
    func first() -> Bool {
        lock.withLock {
            defer { done = true }
            return !done
        }
    }
}

/// Set from any thread.
nonisolated final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// exFAT and FAT drives can't rename without replacing (`RENAME_EXCL`); `FileTestSeams.withoutExclusiveRename`
/// takes that path here. Wallglobe must then never replace, remove or forget anything it can't prove is its own.
@Suite @MainActor struct ExFATPathTests {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    var file: URL { dir.appending(path: "2026-12-10_bing_Deer-1a2b3c4d_uhd.jpg") }

    private func names() throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)) }

    @Test func publishingCopiesIntoAFreeNameAndNeverReplaces() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let jpeg = try testJPEG()
        try await FileTestSeams.$withoutExclusiveRename.withValue(true) {
            let (partial, _) = try await Desktop.writePartial(jpeg, for: file)
            let identity = try #require(try await Desktop.publish(partial, to: file), "a copy: the identity of its own")
            #expect(try Desktop.fileIdentity(file) == identity && Data(contentsOf: file) == jpeg)
            #expect(try names() == [file.lastPathComponent], "the temporary file is gone")

            await #expect(throws: CocoaError.self) { try await Desktop.write(Data("second".utf8), to: file) }
            #expect(try Data(contentsOf: file) == jpeg, "taken: never replaced")
            #expect(try names() == [file.lastPathComponent])
        }
    }

    @Test func deletingAndPuttingBackNeverReplaces() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileTestSeams.$withoutExclusiveRename.withValue(true) {
            try Data("ours".utf8).write(to: file)
            #expect(Desktop.removeOwnFile(file, identity: try #require(Desktop.fileIdentity(file))) && Desktop.isMissing(file))

            // Another file takes the name before the move: it is put back, copied under its name
            try Data("ours".utf8).write(to: file)
            let ours = try #require(Desktop.fileIdentity(file))
            let theirs = dir.appending(path: "theirs")
            try Data("theirs".utf8).write(to: theirs)
            #expect(!Desktop.removeOwnFile(file, identity: ours) { _ = rename(theirs.path, file.path) })
            #expect(try Data(contentsOf: file) == Data("theirs".utf8) && (try names()) == [file.lastPathComponent])

            // And yet another one takes the name before it is put back: both are kept
            try FileManager.default.removeItem(at: file)
            try Data("ours".utf8).write(to: file)
            try Data("theirs".utf8).write(to: theirs)
            let removed = Desktop.removeOwnFile(file, identity: try #require(Desktop.fileIdentity(file))) {
                _ = rename(theirs.path, file.path)
            } beforeRestoring: {
                try? Data("third".utf8).write(to: file)
            }
            #expect(!removed)
            #expect(try Data(contentsOf: file) == Data("third".utf8))
            let recovered = try #require(try names().first { $0.contains("(recovered ") })
            #expect(try Data(contentsOf: dir.appending(path: recovered)) == Data("theirs".utf8) && (try names()).count == 2)
        }
    }

    /// Putting back by copying: the original goes only while the name provably is the copy – here another
    /// file takes the name right after the copy was made, and the original is put back next to it.
    @Test func theOriginalStaysUnlessTheCopyIsProvablyInPlace() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let trash = dir.appending(path: Desktop.trashName)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staged = trash.appending(path: "notes.txt.\(UUID().uuidString)")
        try Data("the user's notes".utf8).write(to: staged)
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: staged.path)
        let theirs = dir.appending(path: "theirs"), target = dir.appending(path: "notes.txt")
        try Data("another file".utf8).write(to: theirs)
        let once = Once()
        await FileTestSeams.$withoutExclusiveRename.withValue(true) {
            await FileTestSeams.$afterExclusiveCopy.withValue({ once.run { _ = rename(theirs.path, target.path) } }) {
                await Desktop.recoverTrash(in: dir)
            }
        }
        #expect(try Data(contentsOf: target) == Data("another file".utf8), "the file that took the name stays")
        let recovered = try #require(try names().first { $0.hasPrefix("notes (recovered ") })
        let url = dir.appending(path: recovered)
        #expect(try Data(contentsOf: url) == Data("the user's notes".utf8), "the original is put back, not lost")
        let date = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        #expect(date == modified, "with its dates")
        #expect(try Desktop.isMissing(trash) && names().count == 2)
    }

    /// A copy without the original's metadata (extended attributes, dates) doesn't replace it: the original
    /// stays in the trash, to be put back again.
    @Test func theOriginalStaysWhenItsMetadataCantBeCopied() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let trash = dir.appending(path: Desktop.trashName)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staged = trash.appending(path: "notes.txt.\(UUID().uuidString)")
        try Data("the user's notes".utf8).write(to: staged)
        // Twice, like two launches: the copy is there already, no "recovered" one is added
        for _ in 0..<2 {
            await FileTestSeams.$withoutExclusiveRename.withValue(true) {
                await FileTestSeams.$failMetadataCopy.withValue(true) { await Desktop.recoverTrash(in: dir) }
            }
        }
        #expect(try Data(contentsOf: dir.appending(path: "notes.txt")) == Data("the user's notes".utf8))
        #expect(try Data(contentsOf: staged) == Data("the user's notes".utf8), "the original is kept")
        #expect(try names() == ["notes.txt", Desktop.trashName])
    }

    /// A "recovered" copy with the same content counts as a copy that is there already.
    @Test func anIdenticalRecoveredCopyIsntMadeAgain() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let trash = dir.appending(path: Desktop.trashName)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data("theirs".utf8).write(to: dir.appending(path: "notes.txt"))
        try Data("the user's notes".utf8).write(to: dir.appending(path: "notes (recovered 2026-12-01 10.00.00).txt"))
        try Data("the user's notes".utf8).write(to: trash.appending(path: "notes.txt.\(UUID().uuidString)"))
        await FileTestSeams.$withoutExclusiveRename.withValue(true) { await Desktop.recoverTrash(in: dir) }
        #expect(try names() == ["notes.txt", "notes (recovered 2026-12-01 10.00.00).txt", Desktop.trashName])
    }

    @Test func leftoversInTheTrashArePutBackByCopying() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let trash = dir.appending(path: Desktop.trashName)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data("a".utf8).write(to: trash.appending(path: "\(file.lastPathComponent).\(UUID().uuidString)"))
        try Data("theirs".utf8).write(to: dir.appending(path: "notes.txt"))
        try Data("b".utf8).write(to: trash.appending(path: "notes.txt.\(UUID().uuidString)"))
        await FileTestSeams.$withoutExclusiveRename.withValue(true) { await Desktop.recoverTrash(in: dir) }
        #expect(
            try Data(contentsOf: file) == Data("a".utf8) && (try Data(contentsOf: dir.appending(path: "notes.txt"))) == Data("theirs".utf8))
        let recovered = try #require(try names().first { $0.hasPrefix("notes (recovered ") })
        #expect(try Data(contentsOf: dir.appending(path: recovered)) == Data("b".utf8))
        #expect(try Desktop.isMissing(trash) && names().count == 3)
    }

    @Test func imagesAreDownloadedAndSet() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let a = sample("a"), b = sample("b", day: "2026-12-08")
        let store = sandbox.store(client: ScriptedService(feed: [a, b], image: try testJPEG()))
        await FileTestSeams.$withoutExclusiveRename.withValue(true) {
            #expect(await store.applyNewest())
            store.select(offset: 1)
            store.applyCurrent()
            #expect(await eventually { sandbox.desktop.shown == [b.fileName(uhd: true)] })
        }
        for image in [a, b] {
            #expect(
                store.ownedFiles.files[Desktop.canonicalPath(sandbox.file(image))] == Desktop.fileIdentity(sandbox.file(image)),
                "the copy is recorded")
        }
    }

    /// What a crash leaves half-written under an image's name is not taken for the image – and, not being
    /// known as Wallglobe's, neither replaced nor deleted.
    @Test func aHalfWrittenFileIsNeitherUsedNorDeleted() async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let a = sample("a")
        let jpeg = try testJPEG()
        try FileManager.default.createDirectory(at: sandbox.folder, withIntermediateDirectories: true)
        let half = jpeg.prefix(jpeg.count / 2)
        try half.write(to: sandbox.file(a))
        let service = ScriptedService(feed: [a], image: jpeg)
        let store = sandbox.store(client: service)
        try await FileTestSeams.$withoutExclusiveRename.withValue(true) {
            #expect(await !store.applyNewest())
            #expect(store.errorMessage?.contains(a.fileName(uhd: true)) == true, "the user is told which file to delete")
            // A refresh that works clears the message; trying again shows it again
            await store.refreshAndWait(force: true)
            try #require(store.errorMessage == nil)
            #expect(await !store.applyNewest())
            #expect(store.errorMessage?.contains(a.fileName(uhd: true)) == true)
            await store.cleanUpAndWait()
        }
        #expect(service.downloads.isEmpty, "not downloaded again and again only to find the name taken")
        #expect(try sandbox.desktop.shown == [nil] && Data(contentsOf: sandbox.file(a)) == half)
        #expect(Desktop.isCachedImage(sandbox.file(a), recorded: nil) == false)
    }
}

@Suite @MainActor struct FileRobustnessTests {
    @Test(arguments: ["٢٠٢٦-١٢-٠٩_bing_A-0000abcd_uhd.jpg", "２０２６-12-09_bing_A-0000abcd_uhd.jpg"])
    func ownFileNamesAreASCIIOnly(name: String) {
        #expect(!Desktop.isOwnFileName(name) && !Desktop.isOwnFileName(name, includingLegacy: true))
    }

    @Test func homeFolderIsShownAsTilde() {
        #expect(Desktop.displayPath(Desktop.realHome) == "~")
        #expect(Desktop.displayPath(Desktop.defaultFolder) == "~/Pictures/Wallglobe")
    }

    @Test func theVolumeUUIDIsTheFilesOwn() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "a.jpg")
        try Data("ours".utf8).write(to: file)
        let expected = try #require(try file.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        #expect(Desktop.volumeUUID(of: file) == expected && Desktop.fileIdentity(file)?.hasPrefix(expected + "/") == true)
    }

    @Test func fileIdentityChangesWhenAFileIsReplaced() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "a.jpg")
        try Data("ours".utf8).write(to: file)
        let ours = try #require(Desktop.fileIdentity(file))
        try FileManager.default.removeItem(at: file)
        try Data("theirs".utf8).write(to: dir.appending(path: "other"))  // occupy the old inode number
        try Data("theirs".utf8).write(to: file)
        #expect(Desktop.fileIdentity(file) != ours)
        #expect(Desktop.fileIdentity(dir) == nil, "folders have no file identity")
    }

    @Test func writingNeverOverwrites() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "x.jpg")
        try await Desktop.write(Data("first".utf8), to: file)
        await #expect(throws: (any Error).self) { try await Desktop.write(Data("second".utf8), to: file) }
        #expect(try String(contentsOf: file, encoding: .utf8) == "first")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 1, "no partial files left")
    }
}

@Suite @MainActor struct PreferenceRobustnessTests {
    @Test(arguments: ["42", "xx-XX", "de-DE/../../x", ""])
    func unknownMarketsFallBackToDefault(value: String) {
        let sandbox = TestSandbox(defaults: ["market": value])
        defer { sandbox.remove() }
        #expect(WallpaperClient.markets.contains(sandbox.store().market))
    }

    @Test func wrongTypesFallBackSafely() {
        let sandbox = TestSandbox(defaults: [
            "source": 7, "menuBarSymbol": "trash", "lastCheck": "yesterday", "ownedFiles": ["a", 1], "rotation": 17,
            "rotationPool": "everything", "screenFiles": "x",
        ])
        defer { sandbox.remove() }
        let store = sandbox.store()
        #expect(store.source == .bing && store.menuBarSymbol == MenuBarSymbol.all[0].name)
        #expect(store.rotation == 0 && store.rotationPool == .recent)
        #expect(store.prefs.date(.lastCheck) == nil && store.ownedFiles.files.isEmpty && store.prefs.screenFiles.isEmpty)
        store.select(offset: 5)
        store.select(offset: -99)
        #expect(store.index == 0 && store.current == nil)
    }
}

/// Opt-in: `WALLGLOBE_VOLUME_TESTS=<folder>` runs these against disk images of their own, mounted (not
/// browsable) in that folder with `hdiutil`. The hosted CI runner opts in separately.
private let volumeTests = ProcessInfo.processInfo.environment["WALLGLOBE_VOLUME_TESTS"].map {
    URL(filePath: $0, directoryHint: .isDirectory)
}

/// A disk image of its own, mounted at a folder in `volumeTests`.
private final class Volume {
    let image: URL
    let mount: URL
    private var mountedAt: URL?

    init(_ format: String, name: String = "WGTEST") throws {
        let base = try #require(volumeTests)
        image = base.appending(path: "volume-\(UUID().uuidString).dmg")
        mount = base.appending(path: "mount-\(UUID().uuidString)", directoryHint: .isDirectory)
        // Below about 33 MB there is no FAT32, only FAT12 or FAT16
        try Self.hdiutil([
            "create", "-quiet", "-size", format.hasSuffix("FAT32") ? "64m" : "20m", "-fs", format, "-volname", name, image.path,
        ])
        try attach()
    }

    func attach(at destination: URL? = nil) throws {
        let target = destination ?? mount
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Self.hdiutil(["attach", "-quiet", "-nobrowse", "-mountpoint", target.path, image.path])
        mountedAt = target
    }

    func detach() {
        if let mountedAt { try? Self.hdiutil(["detach", "-quiet", "-force", mountedAt.path]) }
        mountedAt = nil
    }

    func destroy() {
        detach()
        try? FileManager.default.removeItem(at: image)
        try? FileManager.default.removeItem(at: mount)
    }

    private static func hdiutil(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/hdiutil")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}

@Suite(.serialized, .enabled(if: volumeTests != nil, "set WALLGLOBE_VOLUME_TESTS=<folder> to run")) @MainActor
struct VolumeTests {
    private func store(_ sandbox: TestSandbox, folder: URL, feed: [Wallpaper]) throws -> WallpaperStore {
        WallpaperStore(
            preferences: Preferences(sandbox.defaults), library: sandbox.library,
            client: StubService(feed: feed, image: try testJPEG()), folder: folder, desktop: sandbox.desktop,
            system: sandbox.system.hooks)
    }

    /// exFAT and FAT (the usual USB stick formats) have no `RENAME_EXCL`: nothing could be saved there.
    @Test(arguments: ["ExFAT", "MS-DOS", "MS-DOS FAT32"])
    func aFolderOnAnExFATOrFATDriveWorks(format: String) async throws {
        let volume = try Volume(format)
        defer { volume.destroy() }
        let folder = volume.mount.appending(path: "Wallglobe", directoryHint: .isDirectory)
        let file = folder.appending(path: "2026-12-09_bing_A-12345678_uhd.jpg")
        try await Desktop.write(Data("first".utf8), to: file)
        await #expect(throws: (any Error).self) { try await Desktop.write(Data("second".utf8), to: file) }
        #expect(try String(contentsOf: file, encoding: .utf8) == "first", "never overwritten")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [file.lastPathComponent], "nothing left over")
        let identity = try #require(Desktop.fileIdentity(file))
        #expect(Desktop.removeOwnFile(file, identity: identity) && Desktop.isMissing(file))

        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let a = sample("a")
        let store = try store(sandbox, folder: folder, feed: [a])
        try await SetImageOfTheDayIntent.run(store)
        #expect(sandbox.desktop.shown == [a.fileName(uhd: true)] && store.errorMessage == nil)
        // The same file is recognized after the drive was unplugged
        let saved = folder.appending(path: a.fileName(uhd: true)), before = try #require(Desktop.fileIdentity(saved))
        volume.detach()
        try volume.attach()
        #expect(Desktop.fileIdentity(saved) == before)
        let image = folder.appending(path: a.fileName(uhd: true))
        let recorded = try #require(store.ownedFiles.files[Desktop.canonicalPath(image)])
        #expect(Desktop.fileIdentity(image) == recorded && Desktop.allowsDeletion(recorded), "recorded as the copy it is")
    }

    /// A record of an earlier version on another drive is never upgraded: its device number may have been
    /// another drive's.
    /// In the App Sandbox the root of an external drive is out of reach – only the chosen folder is. The
    /// volume's UUID comes from the file's own descriptor; a root nobody may read stands in for that here.
    @Test func theVolumeUUIDNeedsNoAccessToTheVolumesRoot() async throws {
        let volume = try Volume("APFS")  // keeps permissions, unlike exFAT and FAT
        defer {
            _ = chmod(volume.mount.path, 0o755)
            volume.destroy()
        }
        let folder = volume.mount.appending(path: "Wallglobe", directoryHint: .isDirectory)
        let file = folder.appending(path: "2026-12-09_bing_A-12345678_uhd.jpg")
        try await Desktop.write(try testJPEG(), to: file)
        let expected = try #require(try volume.mount.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        try #require(chmod(volume.mount.path, 0o111) == 0)
        let root = open(volume.mount.path, O_RDONLY | O_DIRECTORY)
        if root >= 0 { close(root) }
        try #require(root < 0, "the root can't be opened")
        let identity = try #require(Desktop.fileIdentity(file))
        #expect(identity.hasPrefix(expected + "/") && Desktop.allowsDeletion(identity))
    }

    @Test func earlierRecordsOnAnotherDriveStayUnused() async throws {
        let volume = try Volume("APFS")
        defer { volume.destroy() }
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let folder = volume.mount.appending(path: "Wallglobe", directoryHint: .isDirectory)
        let old = sample("old", day: "2026-11-01")
        let file = folder.appending(path: old.fileName(uhd: true))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("image".utf8).write(to: file)
        var info = stat()
        try #require(lstat(file.path, &info) == 0)
        let store = try store(sandbox, folder: folder, feed: [sample("a")])
        let legacy = "\(info.st_dev):\(info.st_ino)"
        try await store.ownedFiles.update { $0[Desktop.canonicalPath(file)] = legacy }
        await store.cleanUpAndWait()
        await store.cleanUpAndWait()
        #expect(!Desktop.isMissing(file) && store.ownedFiles.files.values.contains(legacy))
    }

    /// The folder was chosen on one drive; at launch another one of the same name is mounted in its place, with
    /// a folder of the same name on it.
    @Test(arguments: ["APFS", "ExFAT"])
    func aChosenFolderIsNotReplacedByOneOnAnotherDriveOfTheSameName(format: String) async throws {
        let driveA = try Volume(format, name: "STICK")
        defer { driveA.destroy() }
        let driveB = try Volume(format, name: "STICK")
        defer { driveB.destroy() }
        let folder = driveA.mount.appending(path: "Wallglobe", directoryHint: .isDirectory)
        for drive in [driveA, driveB] {
            try FileManager.default.createDirectory(at: drive.mount.appending(path: "Wallglobe"), withIntermediateDirectories: true)
        }
        try #require(Desktop.volumeUUID(of: driveA.mount) != Desktop.volumeUUID(of: driveB.mount))
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        sandbox.defaults.set(try folder.bookmarkData(options: .withSecurityScope), forKey: "folderBookmark")
        driveB.detach()
        driveA.detach()
        try driveB.attach(at: driveA.mount)

        let store = sandbox.store()
        defer { store.stop() }
        store.startWork()
        #expect(ImageRepository.isSameFolder(store.folder, sandbox.folder), "not the folder on the other drive")
        #expect(store.folderWarning != nil && store.hasCustomFolder, "the choice is kept for when its drive is back")

        driveB.detach()
        try driveA.attach()
        sandbox.system.post(NSWorkspace.didMountNotification)
        #expect(await eventually { store.folderWarning == nil })
        #expect(Desktop.canonicalPath(store.folder) == Desktop.canonicalPath(folder))
        store.stop()
        driveA.detach()
    }

    /// Two drives mounted at the same path, with the same file name and file number but different volume UUIDs.
    @Test func aFileOnAnotherDriveWithTheSameNameIsKept() async throws {
        func number(_ url: URL) throws -> ino_t {
            var info = stat()
            try #require(lstat(url.path, &info) == 0)
            return info.st_ino
        }
        let driveA = try Volume("APFS", name: "STICK")
        defer { driveA.destroy() }
        let driveB = try Volume("APFS", name: "STICK")
        defer { driveB.destroy() }
        let folder = driveA.mount.appending(path: "Wallglobe", directoryHint: .isDirectory)
        let sandbox = TestSandbox(defaults: ["keepArchive": false, "uhd": false])
        defer { sandbox.remove() }
        let old = sample("old", day: "2026-11-01")
        let file = folder.appending(path: old.fileName(uhd: false))
        let other = driveB.mount.appending(path: "Wallglobe").appending(path: file.lastPathComponent)
        let store = try store(sandbox, folder: folder, feed: [sample("a")])
        defer { store.stop() }
        await store.refreshAndWait(force: true)
        await store.cleanUpAndWait()

        // Mount-time metadata can consume numbers on either volume. Advance the lower one
        // until a real pair matches, before publishing either file under its final name.
        let jpeg = try testJPEG(), userData = Data("the user's own file".utf8)
        var ours = try await Desktop.writePartial(jpeg, for: file)
        var theirs = try await Desktop.writePartial(userData, for: other)
        for _ in 0..<10_000 {
            let a = try number(ours.partial), b = try number(theirs.partial)
            if a == b { break }
            if a < b {
                Desktop.unlinkFile(ours.partial)
                ours = try await Desktop.writePartial(jpeg, for: file)
            } else {
                Desktop.unlinkFile(theirs.partial)
                theirs = try await Desktop.writePartial(userData, for: other)
            }
        }
        let matched = try number(ours.partial)
        try #require(try number(theirs.partial) == matched)
        let original = ours
        try #require(try await store.writeOwned(file) { original })
        try #require(await store.addFavorite(old))
        try await Desktop.publish(theirs.partial, to: other)
        try #require(try number(file) == matched)
        let recorded = try #require(store.ownedFiles.files[Desktop.canonicalPath(file)])
        let originalVolume = try #require(Desktop.volumeUUID(of: folder))
        driveB.detach()
        driveA.detach()

        try driveB.attach(at: driveA.mount)
        let otherVolume = try #require(Desktop.volumeUUID(of: folder))
        try #require(originalVolume != otherVolume)
        try #require(try number(file) == matched)

        store.toggleFavorite(old)
        await store.cleanUpAndWait()
        #expect(try String(contentsOf: file, encoding: .utf8) == "the user's own file")
        #expect(store.ownedFiles.files[Desktop.canonicalPath(file)] == recorded)
        driveB.detach()
        try driveA.attach()
        await store.cleanUpAndWait()
        #expect(Desktop.isMissing(file), "the original drive's record was preserved")
        driveA.detach()
    }
}
