import Foundation
import Testing

@testable import Wallglobe

/// Answers the client's requests in the test process – nothing goes to the network.
nonisolated final class StubProtocol: URLProtocol, @unchecked Sendable {
    enum Reply {
        case ok(Data)
        case status(Int)
        /// Sends the data in chunks without announcing a length.
        case chunks([Data])
        case redirect(String)
        case failure(URLError)
        /// Never answers (until the request is cancelled).
        case hang
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [String: Reply] = [:]
    nonisolated(unsafe) private static var seen: [URLRequest] = []
    nonisolated(unsafe) private static var stops = 0

    /// Replies by URL; anything else gets a 404.
    static func reset(_ replies: [String: Reply]) {
        lock.withLock {
            self.replies = replies
            seen = []
            stops = 0
        }
    }
    static var requests: [URLRequest] { lock.withLock { seen } }
    /// How often a request was stopped (finished, failed or cancelled).
    static var stopped: Int { lock.withLock { stops } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let client else { return }
        let reply = Self.lock.withLock {
            Self.seen.append(request)
            return Self.replies[url.absoluteString] ?? .status(404)
        }
        func respond(_ status: Int, headers: [String: String] = [:]) {
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        switch reply {
        case .ok(let data):
            respond(200, headers: ["Content-Length": "\(data.count)"])
            client.urlProtocol(self, didLoad: data)
            client.urlProtocolDidFinishLoading(self)
        case .status(let status):
            respond(status)
            client.urlProtocolDidFinishLoading(self)
        case .chunks(let chunks):
            respond(200)
            for chunk in chunks { client.urlProtocol(self, didLoad: chunk) }
            client.urlProtocolDidFinishLoading(self)
        case .redirect(let target):
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target])!
            client.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: target)!), redirectResponse: response)
            client.urlProtocolDidFinishLoading(self)
        case .failure(let error):
            client.urlProtocol(self, didFailWithError: error)
        case .hang:
            break
        }
    }

    override func stopLoading() { Self.lock.withLock { Self.stops += 1 } }
}

@Suite(.serialized) struct ClientTests {
    /// A fixed clock: the feed's dates are never too old or too far ahead, and the day doesn't change at midnight.
    static let now = Date(timeIntervalSince1970: 1_796_904_000)  // 2026-12-10 12:00 UTC
    let client = WallpaperClient(protocolClasses: [StubProtocol.self], now: { ClientTests.now })
    let wallpaper = sample("Deer")

    func bingFeed(_ ids: [String]) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "images": ids.map { ["startdate": "20261209", "urlbase": "/th?id=OHR.\($0)", "copyright": "c (© d)", "title": "t"] }
        ])
    }

    func code(_ work: () async throws -> Any) async -> URLError.Code? {
        do {
            _ = try await work()
            return nil
        } catch { return (error as? URLError)?.code }
    }

    @Test func feedsAreFetchedAndParsed() async throws {
        let url = Bing.feedURL(market: "de-DE").absoluteString
        StubProtocol.reset([url: .ok(try bingFeed(["Deer_DE-DE1", "Fox_DE-DE2"]))])
        let images = try await client.fetch(.bing, market: "de-DE")
        #expect(images.map(\.name) == ["Deer", "Fox"])
        let request = try #require(StubProtocol.requests.first)
        #expect(request.allowsConstrainedNetworkAccess && request.allowsExpensiveNetworkAccess, "the small feed may use any network")

        // A feed without a usable image is a failure, so the stored history is kept
        StubProtocol.reset([url: .ok(Data(#"{"images":[]}"#.utf8))])
        #expect(await code { try await client.fetch(.bing, market: "de-DE") } == .cannotParseResponse)
    }

    @Test func spotlightImagesGetTodaysDay() async throws {
        let ad = #"{"ad":{"landscapeImage":{"asset":"https://res.public.onecdn.static.microsoft/x_3840x2160.jpg"},"entityId":"1"}}"#
        let feed = try JSONSerialization.data(withJSONObject: ["batchrsp": ["items": [["item": ad]]]])
        StubProtocol.reset([Spotlight.feedURL(market: "en-US").absoluteString: .ok(feed)])
        let images = try await client.fetch(.spotlight, market: "en-US", automatic: true)
        #expect(images.map(\.day) == [WallpaperClient.today(Self.now)], "Spotlight's feed has no dates")
    }

    @Test func badAnswersAreRejected() async throws {
        let url = wallpaper.hdURL.absoluteString
        StubProtocol.reset([url: .status(500)])
        #expect(await code { try await client.getImage(wallpaper.hdURL) } == .badServerResponse)
        StubProtocol.reset([url: .ok(Data("<html>not an image</html>".utf8))])
        #expect(await code { try await client.getImage(wallpaper.hdURL) } == .cannotDecodeContentData)
        StubProtocol.reset([url: .failure(URLError(.notConnectedToInternet))])
        #expect(await code { try await client.getImage(wallpaper.hdURL) } == .notConnectedToInternet)
    }

    @Test func otherHostsAreNeverAskedNotEvenByRedirect() async throws {
        StubProtocol.reset([:])
        #expect(await code { try await client.get(URL(string: "https://example.com/x.jpg")!, limit: 10) } != nil)
        #expect(StubProtocol.requests.isEmpty, "refused before any request")

        let url = wallpaper.hdURL.absoluteString
        StubProtocol.reset([url: .redirect("https://example.com/x.jpg"), "https://example.com/x.jpg": .ok(try testJPEG())])
        #expect(await code { try await client.getImage(wallpaper.hdURL) } != nil)
        #expect(!StubProtocol.requests.contains { $0.url?.host() == "example.com" })
    }

    @Test func responsesAboveTheLimitAreCutOff() async throws {
        let url = wallpaper.hdURL
        StubProtocol.reset([url.absoluteString: .ok(Data(count: 100))])
        #expect(await code { try await client.get(url, limit: 50) } == .dataLengthExceedsMaximum, "announced too large")
        StubProtocol.reset([url.absoluteString: .chunks([Data(count: 40), Data(count: 40), Data(count: 40)])])
        #expect(await code { try await client.get(url, limit: 50) } == .dataLengthExceedsMaximum, "grew too large")
        StubProtocol.reset([url.absoluteString: .chunks([Data(count: 40), Data(count: 10)])])
        #expect(try await client.get(url, limit: 50).count == 50)
    }

    @Test func onlyAMissingUHDImageFallsBackToHD() async throws {
        let image = try testJPEG()
        StubProtocol.reset([wallpaper.uhdURL.absoluteString: .status(404), wallpaper.hdURL.absoluteString: .ok(image)])
        let (data, uhd) = try await client.download(wallpaper, uhd: true, automatic: true)
        #expect(data == image && !uhd)
        #expect(
            StubProtocol.requests.allSatisfy { !$0.allowsConstrainedNetworkAccess && !$0.allowsExpensiveNetworkAccess },
            "background downloads stay off Low Data Mode and expensive networks")

        // A network problem is not a missing image: no HD instead
        StubProtocol.reset([wallpaper.uhdURL.absoluteString: .failure(URLError(.timedOut)), wallpaper.hdURL.absoluteString: .ok(image)])
        #expect(await code { try await client.download(wallpaper, uhd: true) } == .timedOut)
        StubProtocol.reset([wallpaper.hdURL.absoluteString: .ok(image)])
        #expect(try await client.download(wallpaper, uhd: false).uhd == false)
    }

    @Test @MainActor func aCachedHDFallbackIsNotDownloadedAgain() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let image = try testJPEG()
        let store = sandbox.store(client: client)
        StubProtocol.reset([wallpaper.uhdURL.absoluteString: .status(404), wallpaper.hdURL.absoluteString: .ok(image)])
        let first = try #require(await store.ensureDownloaded(wallpaper))
        #expect(await store.ensureDownloaded(wallpaper) == first)
        #expect(StubProtocol.requests.compactMap(\.url) == [wallpaper.uhdURL, wallpaper.hdURL, wallpaper.uhdURL])
        StubProtocol.reset([wallpaper.uhdURL.absoluteString: .ok(image)])
        #expect(await store.ensureDownloaded(wallpaper) == first, "a smaller image from the UHD endpoint is still a fallback")
        StubProtocol.reset([wallpaper.uhdURL.absoluteString: .ok(try testJPEG(width: 3840, height: 2160))])
        #expect(await store.ensureDownloaded(wallpaper)?.lastPathComponent == wallpaper.fileName(uhd: true))
    }

    @Test(arguments: [true, false])
    @MainActor func aLegacyHDResponseInTheUHDSlotUpgradesWithoutReplacingTheOldFile(legacyIdentity: Bool) async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let old = sandbox.file(wallpaper)
        let data = try testJPEG(width: 1920, height: 1080)
        let store = sandbox.store(client: client)
        try #require(try await store.writeOwned(old) { try await Desktop.writePartial(data, for: old) })
        if legacyIdentity {
            let legacy = try #require(Desktop.identities(old)?.legacy)
            try await store.ownedFiles.update { $0[Desktop.canonicalPath(old)] = legacy }
        }
        StubProtocol.reset([wallpaper.uhdURL.absoluteString: .ok(try testJPEG(width: 3840, height: 2160))])
        let upgrade = try #require(await store.ensureDownloaded(wallpaper))
        #expect(upgrade != old && Desktop.isOwnFileName(upgrade.lastPathComponent))
        #expect(try Data(contentsOf: old) == data)
        #expect(await store.cachedSize(of: wallpaper)?.isUHD == true)
        #expect(await store.ensureDownloaded(wallpaper) == upgrade)
        #expect(StubProtocol.requests.count == 1)
    }

    @Test func aCancelledRequestEnds() async throws {
        StubProtocol.reset([wallpaper.hdURL.absoluteString: .hang])
        let request = Task { try await client.getImage(wallpaper.hdURL) }
        try #require(await eventually { !StubProtocol.requests.isEmpty })
        request.cancel()
        #expect(await code { try await request.value } == .cancelled)
        #expect(await eventually { StubProtocol.stopped == 1 }, "the transfer itself is cancelled")
    }
}
