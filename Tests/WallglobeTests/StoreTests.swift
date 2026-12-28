import AppKit
import Foundation
import ServiceManagement
import Testing

@testable import Wallglobe

// The store end to end: setting wallpapers, the daily image, refreshes, system events, rotation, folders,
// dimming and Shortcuts – against a scripted network (`ScriptedService`), made-up screens (`FakeDesktop`),
// system events of the test's own (`TestSystem`) and temporary folders and settings (`TestSandbox`).

/// A network whose feeds, failures and timing the test decides.
nonisolated final class ScriptedService: WallpaperService, @unchecked Sendable {
    private let lock = NSLock()
    private var feeds: [String: [Wallpaper]] = [:]
    private var failure: Error?
    private var downloadFailures: [String: Error] = [:]
    private var data: Data
    private var counts = (fetches: 0, downloads: [String](), automatic: false)
    /// Holds fetches until opened.
    let fetchGate: Gate?
    /// Holds background downloads (not the user's) until opened. Set only while nothing is being downloaded.
    var backgroundGate: Gate?

    init(feed: [Wallpaper] = [], image: Data = Data("image".utf8), fetchGate: Gate? = nil, backgroundGate: Gate? = nil) {
        feeds["*"] = feed
        data = image
        self.fetchGate = fetchGate
        self.backgroundGate = backgroundGate
    }

    var feed: [Wallpaper] {
        get { lock.withLock { feeds["*"] ?? [] } }
        set { lock.withLock { feeds["*"] = newValue } }
    }
    func setFeed(_ feed: [Wallpaper], market: String) { lock.withLock { feeds[market] = feed } }
    var fetchError: Error? {
        get { lock.withLock { failure } }
        set { lock.withLock { failure = newValue } }
    }
    func failDownload(of wallpaper: Wallpaper, with error: Error?) { lock.withLock { downloadFailures[wallpaper.id] = error } }
    var image: Data {
        get { lock.withLock { data } }
        set { lock.withLock { data = newValue } }
    }
    var fetches: Int { lock.withLock { counts.fetches } }
    var lastFetchWasAutomatic: Bool { lock.withLock { counts.automatic } }
    /// The ids of the images downloaded, in order.
    var downloads: [String] { lock.withLock { counts.downloads } }

    func fetch(_ source: Source, market: String, automatic: Bool) async throws -> [Wallpaper] {
        // Decided when the request starts, like a network that is away at that moment
        let outcome: Result<[Wallpaper], Error> = lock.withLock {
            counts.fetches += 1
            counts.automatic = automatic
            if let failure { return .failure(failure) }
            return .success(feeds[market] ?? feeds["*"] ?? [])
        }
        await fetchGate?.wait()
        return try outcome.get()
    }

    func download(_ wallpaper: Wallpaper, uhd: Bool, automatic: Bool, allowHDFallback: Bool) async throws -> (data: Data, uhd: Bool) {
        lock.withLock { counts.downloads.append(wallpaper.id) }
        if automatic { await backgroundGate?.wait() }
        return try lock.withLock {
            if let error = downloadFailures[wallpaper.id] { throw error }
            return (data, uhd)
        }
    }

    func getImage(_ url: URL, automatic: Bool) async throws -> Data { image }
}

nonisolated func spotlightSample(_ name: String, day: String) -> Wallpaper {
    let url = URL(string: "https://res.public.onecdn.static.microsoft/creativeservice/\(name)_3840x2160.jpg")!
    return Wallpaper(
        source: .spotlight, id: "spotlight-\(name)", name: name, title: name, caption: "", credit: nil, infoURL: nil, day: day,
        uhdURL: url, hdURL: url, thumbnailURL: nil)
}

/// A Bing image with a small preview and its publication time.
nonisolated func bingSample(_ name: String, day: String = "2026-12-09", published: Date? = nil) -> Wallpaper {
    let base = sample(name, day: day)
    return Wallpaper(
        source: .bing, id: base.id, name: name, title: name, caption: "", credit: nil, infoURL: nil, day: day, published: published,
        uhdURL: base.uhdURL, hdURL: base.hdURL, thumbnailURL: URL(string: "https://www.bing.com/th?id=OHR.\(name)_1280x768.jpg")!)
}

extension TestSandbox {
    /// Where the store keeps an image (the UHD file).
    func file(_ wallpaper: Wallpaper) -> URL { folder.appending(path: wallpaper.fileName(uhd: true)) }

    /// An image put into the folder as if downloaded earlier (a complete JPEG, not recorded as Wallglobe's).
    func download(_ wallpaper: Wallpaper) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try testJPEG().write(to: file(wallpaper))
    }
}

@Suite @MainActor struct ApplyTests {
    @Test func aQueuedMenuPickCannotOvertakeANewerDailyShortcut() async throws {
        let sandbox = TestSandbox(defaults: ["market": "de-DE"])
        defer { sandbox.remove() }
        let old = sample("old"), today = sample("today", day: "2026-12-10")
        sandbox.library.saveHistory([old], source: .bing, market: "de-DE")
        let store = sandbox.store(feed: [today])
        await store.waitForLibrary()
        try #require(store.current?.id == old.id)
        store.applyCurrent()
        #expect(await store.applyNewest())
        #expect(await eventually { !store.isApplying })
        #expect(store.applied?.id == today.id && sandbox.desktop.changes == 1)
    }

    @Test func aLateShareCannotReplaceTheNewerSelection() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let a = sample("a"), b = sample("b", day: "2026-12-08")
        try sandbox.download(b)
        let service = ControlledService(feed: [a, b])
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        let pending = Task { await store.fileToShare(a) }
        try #require(await eventually { service.started == 1 })
        store.select(offset: 1)
        var shared = await store.fileToShare(b)
        #expect(shared?.url == sandbox.file(b))
        pending.cancel()  // as the gallery does on paging
        store.select(offset: -1)
        service.release(1)
        #expect(await pending.value == nil, "browsing back does not revive an older request")
        #expect(!store.images.isIdle, "safe from the cleanup while it is shared")
        shared = nil
        #expect(await eventually { store.images.isIdle })
    }

    @Test func offlineStatusUsesTheActualFileAndDoesNotDownload() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let a = sample("status")
        let service = ScriptedService(feed: [a])
        let store = sandbox.store(client: service)
        #expect(store.lastSuccessfulCheck == nil)
        await store.refreshAndWait(force: true)
        let checked = try #require(store.lastSuccessfulCheck)
        #expect(await store.cachedSize(of: a) == nil)
        try FileManager.default.createDirectory(at: sandbox.folder, withIntermediateDirectories: true)
        try sandbox.download(a)
        #expect(await store.cachedSize(of: a)?.label == "32 × 32", "the UHD filename alone does not establish the resolution")
        try testJPEG(width: 1920, height: 1080).write(to: sandbox.folder.appending(path: a.fileName(uhd: false)))
        #expect(await store.cachedSize(of: a)?.label == "HD")
        try testJPEG(width: 3840, height: 2160).write(to: sandbox.file(a))
        #expect(await store.cachedSize(of: a)?.label == "4K")
        #expect(await store.ensureDownloaded(a, anySize: true) == sandbox.file(a))
        service.fetchError = URLError(.timedOut)
        await store.refreshAndWait(force: true)
        #expect(service.downloads.isEmpty && store.lastSuccessfulCheck == checked)
    }

    @Test func theImageGoesOnEveryScreenAndIsRemembered() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        sandbox.desktop.setScreens(["Studio Display", "LG UltraFine"])
        let a = sample("a", day: "2026-12-10"), b = sample("b")
        let store = sandbox.store(feed: [a, b])
        #expect(await store.applyNewest(), "fetches first when there are no images yet")

        let name = a.fileName(uhd: true)
        #expect(sandbox.desktop.shown == [name, name])
        #expect(store.applied?.id == a.id && store.isOnDesktop(a) && store.isShown(a) && !store.isShown(b))
        #expect(store.prefs.string(.appliedPath) == sandbox.file(a).path)
        #expect(store.prefs.screenFiles.isEmpty, "one image everywhere needs no entry per display")
        #expect(store.prefs.strings(.appliedFiles) == [sandbox.file(a).path])
        #expect(store.prefs.date(.lastRotation) != nil, "a picked image stays for a full rotation interval")
        #expect(store.errorMessage == nil && !store.busy)
    }

    @Test func eachDisplayGetsItsOwnDayAndIdenticalMonitorsAreToldApart() async throws {
        let sandbox = TestSandbox(defaults: ["perDisplay": true])
        defer { sandbox.remove() }
        sandbox.desktop.setScreens(["Studio Display", "Studio Display", "LG UltraFine"])
        let new = sample("new", day: "2026-12-10"), old = sample("old")
        let store = sandbox.store(feed: [new, old])
        #expect(store.displays.map(\.name) == ["Studio Display (main display)", "Studio Display 2", "LG UltraFine"])
        #expect(store.hasMultipleDisplays)

        #expect(await store.applyNewest())
        #expect(sandbox.desktop.shown == [new, old, new].map { $0.fileName(uhd: true) })
        #expect(store.isShown(old) && !store.isOnDesktop(new) && store.applied?.id == new.id)
        #expect(store.prefs.screenFiles.count == 3, "remembered per display, for new Spaces")
    }

    @Test func aScreenThatFailsDoesNotUndoTheOthers() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        sandbox.desktop.setScreens(["Main", "Side"])
        sandbox.desktop.failing = ["display-1"]
        let a = sample("a")
        let store = sandbox.store(feed: [a])
        #expect(await store.applyNewest(), "the main display decides")
        #expect(sandbox.desktop.shown == [a.fileName(uhd: true), nil])
        #expect(store.errorMessage?.hasPrefix("Set wallpaper") == true)
        #expect(store.prefs.screenFiles == ["display-0": sandbox.file(a).path], "only what really changed")

        // The main display fails: not applied, nothing remembered as on screen
        let other = TestSandbox()
        defer { other.remove() }
        other.desktop.failing = ["display-0"]
        let failing = other.store(feed: [a])
        #expect(await !failing.applyNewest())
        #expect(failing.applied == nil)
    }

    @Test func oneDisplayCanGetTheImageWhileItIsConnected() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        sandbox.desktop.setScreens(["Main", "Side"])
        let a = sample("a")
        let store = sandbox.store(feed: [a])
        await store.refreshAndWait(force: true)
        let side = try #require(store.displays.last)

        store.applyCurrent(onDisplay: side)
        #expect(await eventually { sandbox.desktop.shown == [nil, a.fileName(uhd: true)] })
        #expect(store.prefs.screenFiles == ["display-1": sandbox.file(a).path])
        #expect(store.applied == nil, "the main display doesn't show it")

        // Unplugged while the menu was open: nothing happens
        sandbox.desktop.setScreens(["Main"])
        let changes = sandbox.desktop.changes
        store.applyCurrent(onDisplay: side)
        #expect(store.displays.count == 1 && sandbox.desktop.changes == changes)
    }

    @Test(arguments: [true, false])
    func onlyOverlappingDisplayPicksSupersedeEachOther(sameDisplay: Bool) async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        sandbox.desktop.setScreens(["Main", "Side"])
        let a = sample("a"), b = sample("b", day: "2026-12-08")
        let service = ControlledService(feed: [a, b])
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        store.applyCurrent(onDisplay: store.displays[0])
        try #require(await eventually { service.started == 1 })
        store.select(offset: 1)
        store.applyCurrent(onDisplay: store.displays[sameDisplay ? 0 : 1])
        try #require(await eventually { service.started == 2 })
        service.release(2)
        try #require(await eventually { sandbox.desktop.changes == 1 })
        service.release(1)
        try #require(await eventually { !store.isApplying })
        let expected: [String?] = sameDisplay ? [b.fileName(uhd: true), nil] : [a.fileName(uhd: true), b.fileName(uhd: true)]
        #expect(sandbox.desktop.shown == expected)
    }

    @Test func theUsersChoiceWinsOverASlowImageOfTheDay() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        let gate = Gate()
        defer { gate.open() }
        let new = sample("new", day: "2026-12-10"), mine = sample("mine")
        let service = ScriptedService(feed: [new, mine], backgroundGate: gate)
        let store = sandbox.store(client: service)
        // The daily image hangs in its download
        let refresh = Task { await store.refreshAndWait(force: true) }
        try #require(await eventually { service.downloads == [new.id] })

        store.select(offset: 1)
        store.applyCurrent()
        #expect(await eventually { sandbox.desktop.shown == [mine.fileName(uhd: true)] })
        gate.open()
        await refresh.value
        #expect(sandbox.desktop.shown == [mine.fileName(uhd: true)] && sandbox.desktop.changes == 1)
        #expect(Array(store.prefs.handledImages.values) == [new.id], "not applied later either")
        #expect(store.applied?.id == mine.id)
    }

    @Test func aDailyRetryDoesNotOvertakeAUserDownload() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        let today = sample("today"), mine = sample("mine", day: "2026-12-08")
        let service = ControlledService(feed: [today, mine])
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        service.fail(1)
        await store.refreshAndWait(force: true)
        store.select(offset: 1)
        store.applyCurrent()
        try #require(await eventually { service.started == 2 })
        service.release(3)
        store.prefs.set(Date.now.addingTimeInterval(-660), .lastAttempt)
        await store.refreshAndWait(automatic: true)
        service.release(2)
        try #require(await eventually { !store.isApplying })
        #expect(service.started == 2 && store.applied?.id == mine.id && Array(store.prefs.handledImages.values) == [today.id])
    }

    @Test func aFailedSingleDisplayChoiceDoesNotConsumeTheDailyImage() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        sandbox.desktop.setScreens(["Main", "Other"])
        let today = sample("today"), mine = sample("mine", day: "2026-12-08")
        let gate = Gate()
        defer { gate.open() }
        let service = ScriptedService(feed: [today, mine], backgroundGate: gate)
        service.failDownload(of: mine, with: URLError(.notConnectedToInternet))
        let store = sandbox.store(client: service)
        let refresh = Task { await store.refreshAndWait(force: true) }
        try #require(await eventually { gate.isWaiting })
        store.select(offset: 1)
        store.applyCurrent(onDisplay: store.displays[1])
        try #require(await eventually { store.errorMessage != nil })
        gate.open()
        await refresh.value
        try #require(await eventually { !store.isApplying }, "the failed manual pick has finished its fallback lookup")
        #expect(store.prefs.handledImages.isEmpty)
        store.prefs.set(Date.now.addingTimeInterval(-660), .lastAttempt)
        await store.refreshAndWait(automatic: true)
        #expect(store.applied?.id == today.id && service.fetches == 1)
    }

    @Test func aSwitchedRegionDropsTheOldRegionsImage() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true, "market": "de-DE"])
        defer { sandbox.remove() }
        let gate = Gate()
        defer { gate.open() }
        let german = sample("german"), american = sample("american")
        let service = ScriptedService(backgroundGate: gate)
        service.setFeed([german], market: "de-DE")
        service.setFeed([american], market: "en-US")
        let store = sandbox.store(client: service)
        store.refresh(force: true)
        try #require(await eventually { service.downloads == [german.id] })

        store.market = "en-US"
        try #require(await eventually { service.downloads.count == 2 })
        gate.open()
        await store.refreshAndWait()
        #expect(await eventually { !store.busy })
        #expect(sandbox.desktop.shown == [american.fileName(uhd: true)] && sandbox.desktop.changes == 1)
        #expect(store.history.map(\.id) == [american.id] && Array(store.prefs.handledImages.values) == [american.id])
    }
}

@Suite @MainActor struct RefreshTests {
    @Test func aQueuedAutomaticCheckThatIsNoLongerDueStillFinishesTheRotation() async throws {
        let sandbox = TestSandbox(defaults: ["rotation": 60])
        defer { sandbox.remove() }
        let image = sample("rotate")
        try sandbox.download(image)
        let service = ScriptedService(feed: [image])
        let store = sandbox.store(client: service)
        await store.waitForLibrary()
        store.refresh(automatic: true)
        await store.refreshAndWait(automatic: true)
        #expect(await eventually { store.applied?.id == image.id })
        #expect(service.fetches == 1)
    }

    @Test func requestsDuringARefreshAreMergedIntoOneMore() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let gate = Gate()
        defer { gate.open() }
        let service = ScriptedService(feed: [sample("a")], fetchGate: gate)
        let store = sandbox.store(client: service)
        store.refresh(force: true)
        try #require(await eventually { service.fetches == 1 && store.refreshing })
        store.refresh(force: true)
        store.refresh(force: true)
        gate.open()
        await store.refreshAndWait()
        #expect(service.fetches == 2 && !store.refreshing && store.history.count == 1)
    }

    @Test func noNetworkIsNotAnAttemptAndStaysQuietInTheBackground() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let service = ScriptedService(feed: [sample("a")])
        service.fetchError = URLError(.notConnectedToInternet)
        let store = sandbox.store(client: service)
        store.prefs.set(Date.now.addingTimeInterval(-2 * 60 * 60), .lastAttempt)
        let earlier = try #require(store.prefs.date(.lastAttempt))

        await store.refreshAndWait(force: true, automatic: true)
        #expect(store.errorMessage == nil, "no message for a background check")
        #expect(store.prefs.date(.lastAttempt) == earlier, "doesn't count as an attempt: the next event may retry")
        store.prefs.remove(.lastAttempt)
        await store.refreshAndWait(force: true, automatic: true)
        #expect(store.prefs.date(.lastAttempt) == nil)

        // The user asked: they get to know
        await store.refreshAndWait(force: true)
        #expect(store.errorMessage?.hasPrefix("Refresh") == true)
        service.fetchError = nil
        await store.refreshAndWait(force: true)
        #expect(store.errorMessage == nil && store.history.count == 1)
    }

    @Test func aFailedRequestPausesBackgroundChecksForTenMinutes() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let service = ScriptedService(feed: [sample("a")])
        service.fetchError = URLError(.badServerResponse)
        let store = sandbox.store(client: service)
        await store.refreshAndWait(automatic: true)
        #expect(service.fetches == 1 && store.errorMessage?.hasPrefix("Refresh") == true, "not a network problem: shown")

        service.fetchError = nil
        await store.refreshAndWait(automatic: true)
        #expect(service.fetches == 1, "no second request right away")
        store.prefs.set(Date.now.addingTimeInterval(-11 * 60), .lastAttempt)
        await store.refreshAndWait(automatic: true)
        #expect(service.fetches == 2 && store.history.count == 1 && store.errorMessage == nil)
    }

    @Test func aFailedCheckPausesTheAutomaticOnesNotTheUsers() async {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let service = ScriptedService(feed: [sample("a")])
        let store = sandbox.store(client: service)
        service.fetchError = URLError(.badServerResponse)
        await store.refreshAndWait(automatic: true)
        await store.refreshAndWait(automatic: true)
        #expect(service.fetches == 1)
        store.prefs.set(Date.now.addingTimeInterval(-11 * 60), .lastAttempt)
        await store.refreshAndWait(automatic: true)
        #expect(service.fetches == 2)
        service.fetchError = nil
        await store.refreshAndWait(force: true)
        #expect(service.fetches == 3 && store.current?.name == "a")
    }

    @Test func anImageThatCouldNotBeSetIsRetriedBeforeTheNextPublication() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        let a = bingSample("a", published: Date.now.addingTimeInterval(-60 * 60))
        let service = ScriptedService(feed: [a])
        service.failDownload(of: a, with: URLError(.timedOut))
        let store = sandbox.store(client: service)
        await store.refreshAndWait(automatic: true)
        #expect(store.history.count == 1 && sandbox.desktop.shown == [nil])
        #expect(store.errorMessage == nil, "a background download stays quiet when the network is away")
        #expect(Plan.nextPublication(in: store.history, source: store.source, now: .now) == a.published?.addingTimeInterval(24 * 60 * 60))

        // Due again once the 10-minute pause is over, although the next image is a day away
        service.failDownload(of: a, with: nil)
        store.prefs.set(Date.now.addingTimeInterval(-11 * 60), .lastAttempt)
        await store.refreshAndWait(automatic: true)
        #expect(service.fetches == 1 && sandbox.desktop.shown == [a.fileName(uhd: true)])
        #expect(Array(store.prefs.handledImages.values) == [a.id])

        // Set: nothing is due until the next publication
        store.prefs.set(Date.now.addingTimeInterval(-11 * 60), .lastAttempt)
        await store.refreshAndWait(automatic: true)
        #expect(service.fetches == 1)
    }

    @Test func aManualPickAfterAFailedDailyDownloadLastsUntilTheNextPublication() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        let today = sample("today"), older = sample("older", day: "2026-12-08"), next = sample("next", day: "2026-12-10")
        let service = ScriptedService(feed: [today, older])
        service.failDownload(of: today, with: URLError(.notConnectedToInternet))
        let store = sandbox.store(client: service)
        await store.refreshAndWait(automatic: true)
        store.select(offset: 1)
        store.applyCurrent()
        try #require(await eventually { store.applied?.id == older.id })
        service.failDownload(of: today, with: nil)
        await store.refreshAndWait(force: true)
        #expect(store.applied?.id == older.id)
        service.feed = [next, today]
        await store.refreshAndWait(force: true)
        #expect(store.applied?.id == next.id)
    }

    @Test func spotlightRetriesTheSameImageWithoutChangingTodaysFeed() async throws {
        let sandbox = TestSandbox(defaults: ["source": "spotlight", "autoChange": true])
        defer { sandbox.remove() }
        let a = spotlightSample("a", day: "2026-12-08"), b = spotlightSample("b", day: "2026-12-08")
        let service = ScriptedService(feed: [a])
        service.failDownload(of: a, with: URLError(.notConnectedToInternet))
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true, automatic: true)
        let checked = store.prefs.checked(store.source, store.market)
        service.feed = [b]
        service.failDownload(of: a, with: nil)
        store.prefs.set(Date.now.addingTimeInterval(-660), .lastAttempt)
        await store.refreshAndWait(automatic: true)
        #expect(service.fetches == 1 && store.prefs.checked(store.source, store.market) == checked)
        #expect(service.downloads == [a.id, a.id] && store.applied?.id == a.id)
    }

    @Test(arguments: [true, false])
    func startupDoesNotReapplyAnOlderHistoryAfterAFailedSave(legacy: Bool) async throws {
        let sandbox = TestSandbox(defaults: ["source": "spotlight", "market": "de-DE", "autoChange": true])
        defer { sandbox.remove() }
        let old = spotlightSample("old", day: "2026-12-08"), new = spotlightSample("new", day: "2026-12-09")
        let first = sandbox.store(feed: [new])
        await first.refreshAndWait(force: true)
        try #require(first.applied?.id == new.id)
        first.stop()
        if legacy { first.prefs.remove(.checkedImages) }
        // Only the earlier history survived on disk. The last successful check is still current.
        sandbox.library.saveHistory([old], source: .spotlight, market: "de-DE")
        let service = ScriptedService()
        service.fetchError = URLError(.notConnectedToInternet)
        let store = sandbox.store(client: service)
        store.prefs.set(Date.now.addingTimeInterval(-660), .lastAttempt)
        await store.refreshAndWait(automatic: true)
        #expect(service.fetches == 1)
        #expect(service.downloads.isEmpty)
        #expect(sandbox.desktop.shown == [new.fileName(uhd: true)])
    }

    @Test func anUpcomingBingImageCannotDisplaceTodaysImage() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        let current = bingSample("today", published: Date.now.addingTimeInterval(-3600))
        let future = bingSample("tomorrow", day: "2026-12-10", published: Date.now.addingTimeInterval(30 * 3600))
        let store = sandbox.store(feed: [future, current])
        await store.refreshAndWait(force: true)
        #expect(store.applied?.id == current.id)
        #expect(Plan.nextPublication(in: store.history, source: store.source, now: .now) == current.published?.addingTimeInterval(86_400))
        #expect(await store.applyNewest())
        #expect(store.applied?.id == current.id)
        #expect(await store.pool(.recent).map(\.id) == [current.id])
        #expect(!store.randomPool(downloaded: [future]).contains(future))
    }

    @Test func anImplicitMarketDoesNotInheritAnotherMarketsCheck() {
        let previous = WallpaperClient.defaultMarket == "de-DE" ? "en-US" : "de-DE"
        let time = Date.now.timeIntervalSince1970
        let sandbox = TestSandbox(defaults: ["feedChecks": [Library.historyName(.bing, previous): time]])
        defer { sandbox.remove() }
        let store = sandbox.store()
        #expect(store.lastSuccessfulCheck == nil)
    }

    @Test func enablingAutomaticChangesCannotOverrideALaterSuccessfulChoice() async throws {
        let sandbox = TestSandbox(defaults: ["market": "de-DE"])
        defer { sandbox.remove() }
        let images = [sample("today"), sample("mine", day: "2026-12-08")]
        sandbox.library.saveHistory(images, source: .bing, market: "de-DE")
        let gate = Gate()
        defer { gate.open() }
        let store = sandbox.store(client: ScriptedService(feed: images, fetchGate: gate))
        store.autoChange = true
        try #require(await eventually { gate.isWaiting })
        store.select(offset: 1)
        store.applyCurrent()
        try #require(await eventually { store.applied?.name == "mine" })
        gate.open()
        await store.refreshAndWait()
        #expect(store.applied?.name == "mine" && sandbox.desktop.changes == 1)
    }

    /// Online, or only after the network is back: what the new feed has already isn't set, its next image is.
    @Test(arguments: [false, true])
    func switchingTheRegionLeavesTheDesktopAloneUntilTheNextImage(offline: Bool) async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true, "market": "de-DE"])
        defer { sandbox.remove() }
        let german = sample("german"), american = sample("american"), next = sample("next", day: "2026-12-10")
        let service = ScriptedService(feed: [german])
        service.setFeed([american], market: "en-US")
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        try #require(sandbox.desktop.shown == [german.fileName(uhd: true)])
        let intent = store.prefs.desktopIntent

        if offline { service.fetchError = URLError(.notConnectedToInternet) }
        store.market = "en-US"
        await store.refreshAndWait()
        service.fetchError = nil
        await store.refreshAndWait(force: true)
        #expect(store.current?.id == american.id, "the gallery shows the new region")
        #expect(sandbox.desktop.shown == [german.fileName(uhd: true)] && store.prefs.desktopIntent == intent)
        #expect(service.downloads == [german.id])

        service.setFeed([next, american], market: "en-US")
        await store.refreshAndWait(force: true)
        #expect(sandbox.desktop.shown == [next.fileName(uhd: true)])
    }

    /// Today's image couldn't be loaded yet; a look at another region doesn't change that it is to be set.
    @Test func comingBackToAFeedStillSetsItsOutstandingImage() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true, "market": "de-DE"])
        defer { sandbox.remove() }
        let old = sample("old"), today = sample("today", day: "2026-12-10")
        let service = ScriptedService(feed: [old])
        service.setFeed([sample("american")], market: "en-US")
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        service.feed = [today, old]
        service.failDownload(of: today, with: URLError(.timedOut))
        await store.refreshAndWait(force: true)
        try #require(sandbox.desktop.shown == [old.fileName(uhd: true)])
        store.market = "en-US"
        await store.refreshAndWait()
        #expect(sandbox.desktop.shown == [old.fileName(uhd: true)])
        service.failDownload(of: today, with: nil)
        store.market = "de-DE"
        await store.refreshAndWait()
        #expect(sandbox.desktop.shown == [today.fileName(uhd: true)])
    }

    /// Published, but not fetched yet when another region is looked at.
    @Test func comingBackToAFeedSetsAnImagePublishedMeanwhile() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true, "market": "de-DE"])
        defer { sandbox.remove() }
        let old = sample("old"), today = sample("today", day: "2026-12-10")
        let service = ScriptedService(feed: [old])
        service.setFeed([sample("american")], market: "en-US")
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        service.feed = [today, old]
        store.market = "en-US"
        await store.refreshAndWait()
        store.market = "de-DE"
        await store.refreshAndWait()
        #expect(sandbox.desktop.shown == [today.fileName(uhd: true)])
    }

    @Test func theHandledImageOfAnEarlierVersionIsTakenOver() async throws {
        let a = sample("a")
        let sandbox = TestSandbox(defaults: ["autoChange": true, "market": "de-DE", "autoAppliedID": a.id])
        defer { sandbox.remove() }
        let store = sandbox.store(feed: [a])
        await store.refreshAndWait(force: true)
        #expect(sandbox.desktop.changes == 0 && store.prefs.handledImages == ["bing-de-DE.json": a.id])
        #expect(store.prefs.string(.autoAppliedID) == nil)
    }

    /// Going to sleep cancels an automatic check; it isn't an attempt to wait ten minutes after.
    @Test func aCheckCancelledBySleepIsMadeUpForOnWaking() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        let gate = Gate(), a = sample("a")
        defer { gate.open() }
        let service = ScriptedService(feed: [a], backgroundGate: gate)
        let store = sandbox.store(client: service)
        store.startWork()
        try #require(await eventually { service.downloads == [a.id] })
        sandbox.system.post(NSWorkspace.screensDidSleepNotification)
        gate.open()
        try #require(await eventually { !store.busy })
        #expect(sandbox.desktop.changes == 0 && store.prefs.date(.lastAttempt) == nil)
        sandbox.system.post(NSWorkspace.screensDidWakeNotification)
        #expect(await eventually { sandbox.desktop.shown == [a.fileName(uhd: true)] })
    }

    /// Switched on while offline: caught up on by the next automatic check.
    @Test func theNewestImageIsStillSetIfItCouldntBeWhenSwitchedOn() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": false])
        defer { sandbox.remove() }
        let a = sample("a")
        let service = ScriptedService(feed: [a])
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        store.prefs.handledImages = ["bing-\(store.market).json": a.id]
        service.failDownload(of: a, with: URLError(.notConnectedToInternet))
        store.autoChange = true
        await store.refreshAndWait()
        try #require(sandbox.desktop.changes == 0)
        service.failDownload(of: a, with: nil)
        store.prefs.remove(.lastAttempt)
        await store.refreshAndWait(automatic: true)
        #expect(sandbox.desktop.shown == [a.fileName(uhd: true)])
    }

    @Test func switchingTheFeedLeavesAnArchivePick() async throws {
        let sandbox = TestSandbox(defaults: ["market": "de-DE"])
        defer { sandbox.remove() }
        let other = sample("other", source: .spotlight), american = sample("american")
        let service = ScriptedService(feed: [sample("german")])
        service.setFeed([american], market: "en-US")
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        store.focus(other)
        try #require(store.outside != nil)
        await store.refreshAndWait(force: true)
        #expect(store.current?.id == other.id, "a check alone leaves it")
        store.market = "en-US"
        await store.refreshAndWait()
        #expect(store.outside == nil && store.current?.id == american.id)
    }

    @Test func aDueRotationWaitsAfterASwitchOfTheFeed() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": false, "market": "de-DE", "rotation": 60])
        defer { sandbox.remove() }
        let service = ScriptedService(feed: [sample("german")])
        service.setFeed([sample("american")], market: "en-US")
        let store = sandbox.store(client: service)
        store.prefs.remove(.lastRotation)
        store.market = "en-US"
        await store.refreshAndWait()
        #expect(sandbox.desktop.changes == 0)
    }

    /// Back in Spotlight without a network. The next day brings an image it had long ago: new for the desktop.
    @Test(arguments: [false, true])
    func theFirstSpotlightCheckOnALaterDaySetsItsImage(sameDay: Bool) async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true, "source": "spotlight"])
        defer { sandbox.remove() }
        let first = spotlightSample("s1", day: WallpaperClient.today()), old = spotlightSample("old", day: "2026-01-02")
        let service = ScriptedService(feed: [first])
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        let shown = sandbox.desktop.shown
        try #require(shown == [first.fileName(uhd: true)])
        store.library.addToArchive([old])
        service.fetchError = URLError(.notConnectedToInternet)
        store.source = .bing
        await store.refreshAndWait()
        store.source = .spotlight
        await store.refreshAndWait()
        let yesterday = Date.now.addingTimeInterval(-26 * 60 * 60)
        if !sameDay {
            store.prefs.recordCheck(yesterday, source: .spotlight, market: store.market)
            store.prefs.set(yesterday, .feedSwitched)
        }
        service.fetchError = nil
        service.feed = [spotlightSample("old", day: WallpaperClient.today())]
        await store.refreshAndWait(force: true)
        #expect(sandbox.desktop.shown == (sameDay ? shown : [old.fileName(uhd: true)]))
        #expect(store.history[0].day == old.day && store.history[0].returnedDay == WallpaperClient.today())
        #expect(store.history[0].displayDay == first.displayDay)
    }

    /// The network came back during the pause after a failed download; the retry is interrupted by sleep.
    @Test func aRetryInterruptedBySleepIsMadeUpForOnWaking() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        let gate = Gate(), new = sample("new")
        defer { gate.open() }
        let service = ScriptedService(feed: [new])
        service.failDownload(of: new, with: URLError(.timedOut))
        let store = sandbox.store(client: service)
        store.startWork()
        try #require(await eventually { service.downloads == [new.id] && !store.busy && store.prefs.date(.lastAttempt) != nil })
        service.failDownload(of: new, with: nil)
        service.backgroundGate = gate
        sandbox.system.network(satisfied: false, usable: false)
        sandbox.system.network(satisfied: true, usable: true)
        try #require(await eventually { service.downloads.count == 2 })
        sandbox.system.post(NSWorkspace.screensDidSleepNotification)
        gate.open()
        try #require(await eventually { !store.busy })
        try #require(sandbox.desktop.changes == 0)
        sandbox.system.post(NSWorkspace.screensDidWakeNotification)
        #expect(await eventually { sandbox.desktop.shown == [new.fileName(uhd: true)] })
    }

    /// The user's own check fails because the Mac went to sleep, whether that shows before or after waking.
    @Test(arguments: [false, true])
    func aFetchThatFailedOverSleepDoesntStartThePause(wakesFirst: Bool) async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        let gate = Gate(), service = ScriptedService(feed: [sample("a")], fetchGate: gate)
        defer { gate.open() }
        service.fetchError = URLError(.networkConnectionLost)
        let store = sandbox.store(client: service)
        store.startWork()
        store.refresh(force: true)
        try #require(await eventually { service.fetches == 1 })
        service.fetchError = nil
        sandbox.system.post(NSWorkspace.screensDidSleepNotification)
        if wakesFirst { sandbox.system.post(NSWorkspace.screensDidWakeNotification) }
        gate.open()
        if !wakesFirst {
            try #require(await eventually { !store.busy })
            sandbox.system.post(NSWorkspace.screensDidWakeNotification)
        }
        #expect(await eventually { sandbox.desktop.shown == [sample("a").fileName(uhd: true)] })
    }

    /// Spotlight has other images for every request. Coming back on the same day isn't a reason to set one.
    @Test(arguments: [false, true])
    func lookingAtBingAndBackToSpotlightLeavesTheDesktopAlone(chosen: Bool) async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true, "source": "spotlight"])
        defer { sandbox.remove() }
        let today = WallpaperClient.today()
        let first = [spotlightSample("s1", day: today), spotlightSample("s2", day: today)]
        let service = ScriptedService(feed: first)
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        if chosen {
            store.select(offset: 1)
            store.applyCurrent()
            try #require(await eventually { store.applied?.id == first[1].id && !store.isApplying })
        }
        let shown = sandbox.desktop.shown
        try #require(shown == [first[chosen ? 1 : 0].fileName(uhd: true)])
        service.feed = [sample("bing")]
        store.source = .bing
        await store.refreshAndWait()
        service.feed = [spotlightSample("s3", day: today)]
        let fetches = service.fetches
        store.source = .spotlight
        await store.refreshAndWait()
        #expect(store.history == first && store.current?.name == "s1" && service.fetches == fetches, "one request a day")
        #expect(sandbox.desktop.shown == shown && store.lastSuccessfulCheck != nil && store.errorMessage == nil)
        // Another region has no list yet
        store.market = store.market == "fr-FR" ? "it-IT" : "fr-FR"
        await store.refreshAndWait()
        #expect(store.history.first?.name == "s3" && service.fetches == fetches + 1 && sandbox.desktop.shown == shown)

        // The day after, there is a new one
        store.prefs.recordCheck(.now.addingTimeInterval(-26 * 60 * 60), source: .spotlight, market: store.market)
        service.feed = [spotlightSample("s4", day: today)]
        await store.refreshAndWait(force: true)
        #expect(sandbox.desktop.shown == [service.feed[0].fileName(uhd: true)])
    }

    /// The user's own check isn't cancelled by sleep, but its image is.
    @Test func theImageOfAUsersCheckInterruptedBySleepIsSetOnWaking() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        let gate = Gate(), old = sample("old"), new = sample("new", day: "2026-12-10")
        defer { gate.open() }
        let service = ScriptedService(feed: [old])
        let store = sandbox.store(client: service)
        store.startWork()
        try #require(await eventually { sandbox.desktop.shown == [old.fileName(uhd: true)] && !store.busy })
        service.feed = [new, old]
        service.backgroundGate = gate
        store.refresh(force: true)
        try #require(await eventually { service.downloads.last == new.id })
        sandbox.system.post(NSWorkspace.screensDidSleepNotification)
        gate.open()
        try #require(await eventually { !store.busy })
        try #require(sandbox.desktop.shown == [old.fileName(uhd: true)])
        sandbox.system.post(NSWorkspace.screensDidWakeNotification)
        #expect(await eventually { sandbox.desktop.shown == [new.fileName(uhd: true)] })
    }

    @Test func aChosenImageSurvivesASwitchOfTheSource() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        let a = sample("a"), mine = sample("mine", day: "2026-12-08")
        let store = sandbox.store(feed: [a, mine])
        await store.refreshAndWait(force: true)
        store.select(offset: 1)
        store.applyCurrent()
        try #require(await eventually { store.applied?.id == mine.id && !store.isApplying })
        store.source = .spotlight
        await store.refreshAndWait()
        store.source = .bing
        await store.refreshAndWait()
        #expect(sandbox.desktop.shown == [mine.fileName(uhd: true)])
    }

    @Test func returningToARegionOfflineShowsItsLastSuccessfulCheck() async throws {
        let sandbox = TestSandbox(defaults: ["market": "de-DE"])
        defer { sandbox.remove() }
        let service = ScriptedService(feed: [sample("first")])
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        let checked = try #require(store.lastSuccessfulCheck)
        service.fetchError = URLError(.notConnectedToInternet)
        store.market = "en-US"
        await store.refreshAndWait()
        #expect(store.lastSuccessfulCheck == nil)
        store.market = "de-DE"
        await store.refreshAndWait()
        let restored = try #require(store.lastSuccessfulCheck)
        #expect(abs(restored.timeIntervalSince(checked)) < 0.001 && store.current?.name == "first")
    }

    @Test func theImageOfTheDayIsSetOnceNotAgainAfterTheUserChangedIt() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        let a = sample("a")
        let service = ScriptedService(feed: [a])
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        #expect(sandbox.desktop.shown == [a.fileName(uhd: true)] && store.current?.id == a.id)

        // Changed in System Settings: the same image of the day isn't forced back
        let mine = sandbox.directory.appending(path: "holiday.jpg")
        sandbox.desktop.images["display-0"] = mine
        await store.refreshAndWait(force: true)
        #expect(sandbox.desktop.images["display-0"] == mine)

        // A new one is
        let b = sample("b", day: "2026-12-10")
        service.feed = [b, a]
        await store.refreshAndWait(force: true)
        #expect(sandbox.desktop.shown == [b.fileName(uhd: true)] && store.current?.id == b.id)
    }

    @Test func switchingOffTheDailyChangeStopsAPendingOne() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        let gate = Gate()
        defer { gate.open() }
        let a = sample("a")
        let service = ScriptedService(feed: [a], backgroundGate: gate)
        let store = sandbox.store(client: service)
        let refresh = Task { await store.refreshAndWait(force: true) }
        try #require(await eventually { service.downloads == [a.id] })
        store.autoChange = false
        gate.open()
        await refresh.value
        #expect(sandbox.desktop.changes == 0 && store.prefs.handledImages.isEmpty)
    }

    @Test func spotlightRepeatsKeepTheDayTheyWereFirstSeen() async throws {
        let sandbox = TestSandbox(defaults: ["source": "spotlight"])
        defer { sandbox.remove() }
        let seen = spotlightSample("lake", day: "2026-11-02")
        sandbox.library.addToArchive([seen])
        sandbox.library.saveHistory([spotlightSample("old", day: "2026-11-01")], source: .spotlight, market: "de-DE")
        let store = sandbox.store(
            feed: [spotlightSample("lake", day: "2026-12-10"), spotlightSample("new", day: "2026-12-10")])
        store.market = "de-DE"
        await store.refreshAndWait()
        #expect(store.history.map(\.name) == ["lake", "new", "old"], "new images first, the earlier ones stay")
        #expect(store.history[0].fileName(uhd: true) == seen.fileName(uhd: true), "its downloaded file is found again")
        #expect(Plan.nextPublication(in: store.history, source: store.source, now: .now) == nil)

        let many = (0..<20).map { spotlightSample("i\($0)", day: "2026-12-10") }
        #expect(Plan.mergeHistory(many, into: store.history, source: .spotlight, archive: []).count == 12)
    }

    @Test func anotherRegionShowsItsStoredImagesBeforeItsFeed() async throws {
        let sandbox = TestSandbox(defaults: ["market": "de-DE"])
        defer { sandbox.remove() }
        sandbox.library.saveHistory([sample("german")], source: .bing, market: "de-DE")
        sandbox.library.saveHistory([sample("stored")], source: .bing, market: "en-US")
        let gate = Gate()
        defer { gate.open() }
        let service = ScriptedService(feed: [sample("german")], fetchGate: gate)
        service.setFeed([sample("fresh")], market: "en-US")
        let store = sandbox.store(client: service)
        store.prefs.set(Date.now, .lastAttempt)

        store.market = "fr-FR"
        store.market = "en-US"
        #expect(store.prefs.date(.lastAttempt) == nil)
        try #require(await eventually { service.fetches == 1 })
        #expect(store.history.map(\.name) == ["stored"])
        gate.open()
        await store.refreshAndWait()
        #expect(store.history.map(\.name) == ["fresh"])
        #expect(await sandbox.library.history(source: .bing, market: "en-US").map(\.name) == ["fresh"])
        #expect(await sandbox.library.history(source: .bing, market: "de-DE").map(\.name) == ["german"])
    }
}

@Suite @MainActor struct SystemEventTests {
    @Test func sleepingDuringAnAutomaticCheckDoesNotUndoAManualPick() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        let today = sample("today"), mine = sample("mine", day: "2026-12-08")
        let service = ControlledService(feed: [today, mine])
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        store.startWork()
        try #require(await eventually { service.started == 1 })
        store.select(offset: 1)
        store.applyCurrent()
        try #require(await eventually { service.started == 2 })
        sandbox.system.post(NSWorkspace.screensDidSleepNotification)
        service.release(1)
        service.release(2)
        try #require(await eventually { !store.isApplying })
        #expect(store.applied?.id == mine.id)
        #expect(Array(store.prefs.handledImages.values) == [today.id])
    }

    @Test func wakingAfterDisconnectingADisplayRotatesOnlyPastImagesStillShown() async throws {
        let sandbox = TestSandbox(defaults: ["perDisplay": true])
        defer { sandbox.remove() }
        let a = sample("main"), b = sample("side", day: "2026-12-08")
        try sandbox.download(a)
        try sandbox.download(b)
        sandbox.desktop.setScreens(["Main", "Side"])
        let store = sandbox.store(feed: [a, b])
        store.startWork()
        await store.refreshAndWait()
        try #require(await store.applyNewest())
        try #require(store.isShown(a) && store.isShown(b))
        store.rotation = 60
        store.prefs.remove(.lastRotation)
        sandbox.desktop.setScreens(["Main"])
        sandbox.system.app.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        sandbox.system.post(NSWorkspace.screensDidSleepNotification)
        sandbox.system.post(NSWorkspace.screensDidWakeNotification)
        try #require(store.shownWallpapers.count == 1)
        #expect(await eventually { store.applied?.id == b.id })
    }

    @Test(arguments: [true, false])
    func startingPicksUpWhereTheLastRunEnded(openEarly: Bool) async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let a = sample("a", day: "2026-12-10"), b = sample("b"), favorite = sample("fav", day: "2026-11-01")
        sandbox.library.saveHistory([a, b], source: .bing, market: "de-DE")
        sandbox.library.favorites = [favorite]
        sandbox.desktop.images["display-0"] = sandbox.file(b)
        let service = ScriptedService(feed: [a, b])
        let store = WallpaperStore(
            preferences: Preferences(sandbox.defaults), library: sandbox.library, client: service, folder: sandbox.folder,
            desktop: sandbox.desktop, system: sandbox.system.hooks)
        store.market = "de-DE"
        await store.refreshAndWait()
        let fetches = service.fetches

        store.startWork()
        if openEarly { store.menuOpened() }
        await store.waitForLibrary()
        #expect(Set(sandbox.library.archive.map(\.name)) == ["a", "b", "fav"], "images seen before keep their titles")
        #expect(store.applied?.id == b.id && store.current?.id == b.id, "the gallery opens at the image on screen")
        await store.refreshAndWait()
        #expect(service.fetches == fetches, "a restart within the hour doesn't ask the server again")
        #expect(sandbox.system.schedulers["check"] != nil && sandbox.system.schedulers["rotate"] == nil)
    }

    /// Starting takes a moment: the user browses and returns to the first image before the gallery is restored.
    @Test(arguments: [false, true])
    func startingDoesntUndoBrowsing(browses: Bool) async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let a = sample("a", day: "2026-12-10"), b = sample("b")
        let store = sandbox.store(feed: [a, b])
        await store.refreshAndWait()
        sandbox.desktop.images["display-0"] = sandbox.file(b)
        store.startWork()  // goes on only once this test waits
        if browses {
            store.select(offset: 1)
            store.select(offset: -1)
        }
        try #require(store.current?.id == a.id)
        await store.waitForLibrary()
        #expect(store.applied?.id == b.id && store.current?.id == (browses ? a.id : b.id))
    }

    @Test func aManualCheckDoesNotApplyACachedImageAfterSessionSwitch() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        let a = sample("a"), b = sample("b", day: "2026-12-10")
        let service = ScriptedService(feed: [a])
        let store = sandbox.store(client: service)
        store.startWork()
        try #require(await eventually { store.applied?.id == a.id && !store.refreshing })
        service.feed = [b]
        try sandbox.download(b)
        let gate = Gate()
        defer { gate.open() }
        let check = Task {
            await FileTestSeams.$beforeCachedImageCheck.withValue({ await gate.wait() }) {
                await store.refreshAndWait(force: true)
            }
        }
        try #require(await eventually { gate.isWaiting })
        sandbox.system.post(NSWorkspace.sessionDidResignActiveNotification)
        gate.open()
        await check.value
        #expect(store.applied?.id == a.id && Array(store.prefs.handledImages.values) == [a.id])
    }

    @Test func theScheduledCheckRunsOnlyWhenWantedAndAllowed() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let service = ScriptedService(feed: [sample("a")])
        let store = sandbox.store(client: service)
        store.startWork()
        await store.refreshAndWait()
        let check = try #require(sandbox.system.schedulers["check"])
        #expect(service.fetches == 1, "the first launch fetches")

        store.prefs.recordCheck(Date.now.addingTimeInterval(-2 * 60 * 60), source: store.source, market: store.market)
        store.prefs.set(Date.now.addingTimeInterval(-11 * 60), .lastAttempt)
        check.deferring = true
        #expect(await check.run() == .deferred, "macOS asked to wait")
        check.deferring = false
        sandbox.system.post(NSWorkspace.screensDidSleepNotification)
        #expect(await check.run() == .finished && service.fetches == 1, "nothing while the screens sleep")
        sandbox.system.post(NSWorkspace.screensDidWakeNotification)
        #expect(await eventually { service.fetches == 2 && !store.refreshing }, "waking up checks what is due")
        store.prefs.set(Date.now.addingTimeInterval(-11 * 60), .lastAttempt)
        store.prefs.recordCheck(Date.now.addingTimeInterval(-2 * 60 * 60), source: store.source, market: store.market)
        #expect(await check.run() == .finished && service.fetches == 3)
    }

    @Test func sleepStopsBackgroundDownloadsAndTheNetworkBringsThemBack() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let favorite = sample("fav")
        sandbox.library.favorites = [favorite]
        let service = GatedService(blockAutomatic: true)
        let store = sandbox.store(client: service)
        store.startWork()
        try #require(await eventually { service.started == 1 }, "missing favorites are fetched in the background")

        sandbox.system.post(NSWorkspace.willSleepNotification)
        #expect(await eventually { service.cancelled == 1 }, "never holds up sleep")
        // Another absence ends and the network comes back, but the Mac is still asleep: nothing resumes –
        // not even once it wakes up right after (before any work the network change started could run)
        sandbox.system.post(NSWorkspace.sessionDidResignActiveNotification)
        sandbox.system.post(NSWorkspace.sessionDidBecomeActiveNotification)
        let system = sandbox.system
        system.afterNetworkChange = { [unowned system] in
            if system.networkHandled == 2 { system.post(NSWorkspace.didWakeNotification) }
        }
        system.network(satisfied: false, usable: false)
        system.network(satisfied: true, usable: true)
        try #require(await system.networkChangesHandled())
        system.afterNetworkChange = nil
        #expect(service.started == 1, "a network change while asleep starts nothing")
        // Awake: the network coming back fetches what is missing
        system.network(satisfied: false, usable: false)
        system.network(satisfied: true, usable: true)
        #expect(await eventually { service.started == 2 })
    }

    /// Sleep keeps it; another user becoming active drops it (it could change that session's wallpaper).
    @Test(arguments: [true, false])
    func aRefreshTheUserAskedForBehindABackgroundCheck(sleep: Bool) async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let gate = Gate()
        defer { gate.open() }
        let service = ScriptedService(feed: [sample("a")], fetchGate: gate)
        let store = sandbox.store(client: service)
        store.startWork()
        try #require(await eventually { service.fetches == 1 }, "the background check at launch")
        store.refresh(force: true)  // waits behind it

        sandbox.system.post(sleep ? NSWorkspace.willSleepNotification : NSWorkspace.sessionDidResignActiveNotification)
        if sleep {
            #expect(await eventually { service.fetches == 2 }, "the background check stops, the user's refresh runs")
            gate.open()
            #expect(await eventually { !store.refreshing })
            #expect(store.history.map(\.name) == ["a"])
        } else {
            #expect(await eventually { !store.refreshing })
            gate.open()
            await store.refreshAndWait(automatic: true)
            #expect(service.fetches == 1, "dropped while another user is active")
        }
    }

    @Test func aCheckFailingWhileTheNetworkComesBackIsRetried() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let gate = Gate()
        defer { gate.open() }
        let service = ScriptedService(feed: [sample("a")], fetchGate: gate)
        service.fetchError = URLError(.notConnectedToInternet)
        let store = sandbox.store(client: service)
        store.startWork()
        try #require(await eventually { service.fetches == 1 })
        service.fetchError = nil
        sandbox.system.network(satisfied: false, usable: false)
        sandbox.system.network(satisfied: true, usable: false)
        // The network comes back while the check is still failing: it is checked again once it has ended
        try #require(await eventually { store.refreshing })
        try #require(await sandbox.system.networkChangesHandled())
        gate.open()
        #expect(await eventually { store.history.count == 1 }, "checked again once the failing check ended")
        #expect(service.fetches == 2 && store.errorMessage == nil)
    }

    @Test func openingTheMenuReadsTheScreensAgain() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let a = sample("a"), b = sample("b", day: "2026-12-08")
        let store = sandbox.store(feed: [a, b])
        #expect(await store.applyNewest())
        store.collection = .favorites
        #expect(store.collection == .recent, "no favorites to show")

        // Changed on another Space or in System Settings meanwhile
        try sandbox.download(b)
        sandbox.desktop.images["display-0"] = sandbox.file(b)
        sandbox.desktop.setScreens(["Main", "Side"])
        store.menuOpened()
        #expect(store.applied?.id == b.id && store.isShown(b) && !store.isOnDesktop(b) && store.displays.count == 2)
    }

    @Test func theLoginItemIsRegisteredAndWaitsForApproval() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let store = sandbox.store()
        #expect(!store.launchAtLogin && !store.launchAtLoginNeedsApproval)

        sandbox.system.statusAfterRegistering = .requiresApproval
        store.launchAtLogin = true
        #expect(store.launchAtLogin && store.launchAtLoginNeedsApproval)
        #expect(sandbox.system.loginSettingsOpened == 1, "System Settings opened to allow it")
        store.launchAtLogin = false
        #expect(!store.launchAtLogin && sandbox.system.loginSettingsOpened == 1)

        sandbox.system.loginRegisterError = CocoaError(.featureUnsupported)
        store.launchAtLogin = true
        #expect(!store.launchAtLogin && store.errorMessage != nil, "a failure is reported, nothing pretends to be on")
    }

    @Test func aTemporaryStoreNeverRegistersALoginItem() {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let store = sandbox.store()
        store.dryRun = true
        store.launchAtLogin = true
        #expect(sandbox.system.loginStatus == .notRegistered)
    }

    @Test func theDockIconIsSwitchedWithoutHoldingTheGallery() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let store = sandbox.store()
        store.start()
        #expect(sandbox.system.dockIconRequests.map(\.activate) == [false], "at launch: never activated")

        store.showDockIcon = true
        #expect(sandbox.system.dockIconRequests.last.map { $0.shown && $0.activate } == true, "in Settings: activated")
        #expect(store.holdingUI == 0, "the gallery is closed while Settings has the keyboard: nothing to hold")
    }

    @Test func theLoginItemIsReadAgainWhenTheAppBecomesActive() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let store = sandbox.store()
        store.startWork()
        let checks = store.loginItemCheck
        // Back from System Settings, where it may have been approved
        sandbox.system.app.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(await eventually { store.loginItemCheck == checks + 1 })
    }

    /// While what the displays show is being looked at, the user sets an image on one of them.
    @Test func aChoiceForOneDisplayDoesntKeepTheOtherFromItsImage() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        sandbox.desktop.setScreens(["Main", "Side"])
        let a = sample("a"), b = sample("b", day: "2026-12-08")
        let store = sandbox.store(feed: [a, b])
        store.startWork()
        await store.refreshAndWait()
        try #require(sandbox.desktop.shown == [a.fileName(uhd: true), a.fileName(uhd: true)])
        let gate = Gate()
        defer { gate.open() }
        sandbox.desktop.images["display-1"] = URL(filePath: "/System/Library/CoreServices/DefaultDesktop.heic")
        FileTestSeams.$beforeReapplyChecks.withValue({ await gate.wait() }) {
            sandbox.system.post(NSWorkspace.activeSpaceDidChangeNotification)
        }
        try #require(await eventually { gate.isWaiting })
        store.select(offset: 1)
        store.applyCurrent(onDisplay: store.displays[0])
        try #require(await eventually { sandbox.desktop.shown[0] == b.fileName(uhd: true) && !store.isApplying })
        gate.open()
        #expect(await eventually { sandbox.desktop.shown == [b.fileName(uhd: true), a.fileName(uhd: true)] })
        #expect(await eventually { store.images.isIdle }, "no file is held any longer")
    }

    @Test func newSpacesAndDisplaysGetTheImageButUserPicturesStay() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        sandbox.desktop.setScreens(["Main", "Side"])
        let a = sample("a")
        let store = sandbox.store(feed: [a])
        store.startWork()
        await store.refreshAndWait()
        let name = a.fileName(uhd: true)
        try #require(sandbox.desktop.shown == [name, name])

        // Another Space: macOS's default picture on one screen, a picture of the user's on the other
        let holiday = sandbox.directory.appending(path: "holiday.jpg")
        try Data("mine".utf8).write(to: holiday)
        sandbox.desktop.images["display-0"] = URL(filePath: "/System/Library/CoreServices/DefaultDesktop.heic")
        sandbox.desktop.images["display-1"] = holiday
        sandbox.system.post(NSWorkspace.activeSpaceDidChangeNotification)
        #expect(await eventually { sandbox.desktop.shown[0] == name })
        #expect(sandbox.desktop.images["display-1"] == holiday)

        // A display is connected
        sandbox.desktop.setScreens(["Main", "Side", "Projector"])
        sandbox.desktop.images["display-2"] = URL(filePath: "/System/Library/Wallpapers/.default/DefaultAerial.heic")
        sandbox.system.app.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        #expect(await eventually { store.displays.count == 3 && sandbox.desktop.shown[2] == name })
    }

    /// Two monitors without serial numbers share a UUID, so their images go by position. While the Mac sleeps one is
    /// unplugged; later it is back, and macOS lists the two the other way round.
    @Test func identicalMonitorsGetTheirImagesAgainAfterReconnecting() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true, "perDisplay": true])
        defer { sandbox.remove() }
        func connect(_ numbers: [CGDirectDisplayID], showing images: [URL?]) {
            sandbox.desktop.screens = zip(Desktop.keys(for: numbers.map { _ in "U" }), numbers).map {
                DesktopScreen(key: $0, number: $1, name: "Studio Display")
            }
            sandbox.desktop.images = [:]
            for (screen, image) in zip(sandbox.desktop.screens, images) { sandbox.desktop.images[screen.key] = image }
        }
        let vacant = URL(filePath: "/System/Library/CoreServices/DefaultDesktop.heic")
        connect([1, 2], showing: [vacant, vacant])
        let new = sample("new", day: "2026-12-10"), old = sample("old")
        let store = sandbox.store(feed: [new, old])
        store.startWork()
        await store.refreshAndWait()
        let names = [new, old].map { $0.fileName(uhd: true) }
        try #require(sandbox.desktop.shown == names)

        sandbox.system.post(NSWorkspace.willSleepNotification)
        connect([2], showing: [sandbox.file(old)])
        sandbox.system.post(NSWorkspace.didWakeNotification)
        #expect(await eventually { sandbox.desktop.shown == [names[0]] })

        sandbox.system.post(NSWorkspace.willSleepNotification)
        connect([2, 1], showing: [sandbox.file(new), vacant])
        sandbox.system.post(NSWorkspace.didWakeNotification)
        #expect(await eventually { sandbox.desktop.shown == names && store.displays.count == 2 })
    }

    @Test func nothingIsReappliedWhenWallglobeDoesNotManageTheWallpaper() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let a = sample("a")
        let store = sandbox.store(feed: [a])
        store.startWork()
        #expect(await store.applyNewest())
        sandbox.desktop.images["display-0"] = nil
        sandbox.desktop.setScreens(["Main", "Side"])
        sandbox.desktop.images["display-1"] = URL(filePath: "/System/Library/CoreServices/DefaultDesktop.heic")
        sandbox.system.app.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        // Settled (the screens are read again right after), without automatic changes or rotation: left alone
        #expect(await eventually { store.displays.count == 2 && store.shownWallpapers.count == 2 })
        #expect(sandbox.desktop.shown == [nil, "DefaultDesktop.heic"])
    }
}

@Suite @MainActor struct RotationTests {
    @Test func aSupersededRotationCannotKeepACancelledDailyShortcutBusy() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let service = ControlledService(feed: [sample("shared")])
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        store.rotation = 60
        let scheduler = try #require(sandbox.system.schedulers["rotate"])
        let rotation = Task { await scheduler.run() }
        try #require(await eventually { service.started == 1 })
        let daily = Task { await store.applyNewest() }
        try #require(await eventually { service.started == 2 })
        daily.cancel()
        try #require(await eventually { service.cancelled == 2 && !store.isApplying })
        #expect(await !daily.value)
        #expect(await rotation.value == .finished)
        #expect(sandbox.desktop.changes == 0)
    }

    @Test func sleepingDuringTheInitialCacheLookupStartsNoRotationDownload() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let service = ScriptedService(feed: [sample("a")])
        let store = sandbox.store(client: service)
        store.startWork()
        try #require(await eventually { !store.history.isEmpty && !store.refreshing })
        store.rotation = 60
        let scheduler = try #require(sandbox.system.schedulers["rotate"])
        let gate = Gate()
        defer { gate.open() }
        let rotation = Task {
            await FileTestSeams.$beforeCachedImageCheck.withValue({ await gate.wait() }) { await scheduler.run() }
        }
        try #require(await eventually { gate.isWaiting })
        sandbox.system.post(NSWorkspace.screensDidSleepNotification)
        gate.open()
        _ = await rotation.value
        #expect(service.downloads.isEmpty && sandbox.desktop.changes == 0)
    }

    @Test func rotationWorksOfflineWithDownloadedImagesFirst() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let a = sample("a", day: "2026-12-10"), b = sample("b"), c = sample("c", day: "2026-12-08")
        let service = ScriptedService(feed: [a, b, c])
        service.failDownload(of: c, with: URLError(.notConnectedToInternet))
        let store = sandbox.store(client: service)
        #expect(await store.applyNewest())
        try sandbox.download(b)
        store.prefs.remove(.lastRotation)

        store.rotation = 60
        let rotate = try #require(sandbox.system.schedulers["rotate"])
        #expect(await rotate.run() == .finished)
        #expect(sandbox.desktop.shown == [b.fileName(uhd: true)], "the downloaded one, not the one on screen")
        #expect(service.downloads == [a.id] && store.current?.id == b.id && store.prefs.date(.lastRotation) != nil)

        // Not due again within the interval
        let changes = sandbox.desktop.changes
        #expect(await rotate.run() == .finished && sandbox.desktop.changes == changes)

        // Switched off: the schedule ends
        store.rotation = 0
        #expect(rotate.invalidated)
    }

    @Test func aRotationForOldSettingsIsDropped() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let gate = Gate()
        defer { gate.open() }
        let a = sample("a", day: "2026-12-10"), b = sample("b")
        let service = ScriptedService(feed: [a, b], backgroundGate: gate)
        let store = sandbox.store(client: service)
        #expect(await store.applyNewest())
        store.prefs.remove(.lastRotation)
        store.rotation = 60
        let rotate = try #require(sandbox.system.schedulers["rotate"])
        let run = Task { await rotate.run() }
        try #require(await eventually { service.downloads == [a.id, b.id] }, "the rotation's image is loading")

        store.rotationPool = .favorites
        gate.open()
        #expect(await run.value == .finished)
        #expect(sandbox.desktop.shown == [a.fileName(uhd: true)] && store.prefs.date(.lastRotation) == nil)
    }

    /// While a due rotation downloads its image: a choice wins, but a picture set in System Settings is
    /// replaced like by any automatic change (`docs/architecture/desktop.md`).
    @Test(arguments: [true, false])
    func aRotationYieldsToAChoiceButNotToAPictureSetBySomeoneElse(choosing: Bool) async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let gate = Gate()
        defer { gate.open() }
        let feed = [sample("a", day: "2026-12-10"), sample("b"), sample("c", day: "2026-12-08")]
        let service = ScriptedService(feed: feed, backgroundGate: gate)
        let store = sandbox.store(client: service)
        #expect(await store.applyNewest())
        store.prefs.remove(.lastRotation)
        store.rotation = 60
        let rotate = try #require(sandbox.system.schedulers["rotate"])
        let run = Task { await rotate.run() }
        try #require(await eventually { service.downloads.count == 2 }, "the rotation's image is loading")
        let rotating = try #require(feed.first { $0.id == service.downloads.last })

        if choosing {
            let offset = rotating.id == feed[1].id ? 2 : 1
            store.select(offset: offset)
            store.applyCurrent()
            let chosen = [feed[offset].fileName(uhd: true)]
            try #require(await eventually { sandbox.desktop.shown == chosen && !store.isApplying })
            let last = store.prefs.date(.lastRotation), changes = sandbox.desktop.changes
            gate.open()
            #expect(await run.value == .finished)
            #expect(sandbox.desktop.shown == chosen && sandbox.desktop.changes == changes)
            #expect(last != nil && store.prefs.date(.lastRotation) == last, "the interval starts with the choice")
        } else {
            sandbox.desktop.images["display-0"] = URL(filePath: "/Users/Shared/Holiday.jpg")
            gate.open()
            #expect(await run.value == .finished)
            #expect(sandbox.desktop.shown == [rotating.fileName(uhd: true)] && store.prefs.date(.lastRotation) != nil)
        }
    }

    /// The rotation's image is still loading when the user switches the region and then sets an image there.
    @Test func aRotationFromBeforeASwitchOfTheRegionCantReplaceAChoice() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true, "market": "de-DE"])
        defer { sandbox.remove() }
        let gate = Gate(), american = [sample("d", day: "2026-12-10"), sample("e")]
        defer { gate.open() }
        let service = ScriptedService(feed: [sample("a", day: "2026-12-10"), sample("b")])
        service.setFeed(american, market: "en-US")
        let store = sandbox.store(client: service)
        await store.refreshAndWait()
        try #require(sandbox.desktop.changes == 1)
        service.backgroundGate = gate
        store.prefs.remove(.lastRotation)
        store.rotation = 60
        let rotate = try #require(sandbox.system.schedulers["rotate"])
        let run = Task { await rotate.run() }
        try #require(await eventually { service.downloads.count == 2 })

        store.market = "en-US"
        await store.refreshAndWait()
        #expect(sandbox.desktop.changes == 1)
        store.select(offset: 1)
        store.applyCurrent()
        let chosen = [american[1].fileName(uhd: true)]
        try #require(await eventually { sandbox.desktop.shown == chosen && !store.isApplying })
        gate.open()
        _ = await run.value
        await store.refreshAndWait(force: true)
        #expect(sandbox.desktop.shown == chosen && sandbox.desktop.changes == 2)
    }

    @Test func aPoolOfOneImageOnScreenLeavesEverythingAlone() async throws {
        let sandbox = TestSandbox(defaults: ["rotationPool": "favorites"])
        defer { sandbox.remove() }
        let a = sample("a")
        let store = sandbox.store(feed: [a, sample("b")])
        #expect(await store.applyNewest())
        #expect(await store.setFavorite(a, true))
        store.prefs.remove(.lastRotation)
        store.rotation = 180
        #expect(await sandbox.system.schedulers["rotate"]?.run() == .finished)
        #expect(sandbox.desktop.changes == 1 && store.prefs.date(.lastRotation) == nil, "the clock isn't reset either")
    }

    @Test func randomUsesADownloadedImageWhenTheNetworkIsAway() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let today = Wallpaper.dayFormat.string(from: .now)
        let downloaded = sample("downloaded", day: "2026-01-01"), recent = sample("recent", day: today)
        sandbox.library.addToArchive([downloaded, recent])
        try sandbox.download(downloaded)
        let service = ScriptedService()
        service.failDownload(of: recent, with: URLError(.notConnectedToInternet))
        let store = sandbox.store(client: service)
        #expect(await store.pool(.downloaded).map(\.id) == [downloaded.id])
        #expect(store.randomPool(downloaded: [downloaded]).map(\.id) == [downloaded.id, recent.id], "plus the last 30 days")

        for _ in 0..<3 {
            #expect(await store.applyRandom())
            #expect(sandbox.desktop.shown == [downloaded.fileName(uhd: true)] && store.current?.id == downloaded.id)
        }
        #expect(service.downloads.allSatisfy { $0 == recent.id })

        let empty = TestSandbox()
        defer { empty.remove() }
        #expect(await !empty.store().applyRandom(), "nothing to pick from")
    }
}

@Suite @MainActor struct FolderTests {
    func bookmark(_ folder: URL) throws -> Data {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try folder.bookmarkData(options: .withSecurityScope)
    }

    @Test func aFailedChoiceDuringPreparationStillLetsTheCurrentImageMove() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let custom = sandbox.directory.appending(path: "Custom", directoryHint: .isDirectory)
        sandbox.defaults.set(try bookmark(custom), forKey: "folderBookmark")
        let old = sample("archived")
        sandbox.library.addToArchive([old])
        let file = custom.appending(path: old.fileName(uhd: true))
        try testJPEG().write(to: file)
        sandbox.desktop.images["display-0"] = file
        let gate = Gate()
        defer { gate.open() }
        let service = ScriptedService(fetchGate: gate)
        let store = sandbox.store(client: service)
        store.startWork()
        try #require(await eventually { gate.isWaiting })
        var preparing = false
        let choice = Task {
            preparing = true
            return await store.applyNewest()
        }
        try #require(await eventually { preparing })
        store.resetFolder()
        try #require(await eventually { !Desktop.isMissing(sandbox.file(old)) })
        gate.open()
        #expect(await !choice.value)
        await store.folderWork?.value
        #expect(sandbox.desktop.images["display-0"] == sandbox.file(old))
    }

    @Test func imagesComeAlongWhenTheFolderIsReset() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let custom = sandbox.directory.appending(path: "Custom", directoryHint: .isDirectory)
        sandbox.defaults.set(try bookmark(custom), forKey: "folderBookmark")
        let a = sample("a"), favorite = sample("fav", day: "2026-11-01")
        let service = ScriptedService(feed: [a])
        let store = sandbox.store(client: service)
        store.startWork()
        #expect(store.hasCustomFolder && store.folderWarning == nil && ImageRepository.isSameFolder(store.folder, custom))
        #expect(await store.applyNewest())
        #expect(await store.addFavorite(favorite))
        let downloads = service.downloads.count

        store.resetFolder()
        #expect(!store.hasCustomFolder && ImageRepository.isSameFolder(store.folder, sandbox.folder))
        #expect(await eventually { sandbox.desktop.images["display-0"]?.deletingLastPathComponent().lastPathComponent == "Pictures" })
        #expect(sandbox.desktop.shown == [a.fileName(uhd: true)])
        #expect(FileManager.default.fileExists(atPath: sandbox.file(favorite).path), "favorites stay available offline")
        #expect(service.downloads.count == downloads, "copied, not downloaded again")
        #expect(Desktop.fileIdentity(sandbox.file(a)).map { store.ownedFiles.files[Desktop.canonicalPath(sandbox.file(a))] == $0 } == true)
    }

    @Test(arguments: [true, false])
    func eachScreenKeepsItsImageWhenTheFolderChanges(replacedMain: Bool) async throws {
        let sandbox = TestSandbox(defaults: ["perDisplay": true])
        defer { sandbox.remove() }
        sandbox.desktop.setScreens(["Main", "Side"])
        let custom = sandbox.directory.appending(path: "Custom", directoryHint: .isDirectory)
        sandbox.defaults.set(try bookmark(custom), forKey: "folderBookmark")
        let a = sample("a", day: "2026-12-10"), b = sample("b")
        let c = sample("c", day: "2026-12-07")
        let store = sandbox.store(feed: [a, b, c])
        store.startWork()
        #expect(await store.applyNewest())
        if replacedMain {
            store.select(offset: 2)
            store.applyCurrent(onDisplay: store.displays[0])
            try #require(await eventually { store.applied?.id == c.id })
        }
        let main = replacedMain ? c : a

        store.resetFolder()
        await store.folderWork?.value
        #expect(sandbox.desktop.images.values.allSatisfy { $0.path.hasPrefix(sandbox.folder.path) })
        #expect(sandbox.desktop.shown == [main.fileName(uhd: true), b.fileName(uhd: true)])
        #expect(store.prefs.string(.appliedPath) == sandbox.file(a).path, "what new displays get is the same as before")
        store.rotation = 60
        sandbox.desktop.setScreens(["Main", "Side", "New"])
        sandbox.desktop.images["display-2"] = URL(filePath: "/System/Library/CoreServices/DefaultDesktop.heic")
        sandbox.system.app.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        #expect(await eventually { sandbox.desktop.shown[2] == a.fileName(uhd: true) })
    }

    /// Two displays with images of their own in a chosen folder; the side display's image is gone from it, so
    /// that it has to be downloaded (held).
    private func movingWithADownload(_ sandbox: TestSandbox, _ service: ControlledService, main: Wallpaper, side: Wallpaper) async throws
        -> WallpaperStore
    {
        sandbox.desktop.setScreens(["Main", "Side"])
        let custom = sandbox.directory.appending(path: "Custom", directoryHint: .isDirectory)
        sandbox.defaults.set(try bookmark(custom), forKey: "folderBookmark")
        let store = sandbox.store(client: service)
        store.startWork()
        await store.refreshAndWait(force: true)
        store.applyCurrent()
        service.release(1)
        try #require(await eventually { sandbox.desktop.shown == [main.fileName(uhd: true), main.fileName(uhd: true)] })
        store.select(offset: 1)
        store.applyCurrent(onDisplay: try #require(store.displays.last))
        service.release(2)
        try #require(await eventually { sandbox.desktop.shown == [main.fileName(uhd: true), side.fileName(uhd: true)] })
        try FileManager.default.removeItem(at: custom.appending(path: side.fileName(uhd: true)))
        store.resetFolder()
        try #require(await eventually { service.started == 3 }, "the move downloads the side display's image, held")
        return store
    }

    @Test func aChoiceForOneDisplayDoesntKeepTheOtherFromMoving() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let (a, b, c) = (sample("a", day: "2026-12-10"), sample("b"), sample("c", day: "2026-12-07"))
        let service = ControlledService(feed: [a, b, c])
        defer { service.releaseAll() }
        let store = try await movingWithADownload(sandbox, service, main: a, side: b)
        store.select(offset: 1)
        store.applyCurrent(onDisplay: try #require(store.displays.last))
        service.release(4)
        try #require(await eventually { sandbox.desktop.shown.last == c.fileName(uhd: true) })
        service.release(3)
        await store.folderWork?.value
        #expect(sandbox.desktop.images == ["display-0": sandbox.file(a), "display-1": sandbox.file(c)])
        #expect(store.prefs.screenFiles["display-1"] == sandbox.file(c).path)
    }

    @Test func aDisplayUnpluggedDuringAMoveKeepsItsImage() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let (a, b) = (sample("a", day: "2026-12-10"), sample("b"))
        let service = ControlledService(feed: [a, b])
        defer { service.releaseAll() }
        let store = try await movingWithADownload(sandbox, service, main: a, side: b)
        sandbox.desktop.setScreens(["Main"])
        service.release(3)
        await store.folderWork?.value
        #expect(sandbox.desktop.images["display-0"] == sandbox.file(a))
        #expect(store.prefs.screenFiles["display-1"] == sandbox.file(b).path, "it gets its image when it is back")
        #expect(store.prefs.string(.appliedPath) == sandbox.file(a).path)
    }

    /// From a chosen folder or the default one to another, whose drive is pulled while the favorites are copied, and is back later.
    @Test(arguments: [true, false])
    func anInterruptedFolderChangeGoesOn(fromChosen: Bool) async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let old = sandbox.directory.appending(path: "Old", directoryHint: .isDirectory)
        let disk = sandbox.directory.appending(path: "Disk", directoryHint: .isDirectory)
        let new = disk.appending(path: "New", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: true)
        if fromChosen { sandbox.defaults.set(try bookmark(old), forKey: "folderBookmark") }
        let favorite = sample("favorite"), shown = sample("shown"), service = ScriptedService(feed: [shown])
        let store = sandbox.store(client: service)
        store.startWork()
        #expect(await store.applyNewest())
        try #require(await store.addFavorite(favorite))
        for image in [favorite, shown] { service.failDownload(of: image, with: URLError(.notConnectedToInternet)) }
        let gate = Gate()
        defer { gate.open() }
        sandbox.system.panelAnswer = new
        await FileTestSeams.$beforeCachedImageCheck.withValue({ await gate.wait() }) { await store.chooseFolder() }
        try #require(await eventually { gate.isWaiting })
        sandbox.system.workspace.post(
            name: NSWorkspace.didUnmountNotification, object: nil, userInfo: [NSWorkspace.volumeURLUserInfoKey: disk])
        gate.open()
        await store.folderWork?.value
        let copy = new.appending(path: favorite.fileName(uhd: true))
        try #require(store.folderWarning != nil && Desktop.isMissing(copy))
        #expect(sandbox.system.folderAccess.open(old) == (fromChosen ? 1 : 0), "still readable")

        sandbox.system.post(NSWorkspace.didMountNotification)
        #expect(await eventually { !Desktop.isMissing(copy) })
        let moved = Desktop.canonicalPath(new.appending(path: shown.fileName(uhd: true)))
        #expect(await eventually { sandbox.desktop.images["display-0"].map(Desktop.canonicalPath) == moved }, "the wallpaper follows, too")
        #expect(await eventually { sandbox.system.folderAccess.open(old) == 0 }, "let go once everything is there")
        #expect(await eventually { store.images.isIdle } && store.errorMessage == nil)
    }

    /// The cleanup's deletion never ends on a drive that stopped responding: another folder works, and so does quitting.
    @Test func aHangingFolderHoldsUpNeitherAnotherOneNorQuitting() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let new = sandbox.directory.appending(path: "New", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: true)
        let image = sample("a"), gate = Gate()
        let store = sandbox.store(feed: [image])
        let old = try #require(await store.ensureDownloaded(sample("old", day: "2001-01-01")))
        let cleanup = Task {
            await FileTestSeams.$beforeDeleting.withValue({ await gate.wait() }) {
                store.retention = .current
                await store.cleanUpAndWait()
            }
        }
        defer { gate.open() }
        try #require(await eventually { gate.isWaiting })
        sandbox.system.panelAnswer = new
        await store.chooseFolder()
        #expect(await store.applyNewest())
        let file = Desktop.canonicalPath(new.appending(path: image.fileName(uhd: true)))
        #expect(sandbox.desktop.images["display-0"].map(Desktop.canonicalPath) == file)
        let start = ContinuousClock.now
        await store.finishPendingWrites()
        #expect(gate.isWaiting && ContinuousClock.now - start < .seconds(15))
        gate.open()
        await cleanup.value
        #expect(!Desktop.isMissing(old), "nothing is deleted after quitting began")
    }

    @Test func whyAnImageCouldntMoveStaysVisible() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let (a, b) = (sample("a", day: "2026-12-10"), sample("b"))
        let service = ControlledService(feed: [a, b])
        defer { service.releaseAll() }
        let store = try await movingWithADownload(sandbox, service, main: a, side: b)
        service.fail(3)
        await store.folderWork?.value
        #expect(sandbox.desktop.images["display-0"] == sandbox.file(a), "the other display moved")
        #expect(store.errorMessage != nil)
    }

    /// The main display's variant is being made; the side display's image, in no list, waits in the new folder.
    @Test func theCleanupLeavesCopiesOfAMoveAlone() async throws {
        let sandbox = TestSandbox(defaults: ["retention": "current", "dimInDarkMode": true])
        defer { sandbox.remove() }
        sandbox.desktop.setScreens(["Main", "Side"])
        let custom = sandbox.directory.appending(path: "Custom", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        let a = sample("a"), old = sample("old", day: "2026-01-02")
        let service = ScriptedService(feed: [a], image: try testJPEG())
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        #expect(await store.applyNewest())
        store.focus(old)
        store.applyCurrent(onDisplay: try #require(store.displays.last))
        try #require(await eventually { sandbox.desktop.shown.last == Desktop.dimmedName(old.fileName(uhd: true)) && !store.isApplying })
        store.library.archive = [a, old]
        for image in [a, old] { service.failDownload(of: image, with: URLError(.notConnectedToInternet)) }
        let gate = Gate()
        defer { gate.open() }
        sandbox.system.panelAnswer = custom
        await FileTestSeams.$beforeDimming.withValue({ await gate.wait() }) { await store.chooseFolder() }
        try #require(await eventually { gate.isWaiting })
        let copy = custom.appending(path: old.fileName(uhd: true))
        try #require(!Desktop.isMissing(copy))
        await store.cleanUpAndWait()
        #expect(!Desktop.isMissing(copy))
        gate.open()
        await store.folderWork?.value
        #expect(sandbox.desktop.images.values.allSatisfy { ImageRepository.isSameFolder($0.deletingLastPathComponent(), custom) })
        #expect(store.errorMessage == nil)
    }

    /// From the default folder, whose images count as Wallglobe's also after the change.
    @Test func aDimmingSwitchDuringAMoveDoesntStopIt() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let custom = sandbox.directory.appending(path: "Custom", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        let a = sample("a"), dimmed = Desktop.dimmedName(a.fileName(uhd: true))
        let store = sandbox.store(feed: [a], image: try testJPEG())
        store.startWork()
        #expect(await store.applyNewest())
        sandbox.system.panelAnswer = custom
        await store.chooseFolder()
        store.dimInDarkMode = true
        await store.folderWork?.value
        let moved = Desktop.canonicalPath(custom.appending(path: dimmed))
        #expect(await eventually { sandbox.desktop.images["display-0"].map(Desktop.canonicalPath) == moved })
        #expect(await eventually { store.prefs.string(.appliedPath).map { Desktop.canonicalPath(URL(filePath: $0)) } == moved })
    }

    /// The main display's image is neither in the old folder any more nor to be had from the network.
    @Test func anImageThatIsGoneDoesntKeepTheOtherDisplaysFromMoving() async throws {
        let sandbox = TestSandbox(defaults: ["perDisplay": true])
        defer { sandbox.remove() }
        sandbox.desktop.setScreens(["Main", "Side"])
        let custom = sandbox.directory.appending(path: "Custom", directoryHint: .isDirectory)
        sandbox.defaults.set(try bookmark(custom), forKey: "folderBookmark")
        let a = sample("a", day: "2026-12-10"), b = sample("b")
        let service = ScriptedService(feed: [a, b])
        let store = sandbox.store(client: service)
        store.startWork()
        #expect(await store.applyNewest())
        let gone = custom.appending(path: a.fileName(uhd: true))
        try FileManager.default.removeItem(at: gone)
        service.failDownload(of: a, with: URLError(.notConnectedToInternet))

        store.resetFolder()
        await store.folderWork?.value
        #expect(sandbox.desktop.images["display-0"]?.lastPathComponent == gone.lastPathComponent)
        #expect(sandbox.desktop.images["display-0"]?.path.hasPrefix(sandbox.folder.path) == false)
        #expect(sandbox.desktop.images["display-1"]?.path == sandbox.file(b).path)
        #expect(store.applied?.id == a.id, "the main display still shows it")
    }

    @Test func onlyUnmountingTheSelectedVolumeSwitchesToTheFallback() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let disk = sandbox.directory.appending(path: "Disk", directoryHint: .isDirectory)
        let custom = disk.appending(path: "Images", directoryHint: .isDirectory)
        sandbox.defaults.set(try bookmark(custom), forKey: "folderBookmark")
        let store = sandbox.store(feed: [sample("a")])
        store.startWork()
        await store.waitForLibrary()
        func unmount(_ url: URL) {
            sandbox.system.workspace.post(
                name: NSWorkspace.didUnmountNotification, object: nil, userInfo: [NSWorkspace.volumeURLUserInfoKey: url])
        }
        unmount(sandbox.directory.appending(path: "Dis"))
        #expect(ImageRepository.isSameFolder(store.folder, custom))
        unmount(disk)
        #expect(store.folderWarning != nil && store.hasCustomFolder && ImageRepository.isSameFolder(store.folder, sandbox.folder))
        sandbox.system.post(NSWorkspace.didMountNotification)
        #expect(store.folderWarning == nil && ImageRepository.isSameFolder(store.folder, custom))
    }

    /// An image being set while the folder changes ends first: if it fails, the wallpaper still moves along.
    /// A move to a new folder that is still downloading, an image the user sets meanwhile, then another folder
    /// change: the user's image is set while the move waits – it is the user's, not the move's, so the second
    /// change doesn't put back the image it saw before.
    @Test func aFolderChangeDoesntUndoAnImageSetWhileAnEarlierMoveWaited() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let custom = sandbox.directory.appending(path: "Custom", directoryHint: .isDirectory)
        let other = sandbox.directory.appending(path: "Other", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        sandbox.defaults.set(try bookmark(custom), forKey: "folderBookmark")
        let (u, o) = (sample("u"), sample("o", day: "2026-12-08"))
        let service = ControlledService(feed: [u, o])
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        store.startWork()
        await store.refreshAndWait(force: true)
        store.select(offset: 1)
        store.applyCurrent()
        service.release(1)
        try #require(await eventually { sandbox.desktop.shown == [o.fileName(uhd: true)] })
        // Not in the old folder any more: the move has to download it
        try FileManager.default.removeItem(at: custom.appending(path: o.fileName(uhd: true)))

        store.resetFolder()
        try #require(await eventually { service.started == 2 }, "the move downloads o, held")
        store.select(offset: -1)
        store.applyCurrent()  // u, held
        try #require(await eventually { service.started == 3 })
        sandbox.system.panelAnswer = other
        await store.chooseFolder()  // sees o on the desktop
        service.release(3)
        try #require(await eventually { sandbox.desktop.shown == [u.fileName(uhd: true)] })
        service.release(2)  // the move ends without setting o
        await store.folderWork?.value
        #expect(sandbox.desktop.shown == [u.fileName(uhd: true)], "u stays")
    }

    @Test func aPictureSetInSystemSettingsWhileAMoveDownloadsStays() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let custom = sandbox.directory.appending(path: "Custom", directoryHint: .isDirectory)
        sandbox.defaults.set(try bookmark(custom), forKey: "folderBookmark")
        let o = sample("o")
        let service = ControlledService(feed: [o])
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        store.startWork()
        await store.refreshAndWait(force: true)
        store.applyCurrent()
        service.release(1)
        try #require(await eventually { sandbox.desktop.shown == [o.fileName(uhd: true)] })
        // Not in the old folder any more: the move has to download it
        try FileManager.default.removeItem(at: custom.appending(path: o.fileName(uhd: true)))
        let mine = sandbox.directory.appending(path: "holiday.jpg")
        try Data("mine".utf8).write(to: mine)

        store.resetFolder()
        try #require(await eventually { service.started == 2 }, "the move downloads o, held")
        sandbox.desktop.images["display-0"] = mine
        service.release(2)
        await store.folderWork?.value
        #expect(sandbox.desktop.images["display-0"] == mine)
    }

    @Test func aDisplayConnectedWhileAMoveDownloadsKeepsItsPicture() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let custom = sandbox.directory.appending(path: "Custom", directoryHint: .isDirectory)
        sandbox.defaults.set(try bookmark(custom), forKey: "folderBookmark")
        let o = sample("o")
        let service = ControlledService(feed: [o])
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        store.startWork()
        await store.refreshAndWait(force: true)
        store.applyCurrent()
        service.release(1)
        try #require(await eventually { sandbox.desktop.shown == [o.fileName(uhd: true)] })
        try FileManager.default.removeItem(at: custom.appending(path: o.fileName(uhd: true)))
        let mine = sandbox.directory.appending(path: "holiday.jpg")
        try Data("mine".utf8).write(to: mine)

        store.resetFolder()
        try #require(await eventually { service.started == 2 }, "the move downloads o, held")
        sandbox.desktop.setScreens(["Built-in Display", "Side"])
        sandbox.desktop.images["display-1"] = mine
        service.release(2)
        await store.folderWork?.value
        #expect(sandbox.desktop.images["display-1"] == mine)
        #expect(sandbox.desktop.images["display-0"]?.path.hasPrefix(sandbox.folder.path) == true, "the main display's image moved")
    }

    @Test func aPictureSetInSystemSettingsDuringAFolderChangeStays() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let custom = sandbox.directory.appending(path: "Custom", directoryHint: .isDirectory)
        sandbox.defaults.set(try bookmark(custom), forKey: "folderBookmark")
        let a = sample("a")
        let store = sandbox.store(feed: [a])
        await store.refreshAndWait(force: true)
        #expect(await store.applyNewest())
        let mine = sandbox.directory.appending(path: "holiday.jpg")
        try Data("mine".utf8).write(to: mine)

        store.resetFolder()
        sandbox.desktop.images["display-0"] = mine  // before the images have been copied
        await store.folderWork?.value
        #expect(sandbox.desktop.images["display-0"] == mine)
    }

    /// An image being set while the folder changes: if it gets onto the desktop it wins, if it fails the
    /// wallpaper moves along.
    @Test(arguments: [false, true])
    func anImageBeingSetWhileTheFolderChanges(succeeds: Bool) async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let custom = sandbox.directory.appending(path: "Custom", directoryHint: .isDirectory)
        sandbox.defaults.set(try bookmark(custom), forKey: "folderBookmark")
        let (x, o) = (sample("x"), sample("o", day: "2026-12-08"))
        let service = ControlledService(feed: [x, o])
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        store.startWork()
        await store.refreshAndWait(force: true)
        store.select(offset: 1)
        store.applyCurrent()
        service.release(1)
        try #require(await eventually { sandbox.desktop.images["display-0"]?.lastPathComponent == o.fileName(uhd: true) })

        store.select(offset: -1)
        store.applyCurrent()  // x, held
        try #require(await eventually { service.started == 2 })
        store.resetFolder()
        if succeeds {
            service.release(2)
            #expect(await eventually { sandbox.desktop.shown == [x.fileName(uhd: true)] && !store.isApplying })
            await store.folderWork?.value
            #expect(sandbox.desktop.shown == [x.fileName(uhd: true)], "not moved back to o")
        } else {
            service.fail(2)
            #expect(await eventually { sandbox.desktop.images["display-0"]?.path.hasPrefix(sandbox.folder.path) == true })
            #expect(sandbox.desktop.shown == [o.fileName(uhd: true)])
        }
    }

    /// With an image per display, the first is ready in the old folder while the second is still downloading.
    @Test func noScreenGetsAFileFromTheFolderInUseBefore() async throws {
        let sandbox = TestSandbox(defaults: ["perDisplay": true])
        defer { sandbox.remove() }
        sandbox.desktop.setScreens(["Main", "Side"])
        let custom = sandbox.directory.appending(path: "Custom", directoryHint: .isDirectory)
        sandbox.defaults.set(try bookmark(custom), forKey: "folderBookmark")
        let a = sample("a", day: "2026-12-10"), b = sample("b")
        let service = ControlledService(feed: [a, b])
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        store.startWork()
        let applying = Task { await store.applyNewest() }
        service.release(1)
        try #require(await eventually { service.started == 2 }, "a is in the old folder, b is held")

        store.resetFolder()
        service.release(2)
        #expect(await applying.value)
        await store.folderWork?.value
        #expect(sandbox.desktop.images["display-0"]?.path == sandbox.file(a).path)
        #expect(sandbox.desktop.images["display-1"]?.path == sandbox.file(b).path)
        #expect(store.prefs.string(.appliedPath) == sandbox.file(a).path)
        #expect(service.started == 2, "a was copied, not downloaded again")
    }

    /// The network is gone by then: the choice must not be lost with the old folder.
    @Test func aChoiceBeingDimmedWhileTheFolderChangesIsSetFromTheNewOne() async throws {
        let sandbox = TestSandbox(defaults: ["dimInDarkMode": true])
        defer { sandbox.remove() }
        let custom = sandbox.directory.appending(path: "Custom", directoryHint: .isDirectory)
        sandbox.defaults.set(try bookmark(custom), forKey: "folderBookmark")
        let a = sample("a")
        let service = ScriptedService(feed: [a], image: try testJPEG())
        let store = sandbox.store(client: service)
        store.startWork()
        await store.refreshAndWait(force: true)
        let gate = Gate()
        defer { gate.open() }
        let choice = Task {
            await FileTestSeams.$beforeDimming.withValue({ await gate.wait() }) { await store.applyNewest() }
        }
        try #require(await eventually { gate.isWaiting })

        service.failDownload(of: a, with: URLError(.notConnectedToInternet))
        store.resetFolder()
        gate.open()
        #expect(await choice.value)
        await store.folderWork?.value
        let dimmed = sandbox.folder.appending(path: Desktop.dimmedName(a.fileName(uhd: true)))
        #expect(sandbox.desktop.images["display-0"]?.path == dimmed.path)
        #expect(store.prefs.string(.appliedPath) == dimmed.path && store.errorMessage == nil)
    }

    @Test func aRotationThatListedTheFolderInUseBeforeIsDropped() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let custom = sandbox.directory.appending(path: "Custom", directoryHint: .isDirectory)
        sandbox.defaults.set(try bookmark(custom), forKey: "folderBookmark")
        let a = sample("a", day: "2026-12-10"), b = sample("b")
        let service = ScriptedService(feed: [a, b])
        let store = sandbox.store(client: service)
        store.startWork()
        #expect(await store.applyNewest())
        #expect(await store.ensureDownloaded(b) != nil)
        store.prefs.remove(.lastRotation)
        store.rotation = 60
        let rotate = try #require(sandbox.system.schedulers["rotate"])
        let gate = Gate()
        defer { gate.open() }
        let run = Task {
            await FileTestSeams.$afterFolderListing.withValue({ await gate.wait() }) { await rotate.run() }
        }
        try #require(await eventually { gate.isWaiting })

        store.resetFolder()
        gate.open()
        #expect(await run.value == .finished)
        await store.folderWork?.value
        #expect(service.downloads == [a.id, b.id], "b, which isn't in the new folder, isn't downloaded for it")
        #expect(sandbox.desktop.images["display-0"]?.path == sandbox.file(a).path, "the wallpaper moved along")
        #expect(sandbox.desktop.changes == 2, "set once and moved once, the rotation changed nothing")
    }

    @Test(arguments: [true, false])
    func anUnavailableFolderFallsBackAndIsTriedAgainOnMount(restart: Bool) async throws {
        // HD: a small test image stored as 4K would count as an old HD copy to replace
        let sandbox = TestSandbox(defaults: ["uhd": false])
        defer { sandbox.remove() }
        let custom = sandbox.directory.appending(path: "Volume", directoryHint: .isDirectory)
        let data = try bookmark(custom)
        sandbox.defaults.set(Data("not a bookmark".utf8), forKey: "folderBookmark")
        let service = ScriptedService(image: try testJPEG())
        let store = sandbox.store(client: service)
        store.startWork()
        #expect(store.folderWarning != nil && ImageRepository.isSameFolder(store.folder, sandbox.folder))
        let favorite = sample("offline")
        try #require(await store.addFavorite(favorite))
        let count = service.downloads.count
        service.failDownload(of: favorite, with: URLError(.notConnectedToInternet))

        // The volume is mounted (here: the bookmark works again)
        store.prefs.set(data, .folderBookmark)
        let active: WallpaperStore
        if restart {
            store.stop()
            active = sandbox.store(client: service)
            active.startWork()
        } else {
            active = store
            sandbox.system.post(NSWorkspace.didMountNotification)
        }
        #expect(await eventually { active.folderWarning == nil })
        #expect(ImageRepository.isSameFolder(active.folder, custom))
        let copy = try #require(await active.ensureDownloaded(favorite, anySize: true))
        #expect(ImageRepository.isSameFolder(copy.deletingLastPathComponent(), custom))
        #expect(service.downloads.count == count, "copied, not downloaded")
        #expect(sandbox.desktop.changes == 0)
        #expect(ImageRepository.isSameFolder(URL(filePath: "/a/b/"), URL(filePath: "/a/b")) && !ImageRepository.isSameFolder(nil, custom))
    }
}

@Suite @MainActor struct DimmingStoreTests {
    @Test func darkModeVariantsAreSetAndSwitchedBack() async throws {
        let sandbox = TestSandbox(defaults: ["dimInDarkMode": true])
        defer { sandbox.remove() }
        let a = sample("a")
        let store = sandbox.store(feed: [a], image: try testJPEG())
        #expect(await store.applyNewest())
        let jpeg = a.fileName(uhd: true), heic = Desktop.dimmedName(jpeg)
        #expect(sandbox.desktop.shown == [heic])
        #expect(store.applied?.id == a.id && store.isOnDesktop(a), "the variant counts as the image")
        let dimmed = sandbox.folder.appending(path: heic)
        #expect(
            store.ownedFiles.files[Desktop.canonicalPath(dimmed)] == Desktop.fileIdentity(dimmed),
            "Wallglobe's file, cleaned up like the others")

        // Shortcuts get the JPEG behind it
        let (image, file) = try await GetCurrentWallpaperIntent.run(store)
        #expect(try image.id == a.id && file.data == Data(contentsOf: sandbox.file(a)) && file.filename.hasSuffix(".jpg"))

        store.dimInDarkMode = false
        #expect(await eventually { sandbox.desktop.shown == [jpeg] })
        #expect(store.prefs.string(.appliedPath) == sandbox.file(a).path)
        store.dimInDarkMode = true
        #expect(await eventually { sandbox.desktop.shown == [heic] })
    }

    /// Off, held once it has found the undimmed files, then on again: the late one must not undo the last switch.
    @Test func onlyTheLastOfSeveralQuickDimmingSwitchesCounts() async throws {
        let sandbox = TestSandbox(defaults: ["dimInDarkMode": true])
        defer { sandbox.remove() }
        let a = sample("a")
        let store = sandbox.store(feed: [a], image: try testJPEG())
        #expect(await store.applyNewest())
        let dimmed = sandbox.folder.appending(path: Desktop.dimmedName(a.fileName(uhd: true)))
        final class Count { var started = 0, resumed = false }
        let count = Count(), gate = Gate()
        defer { gate.open() }
        store.beforeDimmingBookkeeping = {
            count.started += 1
            guard count.started == 1 else { return }
            await gate.wait()
            count.resumed = true
        }
        defer { store.beforeDimmingBookkeeping = nil }
        store.dimInDarkMode = false
        try #require(await eventually { gate.isWaiting })
        store.dimInDarkMode = true
        try #require(await eventually { count.started == 2 })
        let changes = sandbox.desktop.changes

        gate.open()
        try #require(await eventually { count.resumed })
        #expect(sandbox.desktop.shown == [dimmed.lastPathComponent] && sandbox.desktop.changes == changes)
        #expect(store.prefs.string(.appliedPath) == dimmed.path && store.prefs.screenFiles.isEmpty)
    }

    /// Dimming switched while an image is being set: whether that image gets onto the desktop or not, what
    /// is recorded is what is shown – otherwise the next Space switch brought back another image or variant.
    @Test(arguments: [true, false])
    func switchingDimmingWhileAnImageIsBeingSetRecordsWhatIsShown(setSucceeds: Bool) async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let (x, o) = (sample("x"), sample("o", day: "2026-12-08"))
        let service = ControlledService(feed: [x, o], image: try testJPEG())
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        store.startWork()
        await store.refreshAndWait(force: true)
        store.select(offset: 1)
        store.applyCurrent()
        service.release(1)
        try #require(await eventually { sandbox.desktop.shown == [o.fileName(uhd: true)] })

        store.select(offset: -1)
        store.applyCurrent()  // x, held
        try #require(await eventually { service.started == 2 })
        final class Count { var recorded = 0 }
        let count = Count()
        // x (still downloading) ends before the switch's bookkeeping: the order in which the switch could
        // otherwise record the previous image over it
        store.beforeDimmingBookkeeping = { [weak store] in
            count.recorded += 1
            _ = await eventually { store?.isApplying == false }
        }
        defer { store.beforeDimmingBookkeeping = nil }
        store.dimInDarkMode = true
        try #require(await eventually { count.recorded == 1 }, "the switch doesn't wait for x's download")
        if setSucceeds { service.release(2) } else { service.fail(2) }

        let shown = Desktop.dimmedName((setSucceeds ? x : o).fileName(uhd: true))
        let path = sandbox.folder.appending(path: shown).path
        #expect(await eventually { sandbox.desktop.shown == [shown] && store.prefs.string(.appliedPath) == path })
        store.rotation = 60  // Wallglobe manages the wallpaper: new Spaces get its image
        // A new Space, still showing the default picture
        sandbox.desktop.images["display-0"] = URL(filePath: "/System/Library/CoreServices/DefaultDesktop.heic")
        sandbox.system.post(NSWorkspace.activeSpaceDidChangeNotification)
        #expect(await eventually { sandbox.desktop.shown == [shown] }, "a Space switch gets it")
    }

    /// An image set on one display while dimming is switched: the other display's variant is recorded, too.
    @Test func switchingDimmingWhileAnImageIsSetOnOneDisplayRecordsBoth() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        sandbox.desktop.setScreens(["Main", "Side"])
        let (x, o) = (sample("x"), sample("o", day: "2026-12-08"))
        let service = ControlledService(feed: [x, o], image: try testJPEG())
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        store.startWork()
        await store.refreshAndWait(force: true)
        store.select(offset: 1)
        store.applyCurrent()
        service.release(1)
        try #require(await eventually { sandbox.desktop.shown == [o.fileName(uhd: true), o.fileName(uhd: true)] })

        store.select(offset: -1)
        store.applyCurrent(onDisplay: try #require(store.displays.last))  // x, held
        try #require(await eventually { service.started == 2 })
        final class Count { var recorded = 0 }
        let count = Count()
        store.beforeDimmingBookkeeping = { [weak store] in
            count.recorded += 1
            _ = await eventually { store?.isApplying == false }
        }
        defer { store.beforeDimmingBookkeeping = nil }
        store.dimInDarkMode = true
        try #require(await eventually { count.recorded == 1 })
        service.release(2)

        let (od, xd) = (Desktop.dimmedName(o.fileName(uhd: true)), Desktop.dimmedName(x.fileName(uhd: true)))
        #expect(await eventually { sandbox.desktop.shown == [od, xd] })
        // The main display's image stands for all displays without an entry of their own
        #expect(await eventually { store.prefs.string(.appliedPath) == sandbox.folder.appending(path: od).path })
        #expect(store.prefs.screenFiles == ["display-1": sandbox.folder.appending(path: xd).path])
    }

    @Test func anImageThatCantBeDimmedIsSetAsItIs() async throws {
        let sandbox = TestSandbox(defaults: ["dimInDarkMode": true])
        defer { sandbox.remove() }
        let a = sample("a")
        let store = sandbox.store(feed: [a], image: Data("not a JPEG".utf8))
        #expect(await store.applyNewest())
        #expect(sandbox.desktop.shown == [a.fileName(uhd: true)])
    }

    @Test func someoneElsesFileUnderTheVariantsNameIsNeverUsed() async throws {
        let sandbox = TestSandbox(defaults: ["dimInDarkMode": true])
        defer { sandbox.remove() }
        let a = sample("a")
        try FileManager.default.createDirectory(at: sandbox.folder, withIntermediateDirectories: true)
        let foreign = sandbox.folder.appending(path: Desktop.dimmedName(a.fileName(uhd: true)))
        try Data("theirs".utf8).write(to: foreign)
        let store = sandbox.store(feed: [a], image: try testJPEG())
        #expect(await store.applyNewest())
        #expect(sandbox.desktop.shown == [a.fileName(uhd: true)], "the plain image instead")
        #expect(try Data(contentsOf: foreign) == Data("theirs".utf8))
    }
}

@Suite @MainActor struct GalleryStoreTests {
    /// Further back than the feed: what is in the folder, of this source only, newest first and without a request.
    @Test func browsingBackContinuesWithDownloadedImages() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let new = sample("new"), older = sample("older", day: "2026-11-02"), oldest = sample("oldest", day: "2026-11-01")
        let service = ScriptedService(feed: [new])
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        for image in [oldest, older] { try #require(await store.ensureDownloaded(image) != nil) }
        let downloads = service.downloads.count
        let gone = sample("gone", day: "2026-11-03"), other = sample("other", day: "2026-11-04", source: .spotlight)
        try FileManager.default.copyItem(at: sandbox.file(older), to: sandbox.file(other))
        store.library.archive = [other, gone, new, older, oldest]

        store.menuOpened()
        await store.olderTask?.value
        #expect(store.gallery.map(\.id) == [new.id, older.id, oldest.id])
        #expect(store.current?.id == new.id && store.history.map(\.id) == [new.id])
        store.select(offset: 1)
        #expect(store.current?.id == older.id && store.canShowOlder)

        // A new image arrives while an older one is selected
        let next = sample("next", day: "2026-12-20")
        service.setFeed([next, new], market: store.market)
        await store.refreshAndWait(force: true)
        await store.olderTask?.value
        #expect(store.gallery.map(\.id) == [next.id, new.id, older.id, oldest.id] && store.current?.id == older.id)
        #expect(service.downloads.count - downloads <= 1, "at most the image of the day")
    }

    /// Bing's ids differ per region for the same photo; its Spotlight counterpart is another image.
    @Test func aPhotoOfSeveralRegionsIsShownOnce() async throws {
        let sandbox = TestSandbox(defaults: ["market": "de-DE"])
        defer { sandbox.remove() }
        func image(_ name: String, _ market: String, day: String = "2026-11-01", source: Source = .bing) -> Wallpaper {
            let url = URL(string: "https://www.bing.com/th?id=OHR.\(name)_\(market)1_UHD.jpg")!
            return Wallpaper(
                source: source, id: "\(source.rawValue)-OHR.\(name)_\(market)1", name: name, title: market, caption: "", credit: nil,
                infoURL: nil, day: day, uhdURL: url, hdURL: url, thumbnailURL: nil)
        }
        let new = image("New", "DE-DE", day: "2026-12-10")
        let older = [
            image("New", "EN-US", day: "2026-12-10"), image("Temple", "EN-US"), image("Temple", "DE-DE"), image("Temple", "FR-FR"),
            image("Temple", "EN-US", day: "2026-10-01"), image("Deer", "FR-FR", day: "2026-09-02"),
            image("Deer", "EN-US", day: "2026-09-02"),
        ]
        let store = sandbox.store(feed: [new])
        await store.refreshAndWait(force: true)
        for image in [new] + older { try #require(await store.ensureDownloaded(image) != nil) }
        #expect(await store.setFavorite(older[6], true))
        store.library.archive = [new] + older
        store.menuOpened()
        await store.olderTask?.value
        let expected = [new.id, older[2].id, older[6].id]
        #expect(store.gallery.map(\.id) == expected, "the current region's version, else the favorite")
        #expect(await store.pool(.downloaded).map(\.id) == expected)
        #expect(store.randomPool(downloaded: older).filter { $0.name == "Temple" && $0.day == "2026-11-01" }.map(\.id) == [older[2].id])
        #expect(store.favorites.map(\.id) == [older[6].id])

        let lakes = ["1", "2"].map { image("image", $0, source: .spotlight) }
        #expect(Plan.onePerPhoto(lakes) { _ in 0 } == lakes, "Spotlight images without a title share their name")
    }

    /// China had this photo a day later than Germany, whose images are in the folder.
    @Test func anotherRegionsDaysDontMixIntoTheList() async throws {
        let sandbox = TestSandbox(defaults: ["market": "de-DE"])
        defer { sandbox.remove() }
        func image(_ name: String, _ market: String, _ day: Int) -> Wallpaper {
            sample("\(name)_\(market)", day: "2026-12-\(day)", photo: name)
        }
        let german = [image("Snow", "DE-DE", 22), image("Bridge", "DE-DE", 21), image("Train", "DE-DE", 17), image("Alps", "DE-DE", 16)]
        let chinese = [image("Bridge", "ZH-CN", 22), image("Banff", "ZH-CN", 21), image("Train", "ZH-CN", 18)]
        let service = ScriptedService(feed: german)
        service.setFeed(chinese, market: "zh-CN")
        let store = sandbox.store(client: service)
        await store.refreshAndWait()
        for image in german { try #require(await store.ensureDownloaded(image) != nil) }
        store.library.archive = german
        store.market = "zh-CN"
        await store.refreshAndWait()
        store.menuOpened()
        await store.olderTask?.value
        #expect(store.gallery == chinese + [german[3]])

        // The same photo, whatever the region
        #expect(await store.setFavorite(chinese[0], true))
        store.applyCurrent()
        try #require(await eventually { store.isOnDesktop(chinese[0]) && !store.isApplying })
        #expect(store.isFavorite(german[1]) && store.isOnDesktop(german[1]) && !store.isShown(german[0]))
        store.toggleFavorite(german[1])
        #expect(store.favorites.isEmpty)
    }

    /// The region was last chosen days ago: its stored list comes first, then the feed.
    @Test(arguments: [false, true])
    func aSwitchedFeedStartsAtItsNewestImage(browses: Bool) async throws {
        let sandbox = TestSandbox(defaults: ["market": "de-DE"])
        defer { sandbox.remove() }
        let old = [sample("y", day: "2026-12-05"), sample("z", day: "2026-12-04")]
        sandbox.library.saveHistory(old, source: .bing, market: "en-IN")
        let gate = Gate(), service = ScriptedService(feed: [sample("x", day: "2026-12-11")] + old, fetchGate: gate)
        defer { gate.open() }
        let store = sandbox.store(client: service)
        store.market = "en-IN"
        try #require(await eventually { store.gallery == old })
        if browses { store.select(offset: 1) }
        gate.open()
        await store.refreshAndWait()
        #expect(store.gallery.count == 3 && store.current?.name == (browses ? "z" : "x"))
    }

    @Test func storedSpotlightImagesThatCameAgainGetTheirDay() async throws {
        let sandbox = TestSandbox(defaults: ["source": "spotlight"])
        defer { sandbox.remove() }
        let days = ["2026-12-24", "2026-12-12", "2026-12-24", "2026-12-11", "2026-12-23", "2026-12-12"]
        let stored = days.enumerated().map { spotlightSample("s\($0.offset)", day: $0.element) }
        let store = sandbox.store()
        sandbox.library.saveHistory(stored, source: .spotlight, market: "fr-FR")
        store.market = "fr-FR"
        try #require(await eventually { store.history.count == days.count })
        #expect(store.history.map(\.day) == days, "the files keep their names")
        #expect(store.history.map(\.returnedDay) == [nil, "2026-12-24", nil, "2026-12-23", nil, nil])
    }

    /// Spotlight has other images for every request: they are there to browse.
    @Test func refreshingSpotlightAgainShowsNewImagesButLeavesTheDesktopAlone() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true, "source": "spotlight"])
        defer { sandbox.remove() }
        let today = WallpaperClient.today()
        let service = ScriptedService(feed: [spotlightSample("s1", day: today)])
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        let shown = sandbox.desktop.shown
        try #require(shown == [service.feed[0].fileName(uhd: true)])
        service.feed = [spotlightSample("s2", day: today)]
        await store.refreshAndWait(force: true)
        #expect(sandbox.desktop.shown == shown && store.current?.name == "s2")
        store.select(offset: 1)
        service.feed = [spotlightSample("s3", day: today)]
        await store.refreshAndWait(force: true)
        #expect(sandbox.desktop.shown == shown && store.current?.name == "s1" && store.index == 2)
    }

    /// Switched to Spotlight yesterday without a network. Today's image can't be downloaded; the user refreshes.
    @Test func refreshingStillSetsAnImageThatCouldntBeDownloaded() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        let today = WallpaperClient.today(), service = ScriptedService(feed: [sample("bing")])
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        try #require(sandbox.desktop.changes == 1)
        service.fetchError = URLError(.notConnectedToInternet)
        store.source = .spotlight
        await store.refreshAndWait()
        store.prefs.set(Date.now.addingTimeInterval(-26 * 60 * 60), .feedSwitched)
        service.fetchError = nil
        service.feed = [spotlightSample("s1", day: today)]
        service.failDownload(of: service.feed[0], with: URLError(.dataNotAllowed))
        await store.refreshAndWait(force: true)
        try #require(sandbox.desktop.changes == 1)
        service.feed = [spotlightSample("s2", day: today)]
        await store.refreshAndWait(force: true)
        #expect(sandbox.desktop.shown == [service.feed[0].fileName(uhd: true)])
    }

    /// Back in Spotlight after another feed's image was set: its list of today has nothing new for the desktop, unless an
    /// image was still to be set when it was left.
    @Test(arguments: [false, true])
    func comingBackToSpotlightAsksForNothingNew(outstanding: Bool) async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true, "source": "spotlight"])
        defer { sandbox.remove() }
        let old = spotlightSample("old", day: "2026-12-01"), image = spotlightSample("s1", day: WallpaperClient.today())
        let bing = sample("bing"), service = ScriptedService(feed: [old])
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        store.prefs.recordCheck(.now.addingTimeInterval(-26 * 60 * 60), source: .spotlight, market: store.market)
        service.feed = [image]
        if outstanding { service.failDownload(of: image, with: URLError(.timedOut)) }
        await store.refreshAndWait(force: true)
        try #require(sandbox.desktop.shown == [(outstanding ? old : image).fileName(uhd: true)])
        service.failDownload(of: image, with: nil)
        service.feed = [bing]
        store.source = .bing
        await store.refreshAndWait()
        if !outstanding { #expect(await store.applyNewest()) }
        let fetches = service.fetches
        store.source = .spotlight
        await store.refreshAndWait()
        #expect(service.fetches == fetches && store.history.first == image)
        #expect(sandbox.desktop.shown == [(outstanding ? image : bing).fileName(uhd: true)])
    }

    /// The user set another feed's image and goes back without a network: that isn't a reason to change it, also later.
    @Test(arguments: [false, true])
    func comingBackToBingOfflineLeavesTheDesktopAlone(restart: Bool) async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true, "market": "de-DE"])
        defer { sandbox.remove() }
        let image = bingSample("today", published: Date.now.addingTimeInterval(-3600))
        let service = ScriptedService(feed: [image])
        service.setFeed([bingSample("other", published: Date.now.addingTimeInterval(-3600))], market: "en-US")
        var store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        store.market = "en-US"
        await store.refreshAndWait()
        #expect(await store.applyNewest())
        let shown = sandbox.desktop.shown, changes = sandbox.desktop.changes
        service.fetchError = URLError(.notConnectedToInternet)
        store.market = "de-DE"
        await store.refreshAndWait()
        service.fetchError = nil
        if restart {
            store.stop()
            store = sandbox.store(client: service)
        }
        store.refresh(force: !restart, automatic: true)  // forced as by the network coming back
        await store.refreshAndWait(automatic: true)
        #expect(store.history == [image] && sandbox.desktop.shown == shown && sandbox.desktop.changes == changes)

        // The next image is new
        let next = bingSample("next", day: "2026-12-10", published: Date.now)
        service.feed = [next, image]
        await store.refreshAndWait(force: true)
        #expect(sandbox.desktop.shown == [next.fileName(uhd: true)])
    }

    /// Today's list didn't reach the disk. Back in Spotlight it is fetched again; whether today's image was set decides.
    @Test(arguments: [false, true])
    func aSpotlightListThatCouldntBeSavedNeitherChangesNorLosesTheImageOfTheDay(outstanding: Bool) async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true, "source": "spotlight", "market": "de-DE"])
        defer { sandbox.remove() }
        let today = WallpaperClient.today(), old = spotlightSample("old", day: "2026-12-01"), s1 = spotlightSample("s1", day: today)
        let service = ScriptedService(feed: [old])
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        store.prefs.recordCheck(.now.addingTimeInterval(-26 * 60 * 60), source: .spotlight, market: store.market)
        service.feed = [s1]
        if outstanding { service.failDownload(of: s1, with: URLError(.timedOut)) }
        await store.refreshAndWait(force: true)
        let shown = sandbox.desktop.shown
        service.feed = [sample("bing")]
        store.source = .bing
        await store.refreshAndWait()
        sandbox.library.saveHistory([old], source: .spotlight, market: "de-DE")
        service.feed = [spotlightSample("s2", day: today)]
        store.source = .spotlight
        await store.refreshAndWait()
        #expect(store.history.first?.name == "s2")
        #expect(sandbox.desktop.shown == (outstanding ? [service.feed[0].fileName(uhd: true)] : shown))
    }

    /// The list of today couldn't be saved. The user sets an image while the older one is loaded and the network is away.
    @Test func aChoiceMadeWithAnOlderSpotlightListStays() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true, "source": "spotlight", "market": "de-DE"])
        defer { sandbox.remove() }
        let today = WallpaperClient.today(), old = spotlightSample("old", day: "2026-12-01")
        let service = ScriptedService(feed: [spotlightSample("s1", day: today)])
        let first = sandbox.store(client: service)
        await first.refreshAndWait(force: true)
        first.stop()
        sandbox.library.saveHistory([old], source: .spotlight, market: "de-DE")
        let store = sandbox.store(client: service)
        service.fetchError = URLError(.notConnectedToInternet)
        store.prefs.remove(.lastAttempt)
        await store.refreshAndWait(automatic: true)
        #expect(await store.ensureDownloaded(old) != nil)
        store.applyCurrent()
        try #require(await eventually { sandbox.desktop.shown == [old.fileName(uhd: true)] && !store.isApplying })
        service.fetchError = nil
        service.feed = [spotlightSample("s2", day: today)]
        await store.refreshAndWait(automatic: true)
        #expect(store.history.first?.name == "s2" && sandbox.desktop.shown == [old.fileName(uhd: true)])
    }

    /// Switched to Spotlight without a network. The next day's image can't be downloaded; the user looks at Bing and back.
    @Test func anImageStillToBeSetSurvivesALookAtAnotherFeed() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        let bing = sample("bing"), image = spotlightSample("s1", day: WallpaperClient.today()), service = ScriptedService(feed: [bing])
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        service.fetchError = URLError(.notConnectedToInternet)
        store.source = .spotlight
        await store.refreshAndWait()
        store.prefs.set(Date.now.addingTimeInterval(-26 * 60 * 60), .feedSwitched)
        service.fetchError = nil
        service.feed = [image]
        service.failDownload(of: image, with: URLError(.timedOut))
        await store.refreshAndWait(automatic: true)
        service.feed = [bing]
        store.source = .bing
        await store.refreshAndWait()
        service.failDownload(of: image, with: nil)
        try #require(sandbox.desktop.shown == [bing.fileName(uhd: true)])
        store.source = .spotlight
        await store.refreshAndWait()
        #expect(sandbox.desktop.shown == [image.fileName(uhd: true)])
    }

    @Test func anErrorOfTheFeedBeforeGoesWithTheSwitch() async throws {
        let sandbox = TestSandbox(defaults: ["source": "spotlight"])
        defer { sandbox.remove() }
        let service = ScriptedService(feed: [spotlightSample("s1", day: WallpaperClient.today())])
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        service.fetchError = URLError(.badServerResponse)
        store.source = .bing
        await store.refreshAndWait()
        try #require(store.errorMessage != nil)
        store.source = .spotlight
        await store.refreshAndWait()
        #expect(store.errorMessage == nil && store.history.count == 1)
    }

    /// A shortcut's check is running, or waits for another, when the user switches the feed.
    @Test(arguments: [false, true])
    func aShortcutGetsTheResultOfTheCheckThatReplacedItsOwn(waiting: Bool) async throws {
        for failure in [nil, URLError(.badServerResponse)] {
            let sandbox = TestSandbox(defaults: ["market": "de-DE"])
            defer { sandbox.remove() }
            let gate = Gate(), service = ScriptedService(feed: [sample("a")], fetchGate: gate)
            defer { gate.open() }
            let store = sandbox.store(client: service)
            if waiting {
                store.refresh(force: true)
                try #require(await eventually { service.fetches == 1 })
            }
            let shortcut = Task { try await store.checkForNewImages() }
            try #require(await eventually { service.fetches == 1 })
            await Task.yield()
            service.fetchError = failure
            store.market = "en-GB"
            store.market = "en-US"
            gate.open()
            let result = await shortcut.result
            #expect(((try? result.get()) != nil) == (failure == nil))
        }
    }

    /// While an image for all displays loads, one of them is unplugged and connected again.
    @Test(arguments: [false, true])
    func aDisplayUnpluggedWhileAnImageLoadsGetsItWhenItIsBack(inTime: Bool) async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        sandbox.desktop.setScreens(["Main", "Side"])
        let a = sample("a", day: "2026-12-10"), b = sample("b"), service = ControlledService(feed: [a, b])
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        store.startWork()
        service.release(1)
        let first = a.fileName(uhd: true), second = b.fileName(uhd: true)
        try #require(await eventually { sandbox.desktop.shown == [first, first] && !store.busy })
        store.select(offset: 1)
        store.applyCurrent()
        try #require(await eventually { service.started == 2 })
        func connect(_ names: [String]) {
            sandbox.desktop.setScreens(names)
            sandbox.system.app.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        }
        connect(["Main"])
        if inTime { connect(["Main", "Side"]) }
        service.release(2)
        try #require(await eventually { sandbox.desktop.shown.first == second && !store.isApplying })
        if !inTime { connect(["Main", "Side"]) }
        #expect(await eventually { sandbox.desktop.shown == [second, second] })
        #expect(await eventually { store.images.isIdle })
    }

    @Test func anotherFolderHasItsOwnOlderImages() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let custom = sandbox.directory.appending(path: "Custom", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        let new = sample("new"), older = sample("older", day: "2026-11-02")
        let store = sandbox.store(feed: [new])
        await store.refreshAndWait(force: true)
        try #require(await store.ensureDownloaded(older) != nil)
        store.library.archive = [new, older]
        store.menuOpened()
        await store.olderTask?.value
        store.select(offset: 1)
        try #require(store.current?.id == older.id)
        sandbox.system.panelAnswer = custom
        await store.chooseFolder()
        await store.folderWork?.value
        await store.olderTask?.value
        #expect(store.gallery.map(\.id) == [new.id] && store.current?.id == new.id)
    }

    @Test func removingAFavoriteWhileBrowsingThemKeepsTheImageShown() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let store = sandbox.store()
        for name in ["c", "b", "a"] { #expect(await store.setFavorite(sample(name), true)) }
        store.collection = .favorites
        store.select(offset: 2)
        #expect(store.current?.name == "c")
        store.toggleFavorite(sample("a"))
        #expect(store.current?.name == "c" && store.gallery.map(\.name) == ["b", "c"])
        #expect(!store.canShowOlder && store.canShowNewer)
    }
}

@Suite @MainActor struct PreviewTests {
    @Test func reopeningTheGalleryTracksAnImageStillNeededElsewhere() async throws {
        let sandbox = TestSandbox(defaults: ["source": "spotlight"])
        defer { sandbox.remove() }
        let image = spotlightSample("shared", day: "2026-12-10")
        let service = ControlledService(feed: [image], image: try testJPEG())
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        let other = Task { await store.ensureDownloaded(image) }
        try #require(await eventually { service.started == 1 })
        let preview = Task { await store.preview(for: image, download: true) }
        try #require(await eventually { store.isLoadingPreviewDownload(image) })
        preview.cancel()
        await preview.value
        store.menuClosed()
        store.menuOpened()
        await store.preview(for: image)
        #expect(store.isLoadingPreviewDownload(image) && !store.needsPreviewDownload(image))
        service.release(1)
        try #require(await other.value != nil)
        await store.preview(for: image)
        #expect(store.previews[image.id] != nil && service.started == 1)
    }

    @Test func previewsAreKeptForTheCurrentImageAndItsNeighboursOnly() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let images = (0..<4).map { bingSample("p\($0)", day: "2026-12-0\(9 - $0)") }
        let service = ScriptedService(feed: images, image: try testJPEG())
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)

        await store.preview(for: images[0])
        await store.preview(for: images[1])
        await store.preview(for: images[3])
        #expect(Set(store.previews.keys) == [images[0].id, images[1].id], "too far away to keep")
        store.select(offset: 2)
        await store.preview(for: images[3])
        #expect(Set(store.previews.keys) == [images[1].id, images[3].id])
        store.menuClosed()
        #expect(Array(store.previews.keys) == [], "the current one has none yet")
        await store.preview(for: images[2])
        store.menuClosed()
        #expect(Array(store.previews.keys) == [images[2].id], "the current one is kept for the next opening")

        service.image = Data("not an image".utf8)
        await store.preview(for: images[1])
        #expect(store.failedPreviews == [images[1].id])
    }

    @Test func aSpotlightPreviewIsTheFullImageAndIsNotDownloadedTwice() async throws {
        let sandbox = TestSandbox(defaults: ["source": "spotlight"])
        defer { sandbox.remove() }
        let lake = spotlightSample("lake", day: "2026-12-10")
        let service = ScriptedService(feed: [lake], image: try testJPEG())
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)

        await store.preview(for: lake)
        #expect(store.needsPreviewDownload(lake) && service.downloads.isEmpty)
        // As on an expensive connection: offered instead
        service.failDownload(of: lake, with: URLError(.dataNotAllowed))
        await store.loadMissingPreview(for: lake)
        #expect(store.needsPreviewDownload(lake) && store.failedPreviews.isEmpty && store.errorMessage == nil)
        service.failDownload(of: lake, with: nil)
        await store.loadMissingPreview(for: lake)
        #expect(store.previews[lake.id] != nil && !store.needsPreviewDownload(lake) && !store.isLoadingPreviewDownload(lake))
        #expect(await store.applyNewest())
        #expect(service.downloads == [lake.id, lake.id])
    }
}

@Suite @MainActor struct CleanupTests {
    @Test func anImageOnTheDesktopIsNeverDeleted() async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let a = sample("a"), other = sample("other", day: "2026-11-01")
        let service = ScriptedService(feed: [a])
        let store = sandbox.store(client: service)
        #expect(await store.applyNewest())
        #expect(await store.addFavorite(other))
        store.toggleFavorite(other)

        // The feed moves on: the image on screen is in no list any more
        service.feed = [sample("b", day: "2026-12-10")]
        await store.refreshAndWait(force: true)
        await store.cleanUpAndWait()
        #expect(FileManager.default.fileExists(atPath: sandbox.file(a).path), "still on the desktop")
        #expect(!FileManager.default.fileExists(atPath: sandbox.file(other).path))
        #expect(store.ownedFiles.files.keys.sorted() == [Desktop.canonicalPath(sandbox.file(a))])

        // Switching the archive on keeps everything from then on
        store.retention = .always
        await store.cleanUpAndWait()
        #expect(FileManager.default.fileExists(atPath: sandbox.file(a).path))
    }

    @Test func aFolderInPlaceOfADownloadedImageIsLeftAloneAndForgotten() async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let favorite = sample("fav")
        let store = sandbox.store()
        #expect(await store.addFavorite(favorite))
        let file = sandbox.file(favorite)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        try Data("theirs".utf8).write(to: file.appending(path: "notes.txt"))

        store.toggleFavorite(favorite)
        await store.cleanUpAndWait()
        #expect(FileManager.default.fileExists(atPath: file.appending(path: "notes.txt").path))
        #expect(store.ownedFiles.files.isEmpty, "no longer Wallglobe's")
    }

    @Test func aDownloadDoesNotTakeOverSomeoneElsesFile() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let a = sample("a")
        try FileManager.default.createDirectory(
            at: sandbox.folder.appending(path: a.fileName(uhd: true)), withIntermediateDirectories: true)
        let store = sandbox.store(feed: [a])
        #expect(await !store.applyNewest(), "a folder under that name is neither used nor replaced")
        #expect(store.ownedFiles.files.isEmpty && sandbox.desktop.changes == 0)
    }
}

@Suite @MainActor struct ShortcutTests {
    @Test func addingAnExistingDownloadReportsADiskWriteFailure() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let image = sample("local")
        let store = sandbox.store(feed: [image])
        try #require(await store.applyNewest())
        let file = store.library.directory.appending(path: Library.favoritesName)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        await #expect(throws: WallglobeError.self) { try await FavoriteCurrentWallpaperIntent.run(store) }
        #expect(store.isFavorite(image) && store.saveWarning != nil)
        try FileManager.default.removeItem(at: file)
        try await FavoriteCurrentWallpaperIntent.run(store)
        #expect(sandbox.library.favorites == [image])
    }

    func error(_ run: () async throws -> Void) async -> WallglobeError? {
        do {
            try await run()
            return nil
        } catch { return error as? WallglobeError }
    }

    @Test func theImageOfTheDayAndRandomReportWhatWentWrong() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let service = ScriptedService()
        let store = sandbox.store(client: service)
        guard case .failed = await error({ try await SetImageOfTheDayIntent.run(store) }) else { Issue.record("no error"); return }
        guard case .noImages = await error({ try await SetRandomWallpaperIntent.run(store) }) else { Issue.record("no error"); return }

        service.feed = [sample("a")]
        try await SetImageOfTheDayIntent.run(store)
        #expect(sandbox.desktop.shown == [sample("a").fileName(uhd: true)])
    }

    @Test func theDailyShortcutRefreshesADueHistoryAndKeepsAnOfflineFallback() async throws {
        let sandbox = TestSandbox(defaults: ["market": "de-DE"])
        defer { sandbox.remove() }
        let old = bingSample("old", published: Date.now.addingTimeInterval(-90_000))
        let current = bingSample("current", published: Date.now.addingTimeInterval(-600))
        sandbox.library.saveHistory([old], source: .bing, market: "de-DE")
        let service = ScriptedService(feed: [current])
        let store = sandbox.store(client: service)
        store.prefs.recordCheck(Date.now.addingTimeInterval(-86_400), source: store.source, market: store.market)
        try await SetImageOfTheDayIntent.run(store)
        #expect(store.applied?.id == current.id && service.fetches == 1)
        try await SetImageOfTheDayIntent.run(store)
        #expect(service.fetches == 1)
        service.fetchError = URLError(.notConnectedToInternet)
        store.prefs.remove(.feedChecks)
        try await SetImageOfTheDayIntent.run(store)
        #expect(service.fetches == 2 && service.lastFetchWasAutomatic && store.applied?.id == current.id)
    }

    @Test func aCancelledRefreshShortcutCannotStartAnAutomaticApply() async throws {
        let sandbox = TestSandbox(defaults: ["autoChange": true])
        defer { sandbox.remove() }
        let gate = Gate()
        defer { gate.open() }
        let service = ScriptedService(feed: [sample("a")], fetchGate: gate)
        let store = sandbox.store(client: service)
        let check = Task { try await RefreshIntent.run(store) }
        try #require(await eventually { gate.isWaiting })
        check.cancel()
        gate.open()
        await #expect(throws: CancellationError.self) { try await check.value }
        #expect(sandbox.desktop.changes == 0 && service.downloads.isEmpty)
    }

    @Test func aRefreshCancelledDuringItsRotationCannotChangeTheDesktop() async throws {
        let sandbox = TestSandbox(defaults: ["rotation": 60])
        defer { sandbox.remove() }
        let service = ControlledService(feed: [sample("rotate")])
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        await store.waitForLibrary()
        let check = Task { try await RefreshIntent.run(store) }
        try #require(await eventually { service.started == 1 })
        check.cancel()
        try #require(await eventually { !store.isApplying && service.cancelled == 1 })
        service.release(1)
        await #expect(throws: CancellationError.self) { try await check.value }
        #expect(sandbox.desktop.changes == 0 && store.prefs.date(.lastRotation) == nil)
    }

    @Test func cancellingTheLastShortcutReleasesTheMenuBeforeTheTransferReturns() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let service = ControlledService(feed: [sample("slow")])
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        let daily = Task { await store.applyNewest() }
        try #require(await eventually { service.started == 1 && store.isApplying })
        daily.cancel()
        try #require(await eventually { !store.isApplying && service.cancelled == 1 })
        #expect(await !daily.value)
        #expect(sandbox.desktop.changes == 0)
    }

    @Test(arguments: [true, false])
    func interruptionWhileDownloadingLeavesTheDesktopUntouched(cancel: Bool) async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let service = ControlledService(feed: [sample("a")])
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        store.startWork()
        let daily = Task { await store.applyNewest() }
        try #require(await eventually { service.started == 1 })
        if cancel { daily.cancel() } else { sandbox.system.post(NSWorkspace.sessionDidResignActiveNotification) }
        service.release(1)
        #expect(await !daily.value)
        #expect(sandbox.desktop.changes == 0)
    }

    @Test func aDailyShortcutUsesTheWholeAssignmentEvenWhenRotationIsDue() async throws {
        let sandbox = TestSandbox(defaults: ["perDisplay": true, "rotation": 60, "rotationPool": "favorites"])
        defer { sandbox.remove() }
        sandbox.desktop.setScreens(["Main", "Side"])
        let a = sample("a"), b = sample("b", day: "2026-12-08")
        try sandbox.download(a)
        sandbox.library.favorites = [a]
        let store = sandbox.store(feed: [a, b])
        try await SetImageOfTheDayIntent.run(store)
        #expect(sandbox.desktop.shown == [a.fileName(uhd: true), b.fileName(uhd: true)])
    }

    @Test func aRefreshShortcutDoesNotWaitForUnrelatedFavorites() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let gate = Gate(), returned = Flag()
        defer { gate.open() }
        sandbox.library.favorites = [sample("missing")]
        let service = ScriptedService(feed: [sample("daily")], backgroundGate: gate)
        let store = sandbox.store(client: service)
        let check = Task {
            try await RefreshIntent.run(store)
            returned.set()
        }
        try #require(await eventually { gate.isWaiting })
        #expect(await eventually { returned.isSet })
        gate.open()
        try await check.value
    }

    @Test func rotationCannotEraseTheRefreshIntentsFailure() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let a = sample("a")
        let service = ScriptedService(feed: [a])
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        try sandbox.download(a)
        store.rotation = 60
        service.fetchError = URLError(.badServerResponse)
        guard case .message = await error({ try await RefreshIntent.run(store) }) else { Issue.record("no error"); return }
        #expect(store.applied?.id == a.id && service.fetches == 2)
    }

    @Test func checkingNowShowsTheReason() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let service = ScriptedService()
        service.fetchError = URLError(.badServerResponse)
        let store = sandbox.store(client: service)
        guard case .message(let text) = await error({ try await RefreshIntent.run(store) }) else { Issue.record("no error"); return }
        #expect(text.hasPrefix("Refresh"))
        service.fetchError = nil
        service.feed = [sample("a")]
        try await RefreshIntent.run(store)
        #expect(store.history.count == 1)
    }

    @Test func onlyAWallglobeImageOnScreenCanBeFavoritedOrFetched() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let a = sample("a")
        let store = sandbox.store(feed: [a])
        guard case .noWallpaper = await error({ try await FavoriteCurrentWallpaperIntent.run(store) }) else {
            Issue.record("no error")
            return
        }
        guard case .noWallpaper = await error({ _ = try await GetCurrentWallpaperIntent.run(store) }) else {
            Issue.record("no error")
            return
        }

        #expect(await store.applyNewest())
        try await FavoriteCurrentWallpaperIntent.run(store)
        #expect(store.favorites.map(\.id) == [a.id])
        let (image, file) = try await GetCurrentWallpaperIntent.run(store)
        #expect(try image.id == a.id && file.data == Data(contentsOf: sandbox.file(a)))
    }
}

@Suite @MainActor struct TemporaryStoreTests {
    @Test func aTemporaryStoreLeavesNothingBehind() throws {
        let store = WallpaperStore.temporary(name: "tests", defaults: ["market": "en-GB", "autoChange": false])
        #expect(store.dryRun && store.market == "en-GB" && !store.autoChange)
        let directory = store.library.directory.deletingLastPathComponent()
        #expect(directory.path.hasPrefix(FileManager.default.temporaryDirectory.path) && !Desktop.isMissing(directory))
        #expect(WallpaperStore.isRunLocked(directory), "a run that is still going is never cleaned up by another")
        store.removeTemporaryData()
        #expect(Desktop.isMissing(directory))
    }
}
