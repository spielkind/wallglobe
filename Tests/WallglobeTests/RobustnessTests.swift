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
        #expect(WallpaperClient.isImage(full))
        #expect(!WallpaperClient.isImage(Data(full.prefix(full.count / 3))), "truncated JPEG")
        let gif = Data([
            0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 1, 0, 1, 0, 0x80, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF,
            0x21, 0xF9, 4, 1, 0, 0, 0, 0, 0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0, 2, 2, 0x44, 1, 0, 0x3B,
        ])
        #expect(!WallpaperClient.isImage(gif), "GIF")
        #expect(!WallpaperClient.isImage(try jpeg(width: 12_000, height: 8)), "wider than 10,000 px")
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
