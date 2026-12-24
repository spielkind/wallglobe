import Foundation
import ImageIO

/// What the store needs from the network (a stub in tests).
nonisolated protocol WallpaperService: Sendable {
    func fetch(_ source: Source, market: String, automatic: Bool) async throws -> [Wallpaper]
    func download(_ wallpaper: Wallpaper, uhd: Bool, automatic: Bool, allowHDFallback: Bool) async throws -> (data: Data, uhd: Bool)
    func getImage(_ url: URL, automatic: Bool) async throws -> Data
}

/// Read the JPEG header, not the requested URL or file name. No full-size bitmap is decoded.
nonisolated struct ImageDimensions: Sendable {
    let width: Int
    let height: Int
    var isUHD: Bool { width >= 3840 && height >= 2160 }
    var label: String {
        if isUHD { return "4K" }
        if width == 1920 && height == 1080 { return "HD" }
        return "\(width) × \(height)"
    }

    init?(_ source: CGImageSource?) {
        guard let source, CGImageSourceGetType(source) as String? == "public.jpeg",
            CGImageSourceGetStatus(source) == .statusComplete,
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
            (1...WallpaperClient.maxImagePixels).contains(width), (1...WallpaperClient.maxImagePixels).contains(height),
            width * height <= WallpaperClient.maxImageArea
        else { return nil }
        self.width = width
        self.height = height
    }
}

/// Talks only to official Microsoft endpoints over HTTPS. No cookies, no cache, no identifiers.
nonisolated struct WallpaperClient: WallpaperService {
    /// The only hosts Wallglobe ever connects to – enforced for every request and redirect.
    static let allowedHosts: Set<String> = ["www.bing.com", "fd.api.iris.microsoft.com", "res.public.onecdn.static.microsoft"]

    static func isAllowed(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host(),
            url.user() == nil, url.password() == nil, url.port == nil || url.port == 443
        else { return false }
        return allowedHosts.contains(host.lowercased())
    }

    /// Upper bounds for what is accepted from the network.
    static let maxFeedBytes = 2_000_000
    static let maxImageBytes = 30_000_000
    static let maxImagePixels = 10_000
    /// The same limit everywhere images are decoded (previews, dimming): 8K is 33 megapixels.
    static let maxImageArea = 40_000_000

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

    /// User actions: wait for the network (e.g. right after wake) for up to 5 minutes.
    let session: URLSession
    /// Background checks and downloads don't wait: without a usable network (none yet after wake, or only
    /// Low Data Mode or an expensive one for images) they fail at once with an offline error, which doesn't
    /// count as an attempt; the store checks again when the network comes back. At most a minute each.
    let backgroundSession: URLSession

    /// The clock feeds are dated by (Spotlight's day, Bing's plausible start times).
    let now: @Sendable () -> Date

    /// `protocolClasses`: tests answer the requests themselves (`URLProtocol`), nothing goes to the network;
    /// `now`: and set the clock.
    init(protocolClasses: [AnyClass]? = nil, now: @escaping @Sendable () -> Date = { .now }) {
        self.now = now
        session = Self.makeSession(waitForNetwork: true, timeout: 300, protocolClasses: protocolClasses)
        backgroundSession = Self.makeSession(waitForNetwork: false, timeout: 60, protocolClasses: protocolClasses)
    }

    private static func makeSession(waitForNetwork: Bool, timeout: TimeInterval, protocolClasses: [AnyClass]?) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        if let protocolClasses { config.protocolClasses = protocolClasses }
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = timeout
        config.waitsForConnectivity = waitForNetwork
        // Don't reveal app version or OS version; the feeds don't need either
        config.httpAdditionalHeaders = ["User-Agent": "Wallglobe", "Accept-Language": "en"]
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: RedirectGuard(), delegateQueue: nil)
    }

    /// Network problems a background check just skips (it tries again later) – no error message.
    static func isTransient(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        let codes: Set<URLError.Code> = [
            .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost,
            .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed, .cancelled,
        ]
        return error.networkUnavailableReason != nil || codes.contains(error.code)
    }

    /// No (usable) network: nothing reached the server, so it doesn't count as an attempt. Includes a
    /// background request that isn't allowed on the current network (Low Data Mode, expensive).
    static func isOffline(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return error.code == .notConnectedToInternet || error.networkUnavailableReason != nil
    }

    /// A feed without any usable image counts as a failure, so the stored history is kept.
    /// `automatic`: a background check – it doesn't wait for a network (only the user's requests do).
    @concurrent
    func fetch(_ source: Source, market: String, automatic: Bool = false) async throws -> [Wallpaper] {
        let images =
            switch source {
            case .bing:
                Bing.parse(try await get(Bing.feedURL(market: market), limit: Self.maxFeedBytes, automatic: automatic), now: now())
            case .spotlight:
                Spotlight.parse(
                    try await get(Spotlight.feedURL(market: market), limit: Self.maxFeedBytes, automatic: automatic),
                    day: Self.today(now()))
            }
        guard !images.isEmpty else { throw URLError(.cannotParseResponse) }
        return images
    }

    /// Downloads the image, falling back to HD when UHD is unavailable. Returns the size actually received.
    @concurrent
    func download(_ wallpaper: Wallpaper, uhd: Bool, automatic: Bool = false, allowHDFallback: Bool = true) async throws -> (
        data: Data, uhd: Bool
    ) {
        if uhd || !wallpaper.hasSizes {
            do {
                let (data, size) = try await image(wallpaper.uhdURL, automatic: automatic)
                return (data, size.isUHD)
            } catch {
                // Only a missing or unusable UHD version falls back to HD – not network problems
                let fallback: Set<URLError.Code> = [.badServerResponse, .cannotDecodeContentData, .dataLengthExceedsMaximum]
                guard allowHDFallback, wallpaper.hasSizes, !Task.isCancelled, let code = (error as? URLError)?.code, fallback.contains(code)
                else {
                    throw error
                }
            }
        }
        return (try await getImage(wallpaper.hdURL, automatic: automatic), false)
    }

    @concurrent
    func getImage(_ url: URL, automatic: Bool = false) async throws -> Data {
        try await image(url, automatic: automatic).0
    }

    @concurrent
    private func image(_ url: URL, automatic: Bool) async throws -> (Data, ImageDimensions) {
        let data = try await get(url, limit: Self.maxImageBytes, automatic: automatic, image: true)
        guard let size = Self.imageSize(data) else { throw URLError(.cannotDecodeContentData) }
        return (data, size)
    }

    /// GET with the allowlist checked before the request and after redirects, and a size limit that is
    /// enforced while receiving – an oversized response is cancelled, not buffered.
    @concurrent
    func get(_ url: URL, limit: Int, automatic: Bool = false, image: Bool = false) async throws -> Data {
        guard Self.isAllowed(url) else { throw URLError(.appTransportSecurityRequiresSecureConnection) }
        var request = URLRequest(url: url)
        // Background image downloads (a few MB) need a network that is neither in Low Data Mode nor
        // expensive (personal hotspot, cellular); the small feeds and everything the user asks for don't
        if automatic && image {
            request.allowsConstrainedNetworkAccess = false
            request.allowsExpensiveNetworkAccess = false
        }
        let collector = LimitedCollector(limit: limit)
        let task = (automatic ? backgroundSession : session).dataTask(with: request)
        task.delegate = collector
        return try await withTaskCancellationHandler {
            try await collector.run(task)
        } onCancel: {
            collector.cancel()
            task.cancel()
        }
    }

    /// A complete JPEG of sane size – truncated files, other formats and decompression bombs are rejected.
    static func imageSize(_ data: Data) -> ImageDimensions? {
        guard isCompleteJPEG(data) else { return nil }
        return ImageDimensions(CGImageSourceCreateWithData(data as CFData, nil))
    }

    /// JPEG files end with the EOI marker FF D9; a cut-off download doesn't.
    static func isCompleteJPEG(_ data: Data) -> Bool {
        guard data.count > 4, data[data.startIndex] == 0xFF, data[data.startIndex + 1] == 0xD8 else { return false }
        let tail = Array(data.suffix(16))
        return zip(tail, tail.dropFirst()).contains { $0 == 0xFF && $1 == 0xD9 }
    }

    static func today(_ now: Date = .now) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: now)
    }
}

/// Collects a response in chunks, enforcing the allowlist (also after redirects), status 200 and a size
/// limit while receiving.
nonisolated final class LimitedCollector: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    // Delegate callbacks for one task arrive serially; the lock guards against the cancellation path.
    // `run` and the end of the transfer (completion or cancellation) may come in either order: whichever
    // comes second resumes the caller, exactly once.
    private let lock = NSLock()
    private var data = Data()
    private var continuation: CheckedContinuation<Data, Error>?
    private var result: Result<Data, Error>?
    private var failure: URLError?

    init(limit: Int) { self.limit = limit }

    func run(_ task: URLSessionTask) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let finished: Result<Data, Error>? = lock.withLock {
                if let result { return result }
                self.continuation = continuation
                return nil
            }
            if let finished { continuation.resume(with: finished) } else { task.resume() }
        }
    }

    /// Ends the transfer as cancelled (also before `run`, which then doesn't start it).
    func cancel() { finish(.failure(URLError(.cancelled))) }

    private func finish(_ outcome: Result<Data, Error>) {
        let continuation: CheckedContinuation<Data, Error>? = lock.withLock {
            guard result == nil else { return nil }  // ended before
            result = outcome
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(with: outcome)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        WallpaperClient.isAllowed(request.url) ? request : nil
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse
    ) async -> URLSession.ResponseDisposition {
        guard WallpaperClient.isAllowed(response.url), (response as? HTTPURLResponse)?.statusCode == 200 else {
            lock.withLock { failure = URLError(.badServerResponse) }
            return .cancel
        }
        guard response.expectedContentLength <= limit else {
            lock.withLock { failure = URLError(.dataLengthExceedsMaximum) }
            return .cancel
        }
        lock.withLock { data.reserveCapacity(max(0, Int(response.expectedContentLength))) }
        return .allow
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        let tooLarge = lock.withLock {
            data.append(chunk)
            if data.count > limit { failure = URLError(.dataLengthExceedsMaximum) }
            return data.count > limit
        }
        if tooLarge { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let outcome: Result<Data, Error> = lock.withLock {
            if let failure { return .failure(failure) }
            if let error { return .failure(error) }
            return .success(data)
        }
        finish(outcome)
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
            let copyright: String?
            let copyrightlink: String?
            let title: String?
        }
        /// Decodes each entry on its own, so one malformed image doesn't drop the whole feed.
        struct Lossy: Decodable {
            let value: Image?
            init(from decoder: Decoder) throws { value = try? Image(from: decoder) }
        }
        let images: [Lossy]
    }

    /// Bing publishes each image at local midnight of its market (e.g. 23:00 UTC the day before for de-DE,
    /// 08:00 UTC for en-US). Rounding the UTC start to the nearest day gives the market's calendar day.
    static func day(fullStartDate: String?, startDate: String) -> String? {
        guard let start = start(fullStartDate: fullStartDate, startDate: startDate) else { return nil }
        let day = Wallpaper.dayFormat.string(from: start.addingTimeInterval(12 * 60 * 60))
        return Wallpaper.isValidDay(day) ? day : nil
    }

    static func start(fullStartDate: String?, startDate: String) -> Date? {
        let full = fullStartDate.flatMap { $0.wholeMatch(of: /[0-9]{12}/) != nil ? $0 : nil }
        let fallback = startDate.wholeMatch(of: /[0-9]{8}/) != nil ? startDate + "0000" : nil
        return (full ?? fallback).flatMap(dateParser.date(from:))
    }

    private static let dateParser: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMddHHmm"
        return f
    }()

    /// Entries starting later than this are dropped: the next check is planned after the newest start, so
    /// one misdated entry would stop the automatic checks until then.
    static let maxFutureStart: TimeInterval = 36 * 60 * 60

    /// Returns the usable images (possibly none); malformed, duplicate or future entries are skipped.
    static func parse(_ data: Data, now: Date = .now) -> [Wallpaper] {
        guard let feed = try? JSONDecoder().decode(Feed.self, from: data) else { return [] }
        var seen = Set<String>()
        return feed.images.compactMap(\.value).compactMap { img -> Wallpaper? in
            let start = start(fullStartDate: img.fullstartdate, startDate: img.startdate)
            if let start, start > now.addingTimeInterval(maxFutureStart) {
                log.notice("Skipped a Bing entry dated in the future: \(start, privacy: .public)")
                return nil
            }
            // urlbase: "/th?id=OHR.TempleApollo_DE-DE5931597426"
            guard let day = day(fullStartDate: img.fullstartdate, startDate: img.startdate),
                let imageID = URLComponents(string: img.urlbase)?.queryItems?.first(where: { $0.name == "id" })?.value
            else { return nil }
            func image(_ suffix: String) -> URL {
                host.appending(path: "th").appending(queryItems: [.init(name: "id", value: imageID + suffix)])
            }
            let name = imageID.replacingOccurrences(of: "OHR.", with: "").prefix { $0 != "_" }
            let (caption, credit) = Wallpaper.splitCopyright(Wallpaper.cleanText(img.copyright ?? ""))
            // Australia, for one, has no titles, only this placeholder
            let title = Wallpaper.cleanText(img.title ?? "")
            let wallpaper = Wallpaper(
                source: .bing, id: "bing-\(imageID)", name: Wallpaper.slug(String(name)),
                title: title.isEmpty || title == "Info" ? caption : title, caption: caption, credit: credit,
                infoURL: WallpaperClient.webLink(img.copyrightlink), day: day,
                published: start,
                uhdURL: image("_UHD.jpg"), hdURL: image("_1920x1080.jpg"), thumbnailURL: image("_1280x768.jpg")
            )
            return wallpaper.isValid && seen.insert(wallpaper.id).inserted ? wallpaper : nil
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
        // One malformed entry (not an object, no string `item`) doesn't spoil the others
        struct Batch: Decodable { let items: [Lossy<Item>] }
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

    static func parse(_ data: Data, day: String) -> [Wallpaper] {
        guard let feed = try? JSONDecoder().decode(Feed.self, from: data) else { return [] }
        var seen = Set<String>()
        return feed.batchrsp.items.compactMap { entry -> Wallpaper? in
            // Each item is itself a JSON document encoded as a string.
            guard let item = entry.value, let ad = try? JSONDecoder().decode(Ad.self, from: Data(item.item.utf8)).ad,
                let uhd = URL(string: ad.landscapeImage.asset), WallpaperClient.isAllowed(uhd)
            else { return nil }
            let location = ad.iconHoverText?.components(separatedBy: .newlines).first ?? ""
            let spotlightID = ad.ctaUri.flatMap { URLComponents(string: $0)?.queryItems?.first { $0.name == "spotlightid" }?.value }
            let name = (spotlightID ?? ad.title ?? "image").replacingOccurrences(of: "DS_", with: "")
            let wallpaper = Wallpaper(
                source: .spotlight, id: "spotlight-\(ad.entityId ?? uhd.absoluteString)",
                name: Wallpaper.slug(name), title: Wallpaper.cleanText(ad.title ?? location), caption: Wallpaper.cleanText(location),
                credit: ad.copyright.map(Wallpaper.cleanText), infoURL: WallpaperClient.webLink(ad.ctaUri), day: day,
                uhdURL: uhd, hdURL: uhd, thumbnailURL: nil  // Spotlight only serves 4K
            )
            return wallpaper.isValid && seen.insert(wallpaper.id).inserted ? wallpaper : nil
        }
    }
}
