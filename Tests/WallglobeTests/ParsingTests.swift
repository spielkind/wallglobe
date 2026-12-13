import AppKit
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
        let images = Bing.parse(json)
        let first = try #require(images.first)
        #expect(images.count == 2)
        #expect(first.name == "TempleApollo")
        #expect(first.caption == "Apollon-Tempel in Side, Antalya, Türkei")
        #expect(first.credit == "© ozgurdonmaz/Getty Images")
        #expect(first.uhdURL.absoluteString == "https://www.bing.com/th?id=OHR.TempleApollo_DE-DE5931597426_UHD.jpg")
        #expect(first.hdURL.absoluteString.hasSuffix("_1920x1080.jpg"))
        #expect(first.day == "2026-12-09")
        // Literal names: images downloaded by earlier versions are found again only if they never change
        #expect(first.fileName(uhd: true) == "2026-12-09_bing_TempleApollo-1c93066a_uhd.jpg")
        #expect(first.fileName(uhd: false) == "2026-12-09_bing_TempleApollo-1c93066a_hd.jpg")
        #expect(first.published == ISO8601DateFormatter().date(from: "2026-12-08T23:00:00Z"))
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
        let items: [Any] =
            [["item": 42], [:], NSNull(), "text"] + [ad, insecure, foreignHost, "garbage"].map { ["item": $0] }
        let feed = try JSONSerialization.data(withJSONObject: ["batchrsp": ["items": items]])
        let images = Spotlight.parse(feed, day: "2026-12-09")
        let image = try #require(images.first)
        #expect(images.count == 1)
        #expect(image.id == "spotlight-128")
        #expect(image.name == "LakeInariKayak")
        #expect(image.caption == "Inarisee, Finnland")
        #expect(image.hdURL == image.uhdURL && !image.hasSizes)
        #expect(image.fileName(uhd: false) == "2026-12-09_spotlight_LakeInariKayak-ef0b3d9f_uhd.jpg")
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
        ("2026-12-08_bing_TempleApollo-0a1b2c3d_uhd.jpg", true),
        ("2026-12-08_spotlight_Lake1-0a1b2c3d_hd.jpg", true),
        ("2026-12-08_bing_TempleApollo_uhd.jpg", false),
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
        let file = dir.appending(path: "2026-12-08_bing_A-0a1b2c3d_uhd.jpg")
        let folder = dir.appending(path: "2026-12-08_bing_B-0a1b2c3d_uhd.jpg")
        let link = dir.appending(path: "2026-12-08_bing_C-0a1b2c3d_uhd.jpg")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(Desktop.isOwnFile(file))
        #expect(!Desktop.isOwnFile(folder))
        #expect(!Desktop.isOwnFile(link))
    }

    @Test func aMissingPictureIsGoneOnlyWhereItsDriveIsThere() throws {
        let mounted: dev_t = 7, volumes: dev_t = 1
        func gone(_ folder: String, parent: Bool = true, type: String = "apfs", device: dev_t = 1) -> Bool {
            Desktop.isGone(nearestFolder: folder, isParent: parent, fileSystem: type, device: device, volumesDevice: volumes)
        }
        #expect(gone("/Users/me/Pictures"), "deleted on the startup disk")
        #expect(gone("/Users/me", parent: false), "deleted with its folder")
        #expect(!gone("/net/nas", type: "autofs"), "an automounted share that isn't reachable")
        #expect(!gone("/Volumes", parent: false), "the drive isn't mounted")
        #expect(!gone("/Volumes/NAS"), "the empty mount folder an unmounted share left behind")
        #expect(gone("/Volumes/Card/DCIM", device: mounted), "deleted on a mounted drive")
        #expect(!gone("/Volumes/NO NAME", parent: false, device: mounted), "another drive of the same name")
        #expect(
            !Desktop.isGone(nearestFolder: "/Volumes/Card", isParent: true, fileSystem: "msdos", device: mounted, volumesDevice: nil),
            "can't be compared")
    }

    @Test func aLinkToADriveThatIsntThereKeepsThePicture() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = dir.appending(path: "NAS")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/Volumes/\(UUID().uuidString)")
        #expect(!Desktop.isGone(link.appending(path: "Photos/holiday.jpg")))
        #expect(Desktop.isGone(dir.appending(path: "Photos/holiday.jpg")), "a real folder: deleted with its folder")
    }

    @Test func onlyDefaultMissingOrOwnWallpapersAreReplacedOnOtherSpaces() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let mine = dir.appending(path: "holiday.jpg")
        let exported = FileManager.default.temporaryDirectory.appending(path: "2026-12-09_bing_A-0a1b2c3d_uhd.jpg")
        try Data("x".utf8).write(to: mine)
        let own = [dir]
        #expect(!Desktop.isReplaceable(nil, ownFolders: own), "unreadable: may be anything, left alone")
        #expect(Desktop.isReplaceable(URL(filePath: "/System/Library/CoreServices/DefaultDesktop.heic"), ownFolders: own))
        #expect(Desktop.isReplaceable(URL(filePath: "/System/Library/Wallpapers/.default/DefaultAerial.heic"), ownFolders: own))
        #expect(Desktop.isReplaceable(dir.appending(path: "gone.jpg"), ownFolders: own), "really missing")
        let unmounted = URL(filePath: "/Volumes/\(UUID().uuidString)/Photos/holiday.jpg")
        #expect(!Desktop.isReplaceable(unmounted, ownFolders: own), "on a drive that isn't mounted: still the user's picture")
        #expect(Desktop.isReplaceable(dir.appending(path: "Gone/holiday.jpg"), ownFolders: own), "deleted with its folder")
        #expect(Desktop.isReplaceable(dir.appending(path: "2026-12-09_bing_TempleApollo.jpg"), ownFolders: own), "own, legacy name")
        #expect(!Desktop.isReplaceable(mine, ownFolders: own), "the user's picture")
        #expect(
            !Desktop.isReplaceable(URL(filePath: "/System/Library/Desktop Pictures/Mac Blue.heic"), ownFolders: own), "chosen Apple picture"
        )
        // Our naming outside our folders (e.g. a saved copy the user picked) stays
        try Data("x".utf8).write(to: exported)
        defer { try? FileManager.default.removeItem(at: exported) }
        #expect(!Desktop.isReplaceable(exported, ownFolders: own))
    }

    @Test func slugIsFilesystemSafe() {
        #expect(Wallpaper.slug("Hoch über/../Plateliai!") == "HochberPlateliai")
        #expect(Wallpaper.slug("///") == "image")
    }
}

@Suite struct SharePickerTests {
    @Test func onlyAClickInAnotherAppClosesTheGallery() {
        let gallery = NSRect(x: 100, y: 100, width: 400, height: 500)
        let inside = NSPoint(x: 200, y: 200), outside = NSPoint(x: 900, y: 200)
        #expect(!SharePicker.closesGallery(clickedElsewhere: false, buttonsDown: false, at: outside, gallery: gallery), "Esc")
        #expect(
            !SharePicker.closesGallery(clickedElsewhere: false, buttonsDown: true, at: inside, gallery: gallery), "a click in the gallery")
        #expect(SharePicker.closesGallery(clickedElsewhere: true, buttonsDown: false, at: inside, gallery: gallery), "reported click")
        #expect(
            SharePicker.closesGallery(clickedElsewhere: false, buttonsDown: true, at: outside, gallery: gallery), "report still to come")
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
