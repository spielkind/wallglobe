import Foundation
import Testing

@testable import Wallglobe

@Suite struct BingTests {
    let json = Data(
        """
        {"images":[{"startdate":"20261208","fullstartdate":"202612082300","urlbase":"/th?id=OHR.TempleApollo_DE-DE5931597426",
        "copyright":"Apollon-Tempel in Side, Antalya, Türkei (© ozgurdonmaz/Getty Images)",
        "copyrightlink":"https://www.bing.com/search?q=Apollon","title":"Im Glanz der Geschichte"},
        {"startdate":"20261209","urlbase":"/th?id=OHR.Newer_DE-DE1","copyright":"No credit","title":"Newer"}]}
        """.utf8)

    @Test func parsesFeed() throws {
        let images = try Bing.parse(json)
        let first = try #require(images.first)
        #expect(images.count == 2)
        #expect(first.name == "TempleApollo")
        #expect(first.caption == "Apollon-Tempel in Side, Antalya, Türkei")
        #expect(first.credit == "© ozgurdonmaz/Getty Images")
        #expect(first.uhdURL.absoluteString == "https://www.bing.com/th?id=OHR.TempleApollo_DE-DE5931597426_UHD.jpg")
        #expect(first.hdURL.absoluteString.hasSuffix("_1920x1080.jpg"))
        #expect(first.day == "2026-12-09")
        #expect(first.fileName(uhd: true) == "2026-12-09_bing_TempleApollo_uhd.jpg")
        #expect(first.fileName(uhd: false) == "2026-12-09_bing_TempleApollo_hd.jpg")
        #expect(first.id == "bing-OHR.TempleApollo_DE-DE5931597426")
        #expect(first.infoURL?.absoluteString == "https://www.bing.com/search?q=Apollon")
        #expect(images[1].credit == nil)
    }

    /// The market's calendar day, whatever the Mac's time zone: de-DE starts 23:00 UTC the day before,
    /// en-US at 08:00 UTC, ja-JP at 15:00 UTC the day before.
    @Test(arguments: [
        ("202612082300", "20261208", "2026-12-09"),
        ("202612090800", "20261209", "2026-12-09"),
        ("202612081500", "20261208", "2026-12-09"),
    ])
    func dayIsTheMarketsCalendarDay(full: String, start: String, day: String) {
        #expect(Bing.day(fullStartDate: full, startDate: start) == day)
    }

    @Test func feedURLContainsMarket() {
        let url = Bing.feedURL(market: "ja-JP").absoluteString
        #expect(url.hasPrefix("https://www.bing.com/HPImageArchive.aspx?"))
        #expect(url.contains("mkt=ja-JP") && url.contains("n=8"))
    }
}

@Suite struct SpotlightTests {
    @Test func parsesDoubleEncodedItems() throws {
        let ad =
            #"{"ad":{"landscapeImage":{"asset":"https://res.public.onecdn.static.microsoft/creativeservice/x_ds_lake_3840x2160.jpg"},"title":"Auf dem Wasser","copyright":"© Westend61","iconHoverText":"Inarisee, Finnland\r\n© Westend61","ctaUri":"https://www.bing.com/spotlight?spotlightid=DS_LakeInariKayak&q=x","entityId":"128"}}"#
        let insecure = #"{"ad":{"landscapeImage":{"asset":"http://res.public.onecdn.static.microsoft/x.jpg"}}}"#
        let foreignHost = #"{"ad":{"landscapeImage":{"asset":"https://tracker.example/x.jpg"}}}"#
        let items = [ad, insecure, foreignHost, "garbage"].map { ["item": $0] }
        let feed = try JSONSerialization.data(withJSONObject: ["batchrsp": ["items": items]])
        let images = try Spotlight.parse(feed, day: "2026-12-09")
        let image = try #require(images.first)
        #expect(images.count == 1)
        #expect(image.id == "spotlight-128")
        #expect(image.name == "LakeInariKayak")
        #expect(image.caption == "Inarisee, Finnland")
        #expect(image.hdURL == image.uhdURL && !image.hasSizes)
        #expect(image.fileName(uhd: false) == "2026-12-09_spotlight_LakeInariKayak_uhd.jpg")
        #expect(image.uhdURL.absoluteString.hasSuffix("_3840x2160.jpg"))
    }

    @Test func feedURLDerivesCountry() {
        let url = Spotlight.feedURL(market: "fr-CA").absoluteString
        #expect(url.contains("country=CA") && url.contains("locale=fr-CA"))
    }
}

@Suite struct NetworkTests {
    @Test(arguments: [
        ("https://www.bing.com/th?id=x", true),
        ("https://fd.api.iris.microsoft.com/v4/api/selection", true),
        ("https://res.public.onecdn.static.microsoft/x.jpg", true),
        ("http://www.bing.com/th?id=x", false),
        ("https://www.bing.com.evil.example/x", false),
        ("https://example.com/x.jpg", false),
        ("file:///etc/passwd", false),
    ])
    func onlyAllowedHostsOverHTTPS(url: String, allowed: Bool) {
        #expect(WallpaperClient.isAllowed(URL(string: url)) == allowed)
    }

    @Test func learnMoreLinksMustBeWebLinks() {
        #expect(WallpaperClient.webLink("https://www.bing.com/search?q=x") != nil)
        #expect(WallpaperClient.webLink("file:///Applications/Calculator.app") == nil)
        #expect(WallpaperClient.webLink("x-apple.systempreferences:com.apple") == nil)
        #expect(WallpaperClient.webLink("http://www.bing.com") == nil)
    }
}

@Suite @MainActor struct DesktopTests {
    @Test(arguments: [
        ("2026-12-08_bing_TempleApollo_uhd.jpg", true),
        ("2026-12-08_spotlight_Lake1_hd.jpg", true),
        ("2026-12-08_bing_TempleApollo.jpg", false),
        ("holiday.jpg", false),
        ("2026-12-08_bing_../x_uhd.jpg", false),
    ])
    func ownFileNames(name: String, own: Bool) {
        #expect(Desktop.isOwnFileName(name) == own)
    }

    @Test func foldersAndSymlinksAreNeverOwnFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "2026-12-08_bing_A_uhd.jpg")
        let folder = dir.appending(path: "2026-12-08_bing_B_uhd.jpg")
        let link = dir.appending(path: "2026-12-08_bing_C_uhd.jpg")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(Desktop.isOwnFile(file))
        #expect(!Desktop.isOwnFile(folder))
        #expect(!Desktop.isOwnFile(link))
    }

    @Test func onlyDefaultMissingOrOwnWallpapersAreReplacedOnOtherSpaces() throws {
        let mine = FileManager.default.temporaryDirectory.appending(path: "holiday-\(UUID().uuidString).jpg")
        try Data("x".utf8).write(to: mine)
        defer { try? FileManager.default.removeItem(at: mine) }
        #expect(!Desktop.isReplaceable(mine))
        #expect(Desktop.isReplaceable(nil))
        #expect(Desktop.isReplaceable(URL(filePath: "/System/Library/Desktop Pictures/Tahoe.heic")))
        #expect(Desktop.isReplaceable(URL(filePath: "/Users/me/Pictures/Gone/missing.jpg")))
        #expect(Desktop.isReplaceable(URL(filePath: "/tmp/2026-12-09_bing_TempleApollo.jpg")))
        #expect(Desktop.isReplaceable(URL(filePath: "/tmp/2026-12-09_bing_TempleApollo_uhd.jpg")))
    }

    @Test func systemWallpapersMayBeReplaced() {
        #expect(Desktop.isSystemWallpaper(URL(filePath: "/System/Library/Desktop Pictures/Tahoe.heic")))
        #expect(!Desktop.isSystemWallpaper(URL(filePath: "/Users/me/Pictures/holiday.jpg")))
    }

    @Test func slugIsFilesystemSafe() {
        #expect(Wallpaper.slug("Hoch über/../Plateliai!") == "HochberPlateliai")
        #expect(Wallpaper.slug("///") == "image")
    }
}

@Suite struct MarketTests {
    @Test(arguments: [
        ("de_DE", "de-DE"), ("en_DE", "de-DE"), ("fr_CA", "fr-CA"), ("en_CA", "en-CA"),
        ("de_CH", "de-DE"), ("nl_NL", "en-US"),
    ])
    func picksMarketByRegionFirst(locale: String, market: String) {
        #expect(WallpaperClient.market(for: Locale(identifier: locale)) == market)
    }
}
