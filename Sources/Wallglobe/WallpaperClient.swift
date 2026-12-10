import Foundation
import ImageIO

/// Talks only to official Microsoft endpoints over HTTPS. No cookies, no cache, no identifiers.
nonisolated struct WallpaperClient: Sendable {
    /// The only hosts Wallglobe ever connects to – enforced for every request and redirect.
    static let allowedHosts: Set<String> = ["www.bing.com", "fd.api.iris.microsoft.com", "res.public.onecdn.static.microsoft"]

    static func isAllowed(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", let host = url.host() else { return false }
        return allowedHosts.contains(host.lowercased())
    }

    /// Links handed to the browser ("Learn more") must be plain web links.
    static func webLink(_ string: String?) -> URL? {
        guard let string, let url = URL(string: string), url.scheme == "https", url.host() != nil else { return nil }
        return url
    }

    static let markets = [
        "de-DE", "en-US", "en-GB", "en-CA", "en-AU", "en-IN", "fr-FR", "fr-CA",
        "it-IT", "es-ES", "pt-BR", "ja-JP", "zh-CN",
    ]

    /// Images differ per country, so the region wins over the language (e.g. English on a German Mac → de-DE).
    static var defaultMarket: String { market(for: .current) }

    static func market(for locale: Locale) -> String {
        let lang = locale.language.languageCode?.identifier ?? "en"
        let region = locale.region?.identifier ?? "US"
        return markets.first { $0 == "\(lang)-\(region)" }
            ?? markets.first { $0.hasSuffix("-" + region) }
            ?? markets.first { $0.hasPrefix(lang + "-") }
            ?? "en-US"
    }

    let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        // After wake the network needs a moment; wait for it instead of failing right away
        config.waitsForConnectivity = true
        return URLSession(configuration: config, delegate: RedirectGuard(), delegateQueue: nil)
    }()

    func fetch(_ source: Source, market: String) async throws -> [Wallpaper] {
        switch source {
        case .bing: try Bing.parse(await get(Bing.feedURL(market: market)))
        case .spotlight: try Spotlight.parse(await get(Spotlight.feedURL(market: market)), day: Self.today())
        }
    }

    /// Downloads the image, falling back to HD when UHD is unavailable. Returns the size actually received.
    func download(_ wallpaper: Wallpaper, uhd: Bool) async throws -> (data: Data, uhd: Bool) {
        if uhd || !wallpaper.hasSizes, let data = try? await getImage(wallpaper.uhdURL) { return (data, true) }
        guard wallpaper.hasSizes else { throw URLError(.cannotDecodeContentData) }
        return (try await getImage(wallpaper.hdURL), false)
    }

    func getImage(_ url: URL) async throws -> Data {
        let data = try await get(url)
        guard Self.isImage(data) else { throw URLError(.cannotDecodeContentData) }
        return data
    }

    func get(_ url: URL) async throws -> Data {
        guard Self.isAllowed(url) else { throw URLError(.appTransportSecurityRequiresSecureConnection) }
        let (data, response) = try await session.data(from: url)
        guard Self.isAllowed(response.url), (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse, userInfo: [NSURLErrorFailingURLErrorKey: url])
        }
        return data
    }

    static func isImage(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return CGImageSourceGetCount(source) > 0 && CGImageSourceGetType(source) != nil
    }

    static func today() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: .now)
    }
}

/// Rejects redirects that would leave the allowed hosts.
private final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        WallpaperClient.isAllowed(request.url) ? request : nil
    }
}

// MARK: - Bing image of the day

nonisolated enum Bing {
    static let host = URL(string: "https://www.bing.com")!

    static func feedURL(market: String) -> URL {
        host.appending(path: "HPImageArchive.aspx").appending(queryItems: [
            .init(name: "format", value: "js"),
            .init(name: "idx", value: "0"),
            .init(name: "n", value: "8"),
            .init(name: "mkt", value: market),
        ])
    }

    private struct Feed: Decodable {
        struct Image: Decodable {
            let startdate: String
            let fullstartdate: String?
            let urlbase: String
            let copyright: String
            let copyrightlink: String?
            let title: String
        }
        let images: [Image]
    }

    /// Bing publishes each image at local midnight of its market (e.g. 23:00 UTC the day before for de-DE,
    /// 08:00 UTC for en-US). Rounding the UTC start to the nearest day gives the market's calendar day.
    static func day(fullStartDate: String?, startDate: String) -> String? {
        guard let start = dateParser.date(from: fullStartDate ?? startDate + "0000") else { return nil }
        return Wallpaper.dayFormat.string(from: start.addingTimeInterval(12 * 60 * 60))
    }

    private static let dateParser: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMddHHmm"
        return f
    }()

    static func parse(_ data: Data) throws -> [Wallpaper] {
        try JSONDecoder().decode(Feed.self, from: data).images.compactMap { img in
            // urlbase: "/th?id=OHR.TempleApollo_DE-DE5931597426"
            guard let day = day(fullStartDate: img.fullstartdate, startDate: img.startdate),
                let imageID = URLComponents(string: img.urlbase)?.queryItems?.first(where: { $0.name == "id" })?.value
            else { return nil }
            func image(_ suffix: String) -> URL {
                host.appending(path: "th").appending(queryItems: [.init(name: "id", value: imageID + suffix)])
            }
            let name = imageID.replacingOccurrences(of: "OHR.", with: "").prefix { $0 != "_" }
            let (caption, credit) = Wallpaper.splitCopyright(img.copyright)
            return Wallpaper(
                source: .bing, id: "bing-\(imageID)", name: Wallpaper.slug(String(name)),
                title: img.title, caption: caption, credit: credit,
                infoURL: WallpaperClient.webLink(img.copyrightlink), day: day,
                uhdURL: image("_UHD.jpg"), hdURL: image("_1920x1080.jpg"), thumbnailURL: image("_1280x768.jpg")
            )
        }
    }
}

// MARK: - Windows Spotlight

nonisolated enum Spotlight {
    static func feedURL(market: String) -> URL {
        let country = market.split(separator: "-").last.map(String.init) ?? "US"
        return URL(string: "https://fd.api.iris.microsoft.com/v4/api/selection")!.appending(queryItems: [
            .init(name: "placement", value: "88000820"),
            .init(name: "bcnt", value: "4"),
            .init(name: "country", value: country),
            .init(name: "locale", value: market),
            .init(name: "fmt", value: "json"),
        ])
    }

    private struct Feed: Decodable {
        struct Batch: Decodable { let items: [Item] }
        struct Item: Decodable { let item: String }
        let batchrsp: Batch
    }

    private struct Ad: Decodable {
        struct Asset: Decodable { let asset: String }
        struct Body: Decodable {
            let landscapeImage: Asset
            let title: String?
            let copyright: String?
            let iconHoverText: String?
            let ctaUri: String?
            let entityId: String?
        }
        let ad: Body
    }

    static func parse(_ data: Data, day: String) throws -> [Wallpaper] {
        let feed = try JSONDecoder().decode(Feed.self, from: data)
        return feed.batchrsp.items.compactMap { item in
            // Each item is itself a JSON document encoded as a string.
            guard let ad = try? JSONDecoder().decode(Ad.self, from: Data(item.item.utf8)).ad,
                let uhd = URL(string: ad.landscapeImage.asset), WallpaperClient.isAllowed(uhd)
            else { return nil }
            let location = ad.iconHoverText?.components(separatedBy: .newlines).first ?? ""
            let spotlightID = ad.ctaUri.flatMap { URLComponents(string: $0)?.queryItems?.first { $0.name == "spotlightid" }?.value }
            let name = (spotlightID ?? ad.title ?? "image").replacingOccurrences(of: "DS_", with: "")
            return Wallpaper(
                source: .spotlight, id: "spotlight-\(ad.entityId ?? uhd.lastPathComponent)",
                name: Wallpaper.slug(name), title: ad.title ?? location, caption: location,
                credit: ad.copyright, infoURL: WallpaperClient.webLink(ad.ctaUri), day: day,
                uhdURL: uhd, hdURL: uhd, thumbnailURL: nil  // Spotlight only serves 4K
            )
        }
    }
}
