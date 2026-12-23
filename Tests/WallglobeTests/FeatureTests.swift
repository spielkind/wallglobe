import AppKit
import Foundation
import ImageIO
import ServiceManagement
import Testing
import UniformTypeIdentifiers

@testable import Wallglobe

extension Desktop {
    nonisolated static func write(_ data: Data, to url: URL) async throws {
        let (partial, _) = try await writePartial(data, for: url)
        try await publish(partial, to: url)
    }
}

extension Dimming {
    @discardableResult
    static func makeAppearanceImage(from source: URL, to target: URL) async throws -> Bool {
        guard let (partial, _) = try await makeAppearancePartial(from: source, for: target) else { return false }
        try await Desktop.publish(partial, to: target)
        return true
    }
}

// Favorites, archive, rotation, dimming and per-display planning. The store runs against a stub
// network, temporary folders and its own defaults – never the real desktop, ~/Pictures or settings.

nonisolated struct StubService: WallpaperService {
    var feed: [Wallpaper] = []
    var image = Data()

    func fetch(_ source: Source, market: String, automatic: Bool) async throws -> [Wallpaper] { feed }
    func download(_ wallpaper: Wallpaper, uhd: Bool, automatic: Bool, allowHDFallback: Bool) async throws -> (data: Data, uhd: Bool) {
        (image, uhd)
    }
    func getImage(_ url: URL, automatic: Bool) async throws -> Data { image }
}

/// Downloads that wait (until cancelled) – for background work, the user's requests or both.
nonisolated final class GatedService: WallpaperService, @unchecked Sendable {
    private let image: Data
    private let blockAutomatic: Bool, blockUser: Bool
    private let lock = NSLock()
    private var counts = (started: 0, cancelled: 0)

    init(image: Data = Data("image".utf8), blockAutomatic: Bool = false, blockUser: Bool = false) {
        self.image = image
        self.blockAutomatic = blockAutomatic
        self.blockUser = blockUser
    }

    var started: Int { lock.withLock { counts.started } }
    var cancelled: Int { lock.withLock { counts.cancelled } }

    func fetch(_ source: Source, market: String, automatic: Bool) async throws -> [Wallpaper] { [] }
    func download(_ wallpaper: Wallpaper, uhd: Bool, automatic: Bool, allowHDFallback: Bool) async throws -> (data: Data, uhd: Bool) {
        lock.withLock { counts.started += 1 }
        if automatic ? blockAutomatic : blockUser {
            do { try await Task.sleep(for: .seconds(60)) } catch {
                lock.withLock { counts.cancelled += 1 }
                throw URLError(.cancelled)
            }
        }
        return (image, uhd)
    }
    func getImage(_ url: URL, automatic: Bool) async throws -> Data { image }
}

/// Downloads that wait until the test releases them (by number, from 1) – also when cancelled, like a
/// transfer that takes a moment to end; a cancelled one then fails.
nonisolated final class ControlledService: WallpaperService, @unchecked Sendable {
    private let lock = NSLock()
    private var counts = (started: 0, cancelled: 0, finished: 0)
    private var released: Set<Int> = [], failed: Set<Int> = [], releasedAll = false
    private var waiting: [Int: CheckedContinuation<Void, Never>] = [:]

    private let feed: [Wallpaper], image: Data

    init(feed: [Wallpaper] = [], image: Data = Data("image".utf8)) {
        self.feed = feed
        self.image = image
    }

    var started: Int { lock.withLock { counts.started } }
    var cancelled: Int { lock.withLock { counts.cancelled } }
    var finished: Int { lock.withLock { counts.finished } }

    func release(_ number: Int) {
        lock.withLock {
            released.insert(number)
            return waiting.removeValue(forKey: number)
        }?.resume()
    }

    /// Lets download `number` end with an error.
    func fail(_ number: Int) {
        lock.withLock {
            failed.insert(number)
            released.insert(number)
            return waiting.removeValue(forKey: number)
        }?.resume()
    }

    func releaseAll() {
        let all = lock.withLock {
            releasedAll = true
            defer { waiting = [:] }
            return waiting.values
        }
        for continuation in all { continuation.resume() }
    }

    func fetch(_ source: Source, market: String, automatic: Bool) async throws -> [Wallpaper] { feed }
    func download(_ wallpaper: Wallpaper, uhd: Bool, automatic: Bool, allowHDFallback: Bool) async throws -> (data: Data, uhd: Bool) {
        let number = lock.withLock {
            counts.started += 1
            return counts.started
        }
        defer { lock.withLock { counts.finished += 1 } }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let go = lock.withLock {
                    if releasedAll || released.contains(number) { return true }
                    waiting[number] = continuation
                    return false
                }
                if go { continuation.resume() }
            }
        } onCancel: {
            lock.withLock { counts.cancelled += 1 }
        }
        if Task.isCancelled { throw URLError(.cancelled) }
        if lock.withLock({ failed.contains(number) }) { throw URLError(.notConnectedToInternet) }
        return (image, uhd)
    }
    func getImage(_ url: URL, automatic: Bool) async throws -> Data { image }
}

@MainActor struct TestSandbox {
    private static let prefix = "wallglobe-tests-"
    /// Settings suite and folder share the run's UUID, so the folder's lock also protects the suite.
    let suite: String
    let defaults: UserDefaults
    let directory: URL
    /// Held until `remove`: other test runs leave the sandbox alone, however long this one takes.
    private let lock: Int32?

    init(defaults values: [String: Any] = [:]) {
        _ = Self.leftoversRemoved
        let run = Self.prefix + UUID().uuidString
        suite = run
        directory = FileManager.default.temporaryDirectory.appending(path: run)
        lock = WallpaperStore.lockRun(directory)
        defaults = UserDefaults(suiteName: suite)!
        // Set in the suite, not registered: registered defaults are shared by the whole test process.
        // Never touch the real desktop: no automatic changes unless a test asks for them.
        for (key, value) in ["autoChange": false].merging(values, uniquingKeysWith: { $1 }) { defaults.set(value, forKey: key) }
    }

    /// Screens that exist only in the test: the real desktop is never read or changed.
    let desktop = FakeDesktop()
    /// Notifications, network changes and schedulers of the test's own.
    let system = TestSystem()

    var library: Library { Library(directory: directory.appending(path: "support")) }
    var folder: URL { directory.appending(path: "Pictures", directoryHint: .isDirectory) }

    func store(feed: [Wallpaper] = [], image: Data = Data("image".utf8)) -> WallpaperStore {
        store(client: StubService(feed: feed, image: image))
    }

    func store(client: any WallpaperService) -> WallpaperStore {
        let store = WallpaperStore(
            preferences: Preferences(defaults), library: library, client: client, folder: folder, desktop: desktop, system: system.hooks)
        system.onRemove.append { [weak store] in store?.stop() }
        return store
    }

    /// macOS sometimes writes an empty plist for a suite after it was removed, and background work of a
    /// store (a download, a cleanup) may write into a sandbox after it was removed; earlier runs' leftovers
    /// are deleted here – like `WallpaperStore.temporary`'s, never a sandbox whose run still holds its lock.
    /// Once per process: listing thousands of leftovers for every sandbox held up the main actor for seconds.
    private static let leftoversRemoved: Void = removeLeftoversOfEarlierRuns()

    private static func removeLeftoversOfEarlierRuns() {
        let runs = FileManager.default.temporaryDirectory, tenMinutesAgo = Date.now.addingTimeInterval(-10 * 60)
        WallpaperStore.removeStaleTemporaryData(prefix: prefix, suffix: "", in: runs, olderThan: tenMinutesAgo)
        WallpaperStore.removeStaleTemporaryData(
            prefix: prefix, suffix: ".plist", in: URL.libraryDirectory.appending(path: "Preferences"), olderThan: tenMinutesAgo, runs: runs)
    }

    func remove() {
        system.onRemove.forEach { $0() }
        OwnedFiles.waitForPendingWrites()
        Library.waitForPendingWrites()  // a write landing later would leave the folder behind
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: URL.libraryDirectory.appending(path: "Preferences/\(suite).plist"))
        if let lock { close(lock) }
    }
}

/// A desktop of made-up screens: what the store sets is only remembered here.
@MainActor final class FakeDesktop: DesktopEnvironment {
    var screens: [DesktopScreen]
    /// Display key → the picture shown.
    var images: [String: URL] = [:]
    /// Screens whose picture can't be set.
    var failing: Set<String> = []
    private(set) var changes = 0

    init(names: [String] = ["Built-in Display"]) {
        screens = []
        setScreens(names)
    }

    func setScreens(_ names: [String]) {
        screens = names.enumerated().map {
            DesktopScreen(key: "display-\($0.offset)", number: CGDirectDisplayID($0.offset + 1), name: $0.element)
        }
    }

    func imageURL(for screen: DesktopScreen) -> URL? { images[screen.key] }

    func setImageURL(_ url: URL, for screen: DesktopScreen) throws {
        if failing.contains(screen.key) { throw CocoaError(.fileWriteNoPermission) }
        images[screen.key] = url
        changes += 1
    }

    /// The file names on the screens, in screen order.
    var shown: [String?] { screens.map { images[$0.key]?.lastPathComponent } }
}

/// A background activity the test runs by hand instead of the OS.
final class ManualScheduler: NSBackgroundActivityScheduler, @unchecked Sendable {
    private var work: ((@escaping NSBackgroundActivityScheduler.CompletionHandler) -> Void)?
    var deferring = false
    private(set) var invalidated = false

    override func schedule(_ block: @escaping (@escaping NSBackgroundActivityScheduler.CompletionHandler) -> Void) { work = block }
    override var shouldDefer: Bool { deferring }
    override func invalidate() { invalidated = true }

    /// Runs the work once, like the OS would, and returns how it ended.
    @MainActor func run() async -> NSBackgroundActivityScheduler.Result {
        guard let work else { return .finished }
        return await withCheckedContinuation { continuation in work { continuation.resume(returning: $0) } }
    }
}

/// System events of a test's own: notifications on private centers, network changes it sends, schedulers
/// it runs.
@MainActor final class TestSystem {
    var onRemove: [() -> Void] = []
    private(set) var opened: [URL] = []
    private(set) var revealed: [URL] = []
    let workspace = NotificationCenter()
    let app = NotificationCenter()
    private let network: AsyncStream<(satisfied: Bool, usable: Bool)>
    private let networkInput: AsyncStream<(satisfied: Bool, usable: Bool)>.Continuation
    private(set) var schedulers: [String: ManualScheduler] = [:]
    private var networkSent = 0
    /// Network changes the store has handled: it asked for the next one.
    private(set) var networkHandled = 0
    /// Runs right after the store handled a network change, before anything else on the main actor.
    var afterNetworkChange: (() -> Void)?
    /// The Dock icon as the store asked for it: (shown, activate).
    private(set) var dockIconRequests: [(shown: Bool, activate: Bool)] = []
    /// The login item's state, what registering does, and how often its settings were opened.
    var loginStatus: SMAppService.Status = .notRegistered
    var loginRegisterError: Error?
    var statusAfterRegistering: SMAppService.Status = .enabled
    private(set) var loginSettingsOpened = 0
    /// What the save and open panels answer (`nil`: cancelled), and what the store held while one was up.
    var panelAnswer: URL?
    private(set) var panelsShown = 0
    var whilePanelUp: (() -> Void)?

    let folderAccess = CountedFolderAccess()

    init() { (network, networkInput) = AsyncStream.makeStream() }

    var hooks: SystemHooks {
        SystemHooks(
            workspaceNotifications: workspace, appNotifications: app,
            network: { [weak self, network] in
                AcknowledgedNetwork(base: network) { [weak self] in
                    guard let self else { return }
                    networkHandled += 1
                    afterNetworkChange?()
                }
            },
            makeScheduler: { [weak self] identifier in
                let scheduler = ManualScheduler(identifier: identifier)
                self?.schedulers[identifier.components(separatedBy: ".").last ?? identifier] = scheduler
                return scheduler
            },
            open: { [weak self] in self?.opened.append($0) },
            reveal: { [weak self] in self?.revealed.append($0) },
            dockIcon: { [weak self] shown, activate in self?.dockIconRequests.append((shown, activate)) },
            loginItem: LoginItem(
                status: { [weak self] in self?.loginStatus ?? .notFound },
                register: { [weak self] in
                    guard let self else { return }
                    if let loginRegisterError { throw loginRegisterError }
                    loginStatus = statusAfterRegistering
                },
                unregister: { [weak self] in self?.loginStatus = .notRegistered },
                openSettings: { [weak self] in self?.loginSettingsOpened += 1 }),
            saveLocation: { [weak self] _, hold in self?.answerPanel(hold) },
            folderLocation: { [weak self] _, hold in self?.answerPanel(hold) },
            folderScope: folderAccess.scope)
    }

    private func answerPanel(_ hold: (Bool) -> Void) -> URL? {
        panelsShown += 1
        hold(true)
        defer { hold(false) }
        whilePanelUp?()
        return panelAnswer
    }

    func post(_ name: Notification.Name) { workspace.post(name: name, object: nil) }
    func network(satisfied: Bool, usable: Bool) {
        networkSent += 1
        networkInput.yield((satisfied, usable))
    }

    /// Waits until the store has handled every network change sent so far.
    func networkChangesHandled() async -> Bool { await eventually { networkHandled == networkSent } }
}

/// The network changes, telling the test when the store has handled one: the store's loop asks for the
/// next change on the main actor right after it handled the previous one.
struct AcknowledgedNetwork: AsyncSequence {
    typealias Element = (satisfied: Bool, usable: Bool)
    typealias Failure = Never
    let base: AsyncStream<Element>
    let handled: @MainActor () -> Void

    struct AsyncIterator: AsyncIteratorProtocol {
        var base: AsyncStream<Element>.Iterator
        let handled: @MainActor () -> Void
        var started = false

        mutating func next(isolation actor: isolated (any Actor)?) async -> Element? {
            if started { acknowledge() }
            started = true
            return await base.next(isolation: actor)
        }

        /// Synchronously, on the store's main actor.
        private func acknowledge() {
            let handled = handled
            MainActor.assumeIsolated { handled() }
        }

        mutating func next() async -> Element? { await next(isolation: nil) }
    }

    func makeAsyncIterator() -> AsyncIterator { AsyncIterator(base: base.makeAsyncIterator(), handled: handled) }
}

nonisolated func sample(_ name: String, day: String = "2026-12-09") -> Wallpaper {
    Wallpaper(
        source: .bing, id: "bing-OHR.\(name)", name: name, title: name, caption: "", credit: nil, infoURL: nil, day: day,
        uhdURL: URL(string: "https://www.bing.com/th?id=OHR.\(name)_UHD.jpg")!,
        hdURL: URL(string: "https://www.bing.com/th?id=OHR.\(name)_1920x1080.jpg")!, thumbnailURL: nil)
}

nonisolated func testJPEG(red: CGFloat = 1, width: Int = 32, height: Int = 32) throws -> Data {
    let ctx = try #require(
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    ctx.setFillColor(red: red, green: red, blue: red, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let out = NSMutableData()
    let dest = try #require(CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(dest, try #require(ctx.makeImage()), nil)
    #expect(CGImageDestinationFinalize(dest))
    return out as Data
}

/// Waits for background work (a download started by the store) without sleeping a fixed time.
@MainActor func eventually(within limit: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

/// Holds work until the test opens it.
nonisolated final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isWaiting: Bool { lock.withLock { !waiters.isEmpty } }

    func wait() async {
        await withCheckedContinuation { continuation in
            let go = lock.withLock {
                if isOpen { return true }
                waiters.append(continuation)
                return false
            }
            if go { continuation.resume() }
        }
    }

    func open() {
        let all = lock.withLock {
            isOpen = true
            defer { waiters = [] }
            return waiters
        }
        for continuation in all { continuation.resume() }
    }
}

/// Previews: decoded at a reduced size, at least as wide as asked for.
@Suite struct ThumbnailTests {
    private func jpeg(width: Int, height: Int, orientation: Int = 1) throws -> Data {
        let ctx = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let out = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try #require(ctx.makeImage()), [kCGImagePropertyOrientation: orientation] as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
        return out as Data
    }

    @Test func aJPEGIsDecodedAtTheSmallestSizeWideEnough() async throws {
        let uhd = try #require(await Desktop.thumbnail(of: nil, data: try jpeg(width: 3840, height: 2160), width: 784))
        #expect(uhd.width == 960 && uhd.height == 540)
        let hd = try #require(await Desktop.thumbnail(of: nil, data: try jpeg(width: 1920, height: 1080), width: 784))
        #expect(hd.width == 960)
        let small = try #require(await Desktop.thumbnail(of: nil, data: try jpeg(width: 640, height: 360), width: 784))
        #expect(small.width == 640, "never scaled up")
    }

    @Test func aRotatedJPEGIsTurnedUpright() async throws {
        let rotated = try #require(await Desktop.thumbnail(of: nil, data: try jpeg(width: 1600, height: 900, orientation: 6), width: 784))
        #expect(rotated.height > rotated.width)
    }
}

@Suite struct PlanTests {
    @Test func cleanupKeepsFavoritesShownAndReplacedFiles() {
        let owned = [
            "/p/fav.jpg": "V/1/0.0", "/p/old.jpg": "V/2/0.0", "/p/replaced.jpg": "V/3/0.0", "/p/shown.jpg": "V/4/0.0",
            "/p/link.jpg": "V/5/0.0", "/p/legacy.jpg": "1:6", "/p/unknown.jpg": "-/7/0.0",
        ]
        let removable = Plan.removableFiles(
            owned: owned, keepNames: ["fav.jpg"], keepPaths: ["/p/shown.jpg"],
            identity: { $0.lastPathComponent == "replaced.jpg" ? "V/9/0.0" : owned[$0.path] },
            isOwnFile: { $0.lastPathComponent != "link.jpg" })
        #expect(removable == ["/p/old.jpg"], "never on an earlier version's record or one of a volume without a UUID")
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

    @Test func randomPicksFromEverythingAvailableWithoutFetching() {
        let downloaded = [sample("local", day: "2026-10-01")]
        let archive = [
            sample("local", day: "2026-10-01"), sample("recent", day: "2026-12-01"), sample("old", day: "2026-10-15"),
            Wallpaper(
                source: .spotlight, id: "spotlight-x", name: "x", title: "x", caption: "", credit: nil, infoURL: nil, day: "2026-12-05",
                uhdURL: URL(string: "https://res.public.onecdn.static.microsoft/x_3840x2160.jpg")!,
                hdURL: URL(string: "https://res.public.onecdn.static.microsoft/x_3840x2160.jpg")!, thumbnailURL: nil),
        ]
        let pool = Plan.randomPool(downloaded: downloaded, archive: archive, source: .bing, since: "2026-11-10")
        // Every downloaded image (any age), plus the current source's last 30 days – no duplicates
        #expect(pool.map(\.name) == ["local", "recent"])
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
    @Test @MainActor func favoritesAndArchiveAreNotHistories() async {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let library = sandbox.library
        library.saveHistory([sample("a")], source: .bing, market: "de-DE")
        library.favorites = [sample("b")]
        library.addToArchive([sample("a"), sample("b", day: "2026-12-10")])
        // Otherwise everything ever archived would count as "in a history" and never be cleaned up
        #expect(await library.allHistories()?.map(\.name) == ["a"])
        #expect(library.favorites.map(\.name) == ["b"])
        #expect(library.archive.map(\.name) == ["b", "a"])
    }

    @Test @MainActor func aListThatCantBeReadIsNeverOverwritten() throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        sandbox.library.favorites = [sample("a")]
        let file = sandbox.library.directory.appending(path: "favorites.json")
        Library.waitForPendingWrites()
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        let library = sandbox.library
        #expect(library.favorites.isEmpty && library.hasUnreadableLists)
        library.favorites = [sample("b")]
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(sandbox.library.favorites.map(\.name) == ["a"], "not replaced by what was read as empty")
        // Readable again: saving works
        #expect(library.favorites.map(\.name) == ["a"] && !library.hasUnreadableLists)
        library.favorites = [sample("b")]
        #expect(sandbox.library.favorites.map(\.name) == ["b"])
    }

    @Test func archiveKeepsOneEntryPerImageNewestFirst() {
        let merged = Library.merged(
            [sample("a", day: "2026-12-01")], into: [sample("a"), sample("b", day: "2026-12-05"), sample("c", day: "2026-11-01")], limit: 2)
        #expect(merged.map(\.name) == ["a", "b"])
        #expect(merged[0].day == "2026-12-09", "an archived image keeps its entry – its file is named after that day")
    }
}

/// The save and open panels, answered by the test: the store holds the gallery open while one is up.
@Suite @MainActor struct FilePanelTests {
    @Test func closingTheGalleryCancelsAPendingSaveDialog() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let service = ControlledService(feed: [sample("a")])
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)
        let save = store.requestSaveCopy()
        try #require(await eventually { service.started == 1 })
        store.menuClosed()
        service.release(1)
        await save.value
        #expect(sandbox.system.panelsShown == 0)
    }

    @Test func savingACopyHoldsTheGalleryAndWritesTheImage() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let store = sandbox.store(feed: [sample("a")], image: Data("jpeg".utf8))
        await store.refreshAndWait(force: true)
        let target = sandbox.directory.appending(path: "copy.jpg")
        sandbox.system.panelAnswer = target
        var held = false
        sandbox.system.whilePanelUp = { held = store.holdingUI > 0 }

        await store.saveCopy()
        #expect(held && store.holdingUI == 0, "held only while the panel is up")
        #expect(try Data(contentsOf: target) == Data("jpeg".utf8))
        #expect(store.errorMessage == nil)
    }

    @Test func cancellingOrSavingOverTheImageItselfChangesNothing() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let store = sandbox.store(feed: [sample("a")], image: Data("jpeg".utf8))
        await store.refreshAndWait(force: true)

        await store.saveCopy()
        #expect(sandbox.system.panelsShown == 1 && store.errorMessage == nil, "cancelled")

        let file = sandbox.folder.appending(path: sample("a").fileName(uhd: true))
        sandbox.system.panelAnswer = file
        await store.saveCopy()
        #expect(store.errorMessage != nil, "the image is already there")
        #expect(try Data(contentsOf: file) == Data("jpeg".utf8))
    }

    @Test func choosingTheFolderInUseAgainChangesNothing() async {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let store = sandbox.store()
        let folder = store.folder

        await store.chooseFolder()
        sandbox.system.panelAnswer = folder
        await store.chooseFolder()
        #expect(sandbox.system.panelsShown == 2 && !store.hasCustomFolder && store.folder == folder)
        #expect(store.holdingUI == 0)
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
        #expect(await store.pool(.downloaded).map(\.name) == ["b"])

        store.collection = .favorites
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
        try #require(await store.addFavorite(old))
        let file = sandbox.folder.appending(path: old.fileName(uhd: true))

        await store.cleanUpAndWait()
        #expect(FileManager.default.fileExists(atPath: file.path), "a favorite is never cleaned up")
        store.toggleFavorite(old)
        await store.cleanUpAndWait()
        #expect(!FileManager.default.fileExists(atPath: file.path), "removed once it is neither a favorite nor in a history")
    }

    @Test func temporaryFilesOfInterruptedSavesAreRemovedLater() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let directory = sandbox.library.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let old = directory.appending(path: ".favorites.json.\(UUID().uuidString).tmp")
        let recent = directory.appending(path: ".archive.json.\(UUID().uuidString).tmp")
        let other = directory.appending(path: ".notes.tmp")
        let lookalike = directory.appending(path: ".notes.txt.\(UUID().uuidString).tmp")
        for url in [old, recent, other, lookalike] { try Data("x".utf8).write(to: url) }
        let hourAgo = Date.now.addingTimeInterval(-3600)
        for url in [old, other, lookalike] { try FileManager.default.setAttributes([.modificationDate: hourAgo], ofItemAtPath: url.path) }

        await DurableFile.removeLeftovers(in: directory)
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: recent.path), "may belong to a write that is running")
        #expect(FileManager.default.fileExists(atPath: other.path), "not one of ours")
        #expect(FileManager.default.fileExists(atPath: lookalike.path), "not one of our lists")
    }

    @Test func anOversizedSaveLeavesTheLastReadableFavoritesIntact() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let library = sandbox.library
        let first = sample("first")
        library.favorites = [first]
        Library.waitForPendingWrites()
        let many = (0..<22_000).map { sample("MountainLandscapeAtSunsetNearTheWater\($0)") }
        var saved: Bool?
        library.onSave = { _, success in saved = success }
        #expect(!library.saveFavorites(many))
        #expect(await eventually { saved == false })
        #expect(sandbox.library.favorites == [first])
    }

    @Test func aFavoriteThatCantBeSavedIsReportedUntilItIsSaved() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let store = sandbox.store(feed: [sample("a")])
        #expect(await store.setFavorite(sample("a"), true))
        Library.waitForPendingWrites()
        #expect(store.saveWarning == nil)
        // Something in the file's place that a file can't replace (a folder), so only this write fails
        let file = sandbox.library.directory.appending(path: "favorites.json")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)

        #expect(await store.setFavorite(sample("b"), true))
        #expect(await eventually { store.saveWarning != nil }, "not saved: said so, not silently lost")
        await store.refreshAndWait(force: true)
        #expect(store.saveWarning != nil, "a refresh that works doesn't hide it")

        try FileManager.default.removeItem(at: file)
        #expect(await store.setFavorite(sample("c"), true))
        #expect(await eventually { store.saveWarning == nil }, "gone once the favorites are saved")
        #expect(sandbox.library.favorites.map(\.name).sorted() == ["a", "b", "c"])
    }

    @Test func aFavoriteThatCouldntBeSavedIsSavedWithTheNextCheckEvenIfNotDue() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let service = ScriptedService(feed: [sample("a")])
        let store = sandbox.store(client: service)
        await store.refreshAndWait(force: true)  // checked: the next background check isn't due
        #expect(await store.setFavorite(sample("a"), true))
        Library.waitForPendingWrites()
        let file = sandbox.library.directory.appending(path: "favorites.json")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        #expect(await store.setFavorite(sample("b"), true))
        try #require(await eventually { store.saveWarning != nil })

        try FileManager.default.removeItem(at: file)  // the cause is gone; the favorites don't change
        store.refresh(automatic: true)  // a background check that isn't due (checked above): no fetch
        #expect(await eventually { store.saveWarning == nil })
        #expect(service.fetches == 1, "saved without a fetch")
        Library.waitForPendingWrites()
        #expect(sandbox.library.favorites.map(\.name).sorted() == ["a", "b"])
    }

    @Test func anArchiveThatCouldntBeSavedIsSavedWithTheNextCheck() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let file = sandbox.library.directory.appending(path: "archive.json")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)  // a file can't replace it
        let store = sandbox.store(feed: [sample("a")])
        await store.refreshAndWait(force: true)
        try #require(await eventually { store.saveWarning != nil })

        try FileManager.default.removeItem(at: file)
        await store.refreshAndWait(force: true)  // the same feed: the archive doesn't change
        #expect(await eventually { store.saveWarning == nil })
        Library.waitForPendingWrites()
        let saved = try JSONDecoder().decode([Wallpaper].self, from: Data(contentsOf: file))
        #expect(saved.map(\.name) == ["a"])
    }

    @Test func refusedArchiveAdditionsSurviveAnOfflineRetry() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let service = ScriptedService()
        service.fetchError = URLError(.notConnectedToInternet)
        let store = sandbox.store(client: service)
        let file = store.library.directory.appending(path: "archive.json")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        store.library.addToArchive([sample("fromAnotherFeed")])
        try #require(await eventually { store.saveWarning != nil })
        try FileManager.default.removeItem(at: file)
        try JSONEncoder().encode([sample("stored")]).write(to: file)
        await store.refreshAndWait(force: true)
        #expect(await eventually { store.saveWarning == nil })
        #expect(Set(sandbox.library.archive.map(\.name)) == ["fromAnotherFeed", "stored"])
    }

    @Test func aHistoryThatCantBeReadAndSoIsntSavedIsReported() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        await sandbox.store(feed: [sample("a")]).refreshAndWait(force: true)
        Library.waitForPendingWrites()
        let names = try FileManager.default.contentsOfDirectory(atPath: sandbox.library.directory.path)
        let history = try #require(
            names.first { $0.hasSuffix(".json") && !["favorites.json", "archive.json", "owned-files.json"].contains($0) })
        let file = sandbox.library.directory.appending(path: history)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }

        let store = sandbox.store(feed: [sample("b"), sample("a")])
        await store.refreshAndWait(force: true)
        #expect(await eventually { store.saveWarning != nil }, "the new image is only in memory: said so")

        // Readable again: read and saved with the next check
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        store.refresh(automatic: true)
        #expect(await eventually { store.saveWarning == nil })
        Library.waitForPendingWrites()
        let saved = await sandbox.library.history(source: store.source, market: store.market)
        #expect(Set(saved.map(\.name)) == ["a", "b"])
    }

    @Test func favoritesThatCouldNotBeReadAreReadAgainBeforeAChange() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        sandbox.library.favorites = [sample("a")]
        Library.waitForPendingWrites()
        let file = sandbox.library.directory.appending(path: "favorites.json")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
        let store = sandbox.store()
        #expect(store.favorites.isEmpty)

        #expect(await !store.setFavorite(sample("b"), true), "still unreadable: not pretended to be saved")
        #expect(store.errorMessage != nil && store.favorites.isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(await store.setFavorite(sample("b"), true))
        #expect(store.favorites.map(\.name) == ["b", "a"], "the change is made to the list read again")
        #expect(sandbox.library.favorites.map(\.name) == ["b", "a"])
    }

    @Test func overlappingChangesAfterAFailedReadAreAllKept() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        sandbox.library.favorites = [sample("a")]
        Library.waitForPendingWrites()
        let file = sandbox.library.directory.appending(path: "favorites.json")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
        let store = sandbox.store()
        #expect(store.favorites.isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)

        // Both start before the file has been read again
        let gate = Gate()
        defer { gate.open() }
        store.library.beforeReload = { await gate.wait() }
        let b = Task { await store.setFavorite(sample("b"), true) }
        let c = Task { await store.setFavorite(sample("c"), true) }
        try #require(await eventually { store.waitingFavoriteChanges == 2 && gate.isWaiting })
        gate.open()
        let added = (await b.value, await c.value)
        #expect(added == (true, true))
        #expect(Set(store.favorites.map(\.name)) == ["a", "b", "c"], "no change is lost")
        #expect(Set(sandbox.library.favorites.map(\.name)) == ["a", "b", "c"])
    }

    @Test func nothingIsDeletedWhileAHistoryCantBeRead() async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let store = sandbox.store(feed: [sample("a")])
        await store.refreshAndWait(force: true)
        let old = sample("old", day: "2026-11-01")
        try #require(await store.addFavorite(old))
        let file = sandbox.folder.appending(path: old.fileName(uhd: true))
        // Another region's history exists but can't be read: it might name the image
        let other = sandbox.library.directory.appending(path: "bing-en-US.json")
        try FileManager.default.createDirectory(at: sandbox.library.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode([old]).write(to: other)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: other.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: other.path) }

        store.toggleFavorite(old)
        await store.cleanUpAndWait()
        #expect(FileManager.default.fileExists(atPath: file.path), "kept while the picture is incomplete")
        #expect(store.ownedFiles.files[Desktop.canonicalPath(file)] != nil)
    }
}

@Suite @MainActor struct DownloadTests {
    @Test func theUserDoesNotWaitForABackgroundDownloadOfTheSameImage() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let favorite = sample("fav")
        sandbox.library.favorites = [favorite]
        let service = GatedService(image: try testJPEG(), blockAutomatic: true)
        let store = sandbox.store(client: service)
        // After a refresh, missing favorites are downloaded in the background – that one hangs
        store.refresh(force: true)
        try #require(await eventually { service.started == 1 })

        let start = ContinuousClock.now
        #expect(await store.addFavorite(favorite))
        #expect(ContinuousClock.now - start < .seconds(30), "replaced by the user's own download")
        #expect(await eventually { service.cancelled == 1 })
    }

    @Test func closingTheMenuStopsAFullImageLoadedOnlyForThePreview() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let service = GatedService(blockUser: true)
        let store = sandbox.store(client: service)
        let preview = Task { await store.preview(for: sample("spotlight"), download: true) }
        try #require(await eventually { service.started == 1 })
        preview.cancel()
        #expect(await eventually { service.cancelled == 1 })
    }
}

extension DownloadTests {
    @Test func aBackgroundDownloadReplacedByThePreviewStillBringsTheImage() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let favorite = sample("fav")
        sandbox.library.favorites = [favorite]
        let service = ControlledService()
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        // After a refresh, the missing favorite is downloaded in the background (#1)
        store.refresh(force: true)
        try #require(await eventually { service.started == 1 })
        // The user asks for its preview: that download (#2) replaces it; then the menu closes
        let preview = Task { await store.preview(for: favorite, download: true) }
        try #require(await eventually { service.started == 2 && service.cancelled == 1 })
        preview.cancel()
        service.release(1)
        service.release(2)
        let file = sandbox.folder.appending(path: favorite.fileName(uhd: true))
        #expect(await eventually { FileManager.default.fileExists(atPath: file.path) }, "the background work waits for #2")
        #expect(service.cancelled == 1, "#2 is still needed after the preview left")
    }

    /// The background work gets the result of the user's download that replaced its own, whichever ends first.
    @Test(arguments: [true, false])
    func aReplacedDownloadsWaiterGetsItsSuccessorsResult(successorFirst: Bool) async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let favorite = sample("fav")
        let service = ControlledService()
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        let returned = Flag()
        let background = Task {
            defer { returned.set() }
            return await store.ensureDownloaded(favorite, for: .automatic)
        }
        try #require(await eventually { service.started == 1 })
        let user = Task { await store.ensureDownloaded(favorite) }
        try #require(await eventually { service.started == 2 && service.cancelled == 1 }, "#2 replaces #1")
        if successorFirst {
            service.release(2)
            try #require(await eventually { returned.isSet }, "the waiter is independent of the cancelled worker")
            service.release(1)
        } else {
            service.release(1)
            try #require(await eventually { service.finished == 1 })
            #expect(!returned.isSet)
            service.release(2)
        }
        let file = try #require(await user.value)
        #expect(await background.value == file)
        #expect(service.started == 2, "no download of its own after #1 failed")
        #expect(FileManager.default.fileExists(atPath: sandbox.folder.appending(path: favorite.fileName(uhd: true)).path))
    }

    @Test func aDownloadThatIsBeingCancelledIsNotJoined() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let service = ControlledService()
        defer { service.releaseAll() }
        let store = sandbox.store(client: service)
        let image = sample("spotlight")
        let preview = Task { await store.preview(for: image, download: true) }
        try #require(await eventually { service.started == 1 })
        preview.cancel()
        try #require(await eventually { service.cancelled == 1 })  // #1 is cancelled but hasn't ended yet

        let favorite = Task { await store.addFavorite(image) }
        try #require(await eventually { service.started == 2 }, "a download of its own")
        service.release(2)
        #expect(await favorite.value)
        service.release(1)
    }
}

@Suite @MainActor struct GalleryTests {
    @Test func openingAnImageAndRevealingItUseTheSameFile() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let image = sample("gallery")
        let store = sandbox.store(feed: [image])
        await store.refreshAndWait(force: true)
        await store.openFullSize()
        await store.revealInFinder()
        #expect(sandbox.system.opened == [sandbox.file(image)])
        #expect(sandbox.system.revealed == sandbox.system.opened)
    }

    @Test func thePreviewFollowsAnImageSetFromElsewhere() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let store = sandbox.store(feed: [sample("a"), sample("b")])
        await store.refreshAndWait(force: true)
        store.toggleFavorite(sample("fav"))

        store.focus(sample("b"))
        #expect(store.collection == .recent && store.current?.name == "b")
        store.focus(sample("fav"))
        #expect(store.collection == .favorites && store.current?.name == "fav")

        // From the archive only: shown on its own; browsing goes back into the list
        store.focus(sample("archived", day: "2026-11-01"))
        #expect(store.current?.name == "archived" && store.canShowOlder && !store.canShowNewer)
        store.select(offset: 1)
        #expect(store.current?.name == "fav")
    }

    @Test func thePreviewFollowsTheImageOfTheDay() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let store = sandbox.store(feed: [sample("a", day: "2026-12-11"), sample("b", day: "2026-12-10")])
        await store.refreshAndWait(force: true)
        store.toggleFavorite(sample("fav"))
        store.collection = .favorites
        try #require(store.current?.name == "fav")

        #expect(await store.applyNewest())
        #expect(store.collection == .recent && store.current?.id == store.history.first?.id && store.current?.name == "a")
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

// Cases from an adversarial review: edited files in the container, hostile feed text, odd images.
@Suite struct HostileInputTests {
    @Test @MainActor func oneBrokenFavoriteDoesNotHideTheOthers() throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let library = sandbox.library
        library.favorites = [sample("a"), sample("b")]
        Library.waitForPendingWrites()
        let file = library.directory.appending(path: "favorites.json")
        var items = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        items[0]["id"] = 42
        try JSONSerialization.data(withJSONObject: items).write(to: file)
        #expect(sandbox.library.favorites.map(\.name) == ["b"])
    }

    @Test @MainActor func unreadableListsAreSetAsideNotOverwritten() throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let library = sandbox.library
        try FileManager.default.createDirectory(at: library.directory, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: library.directory.appending(path: "favorites.json"))
        #expect(library.favorites.isEmpty)
        let names = try FileManager.default.contentsOfDirectory(atPath: library.directory.path)
        #expect(names.contains { $0.hasPrefix("favorites.json.broken-") } && !names.contains("favorites.json"))
    }

    @Test @MainActor func archiveIsLimitedWhenRead() throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let many = (0..<(Library.archiveLimit + 50)).map { sample("i\($0)") }
        let file = sandbox.library.directory.appending(path: "archive.json")
        try FileManager.default.createDirectory(at: sandbox.library.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(many).write(to: file)
        #expect(sandbox.library.archive.count == Library.archiveLimit)
    }

    @Test func feedTextLosesControlAndBidiCharactersAndLength() {
        let text = Wallpaper.cleanText("  Evil\u{202E}gpj.exe\u{0007}\n" + String(repeating: "x", count: 2000))
        #expect(!text.unicodeScalars.contains { $0 == "\u{202E}" || $0 == "\u{0007}" || $0 == "\n" })
        #expect(text.hasPrefix("Evilgpj.exe") && text.count == Wallpaper.maxTextLength)
    }

    @Test func feedTextKeepsJoinersAndBecomesOneLine() {
        #expect(Wallpaper.cleanText("👩‍💻 Coder") == "👩‍💻 Coder", "emoji ZWJ sequences stay")
        #expect(Wallpaper.cleanText("Line\u{2028}two\nthree") == "Line two three")
    }

    @Test(arguments: [
        ("2024-02-29", true), ("2023-02-29", false), ("2100-02-29", false), ("2000-02-29", true), ("2026-12-31", true),
        ("2026-13-01", false), ("2026-04-31", false), ("1999-12-31", false), ("2026-1-01", false), ("２０２６-12-09", false),
    ])
    func calendarDays(day: String, valid: Bool) {
        #expect(Wallpaper.isValidDay(day) == valid)
    }

    @Test func distinctImagesPerDisplayWhileThereAreEnough() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<20 {
            let picks = Plan.randomPick(from: [sample("a"), sample("b")], count: 2, avoiding: ["bing-OHR.a"], using: &generator)
            #expect(picks.map(\.name) == ["b", "a"], "the shown one goes to another display before anything repeats")
        }
    }

    @Test func shortcutFileNamesAreSafe() {
        var wallpaper = sample("x")
        wallpaper = Wallpaper(
            source: .bing, id: wallpaper.id, name: "x", title: "A/\u{301}B: " + String(repeating: "é", count: 300), caption: "",
            credit: nil,
            infoURL: nil, day: "2026-12-10", uhdURL: wallpaper.uhdURL, hdURL: wallpaper.hdURL, thumbnailURL: nil)
        let name = GetCurrentWallpaperIntent.fileName(wallpaper, extension: "jpg")
        #expect(!name.contains("/") && !name.contains(":") && name.hasSuffix(".jpg") && name.utf8.count <= 204)
    }

    @Test func dimmingKeepsTheOrientation() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // 40 × 20 pixels, tagged "rotate 90°": shown as 20 × 40
        let ctx = try #require(
            CGContext(
                data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let jpeg = dir.appending(path: "r.jpg"), heic = dir.appending(path: "r_dim.heic")
        let dest = try #require(CGImageDestinationCreateWithURL(jpeg as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try #require(ctx.makeImage()), [kCGImagePropertyOrientation: 6] as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
        try await Dimming.makeAppearanceImage(from: jpeg, to: heic)
        let source = try #require(CGImageSourceCreateWithURL(heic as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 1, nil))
        #expect(image.width == 20 && image.height == 40)
    }
}

/// Data as earlier versions wrote it (Fixtures/) must keep working after an update.
@Suite @MainActor struct MigrationTests {
    func fixtures(_ version: String) throws -> URL {
        try #require(Bundle.module.url(forResource: "Fixtures/\(version)", withExtension: nil))
    }

    func install(_ version: String, into sandbox: TestSandbox) throws {
        try FileManager.default.createDirectory(
            at: sandbox.library.directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: try fixtures(version), to: sandbox.library.directory)
    }

    @Test func dataOf011IsReadAndArchived() async throws {
        // Settings as 0.1.1 stored them
        let sandbox = TestSandbox(defaults: [
            "source": "bing", "market": "de-DE", "uhd": false, "keepArchive": false, "menuBarSymbol": "mountain.2",
            "appliedID": "bing-OHR.CheshireDeer_DE-DE7311699329", "lastCheck": 818_550_000.0,
        ])
        defer { sandbox.remove() }
        try install("v0.1.1", into: sandbox)
        let store = sandbox.store()
        await store.waitForLibrary()
        #expect(store.history.count == 8 && store.history.first?.name == "CheshireDeer")
        #expect(!store.uhd && store.retention == .current && store.menuBarSymbol == "mountain.2" && store.rotation == 0)
        #expect(store.favorites.isEmpty && store.prefs.date(.lastCheck) != nil)
        // What start() does for data from before the archive existed
        store.library.addToArchive((await store.library.allHistories() ?? []) + store.favorites)
        #expect(sandbox.library.archive.count == 8)
        #expect(store.wallpaper(withID: "bing-OHR.CheshireDeer_DE-DE7311699329")?.title.isEmpty == false)
    }

    @Test func dataOf020KeepsFavoritesAndArchive() async throws {
        let sandbox = TestSandbox(defaults: ["source": "bing", "market": "de-DE", "rotation": 180, "rotationPool": "favorites"])
        defer { sandbox.remove() }
        try install("v0.2.0", into: sandbox)
        let store = sandbox.store()
        await store.waitForLibrary()
        #expect(store.history.count == 8 && store.favorites.map(\.name) == ["LaplandTree", "BNPsunrise"])
        let favorites = await store.pool(.favorites)
        #expect(store.rotation == 180 && store.rotationPool == .favorites && favorites.count == 2)
        #expect(sandbox.library.archive.count == 8)
    }
}

@Suite struct InterruptedWriteTests {
    @Test(arguments: [
        (".2026-12-10_bing_Deer-1a2b3c4d_uhd.jpg.\(UUID().uuidString).partial", true),
        (".2026-12-10_bing_Deer-1a2b3c4d_uhd_dim.heic.\(UUID().uuidString).partial", true),
        (".2026-12-10_bing_Deer-1a2b3c4d_uhd.jpg.partial", false),  // no UUID: not ours
        (".mine.jpg.\(UUID().uuidString).partial", false),  // not our naming scheme
        (".DS_Store", false),
        ("2026-12-10_bing_Deer-1a2b3c4d_uhd.jpg", false),
    ])
    func stalePartials(name: String, stale: Bool) {
        #expect(Desktop.isStalePartial(name) == stale)
    }

    @Test func onlyLeftoverTemporaryFilesAreRemoved() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let leftover = ".2026-12-10_bing_Deer-1a2b3c4d_uhd.jpg.\(UUID().uuidString).partial"
        // Being written right now (a download that started at launch): stays
        let inFlight = ".2026-12-10_bing_Fox-1a2b3c4d_uhd.jpg.\(UUID().uuidString).partial"
        let kept = ["2026-12-10_bing_Deer-1a2b3c4d_uhd.jpg", ".mine.jpg.\(UUID().uuidString).partial", "notes.txt", inFlight]
        for name in [leftover] + kept { try Data("x".utf8).write(to: dir.appending(path: name)) }
        let hourAgo = Date.now.addingTimeInterval(-3600)
        for name in [leftover] + kept where name != inFlight {
            try FileManager.default.setAttributes([.modificationDate: hourAgo], ofItemAtPath: dir.appending(path: name).path)
        }
        // A folder with a matching name is not a file and stays
        let folderName = ".2026-12-10_bing_Deer-1a2b3c4d_hd.jpg.\(UUID().uuidString).partial"
        try FileManager.default.createDirectory(at: dir.appending(path: folderName), withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.modificationDate: hourAgo], ofItemAtPath: dir.appending(path: folderName).path)

        await Desktop.removeStalePartials(in: dir)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)) == Set(kept + [folderName]))
    }

    @Test func aFileThatTakesTheNameMeanwhileIsPutBackNotDeleted() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "2026-12-10_bing_Deer-1a2b3c4d_uhd.jpg")
        try Data("ours".utf8).write(to: file)
        let identity = try #require(Desktop.fileIdentity(file))
        let theirs = dir.appending(path: "theirs")
        try Data("theirs".utf8).write(to: theirs)
        // Between the check and the deletion, another file takes the name
        let removed = Desktop.removeOwnFile(file, identity: identity) { _ = rename(theirs.path, file.path) }
        #expect(!removed)
        #expect(try Data(contentsOf: file) == Data("theirs".utf8), "put back, untouched")
        let trash = dir.appending(path: Desktop.trashName)
        #expect(Desktop.isMissing(trash), "the trash is removed once empty")

        // A link in the trash's place is never followed: nothing is deleted
        let elsewhere = dir.appending(path: "elsewhere", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: trash, withDestinationURL: elsewhere)
        let current = try #require(Desktop.fileIdentity(file))
        #expect(!Desktop.removeOwnFile(file, identity: current) && !Desktop.isMissing(file))
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
        try FileManager.default.removeItem(at: trash)
        #expect(Desktop.removeOwnFile(file, identity: current) && Desktop.isMissing(file) && Desktop.isMissing(trash))
    }

    @Test func leftoversInTheTrashArePutBackNeverDeleted() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let trash = dir.appending(path: Desktop.trashName)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let name = "2026-12-10_bing_Deer-1a2b3c4d_uhd.jpg"
        #expect(Desktop.originalName(ofStaged: "\(name).\(UUID().uuidString)") == name)
        #expect(Desktop.originalName(ofStaged: name) == name)
        // Moved aside by a run that ended before deleting or restoring it
        try Data("a".utf8).write(to: trash.appending(path: "\(name).\(UUID().uuidString)"))
        // Its name was taken meanwhile: it goes next to it, under a name of its own
        try Data("theirs".utf8).write(to: dir.appending(path: "notes.txt"))
        try Data("b".utf8).write(to: trash.appending(path: "notes.txt.\(UUID().uuidString)"))
        try Data("c".utf8).write(to: trash.appending(path: "other"))

        await Desktop.recoverTrash(in: dir)
        #expect(try Data(contentsOf: dir.appending(path: name)) == Data("a".utf8))
        #expect(try Data(contentsOf: dir.appending(path: "notes.txt")) == Data("theirs".utf8))
        #expect(try Data(contentsOf: dir.appending(path: "other")) == Data("c".utf8))
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let recovered = try #require(names.first { $0.hasPrefix("notes (recovered ") && $0.hasSuffix(").txt") })
        #expect(try Data(contentsOf: dir.appending(path: recovered)) == Data("b".utf8))
        #expect(Desktop.isMissing(trash) && names.count == 4)
    }

    @Test func onVolumesWithoutOwnershipAnyRealTrashFolderIsUsed() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "2026-12-10_bing_Deer-1a2b3c4d_uhd.jpg")
        try Data("ours".utf8).write(to: file)
        let identity = try #require(Desktop.fileIdentity(file))
        // What exFAT reports for every folder: open to everyone
        let trash = dir.appending(path: Desktop.trashName)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o777])
        #expect(!Desktop.removeOwnFile(file, identity: identity) && !Desktop.isMissing(file), "not private: not used")
        #expect(Desktop.removeOwnFile(file, identity: identity, ignoresOwnership: { _ in true }) && Desktop.isMissing(file))

        // Still never a link
        try Data("ours".utf8).write(to: file)
        let current = try #require(Desktop.fileIdentity(file))
        try? FileManager.default.removeItem(at: trash)
        try FileManager.default.createSymbolicLink(at: trash, withDestinationURL: dir)
        #expect(!Desktop.removeOwnFile(file, identity: current, ignoresOwnership: { _ in true }) && !Desktop.isMissing(file))
    }

    @Test func onlyOldTemporaryDataOfThatKindIsRemoved() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let stale = "wallglobe-unbundled-\(UUID().uuidString)", running = "wallglobe-unbundled-\(UUID().uuidString)"
        // Running for more than a day: its folder is locked
        let locked = "wallglobe-unbundled-\(UUID().uuidString)"
        let kept = [running, locked, "wallglobe-unbundled-mine", "wallglobe-snapshot-\(UUID().uuidString)"]
        let twoDaysAgo = Date.now.addingTimeInterval(-2 * 24 * 60 * 60)
        #expect(WallpaperStore.lockRun(dir.appending(path: locked)) != nil)
        for name in [stale] + kept {
            try? FileManager.default.createDirectory(at: dir.appending(path: name), withIntermediateDirectories: false)
            guard name != running else { continue }
            try FileManager.default.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: dir.appending(path: name).path)
        }
        WallpaperStore.removeStaleTemporaryData(
            prefix: "wallglobe-unbundled-", suffix: "", in: dir, olderThan: Date.now.addingTimeInterval(-24 * 60 * 60))
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)) == Set(kept))
    }

    @Test func onlyTheRecordedFileIsDeletedNeverAFolderInItsPlace() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "2026-12-10_bing_Deer-1a2b3c4d_uhd.jpg")
        try Data("ours".utf8).write(to: file)
        let identity = try #require(Desktop.fileIdentity(file))
        #expect(!Desktop.removeOwnFile(file, identity: "0:0"), "another file")
        #expect(Desktop.removeOwnFile(file, identity: identity) && Desktop.isMissing(file))

        // Replaced by a folder with content: nothing is removed, recursively or otherwise
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        try Data("theirs".utf8).write(to: file.appending(path: "keep.txt"))
        let folderIdentity = try #require(try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int)
        #expect(!Desktop.removeOwnFile(file, identity: identity))
        #expect(!Desktop.removeOwnFile(file, identity: "\(folderIdentity)"))
        #expect(FileManager.default.fileExists(atPath: file.appending(path: "keep.txt").path))
    }
}

@Suite @MainActor struct OwnedFilesTests {
    func key(_ url: URL) -> String { Desktop.canonicalPath(url) }

    @Test func theRecordIsOnDiskWhenTheFileHasItsName() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let store = sandbox.store()
        let favorite = sample("fav")
        #expect(await store.addFavorite(favorite))
        let file = sandbox.folder.appending(path: favorite.fileName(uhd: true))
        let identity = try #require(Desktop.fileIdentity(file))
        // Read by another instance, as at the next launch – without waiting for anything
        #expect(OwnedFiles(directory: sandbox.library.directory, migrating: store.prefs).files == [key(file): identity])
    }

    @Test func aFileDoesNotGetItsNameIfItsRecordCantBeSaved() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let support = sandbox.library.directory
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: support.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: support.path) }
        let store = sandbox.store()
        #expect(await !store.addFavorite(sample("fav")))
        // The image was downloaded and written, but not published
        #expect(FileManager.default.fileExists(atPath: sandbox.folder.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: sandbox.folder.path).isEmpty, "no file, no leftover")
        #expect(store.ownedFiles.files.isEmpty)
    }

    @Test func aFailedFinalCopyRecordIsRetriedWithoutAnotherChange() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let store = sandbox.store()
        let file = sandbox.file(sample("copy"))
        let (temporary, original) = try await Desktop.writePartial(Data("test".utf8), for: file)
        try await store.ownedFiles.update { $0[key(file)] = original }
        let published = try await FileTestSeams.$withoutExclusiveRename.withValue(true) {
            try await Desktop.publish(temporary, to: file)
        }
        let actual = try #require(published)
        let support = store.library.directory
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: support.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: support.path) }
        await #expect(throws: (any Error).self) { try await store.ownedFiles.update { $0[key(file)] = actual } }
        try #require(store.saveWarning != nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: support.path)
        store.prefs.set(Date.now, .lastAttempt)
        store.refresh(automatic: true)
        #expect(await eventually { store.saveWarning == nil })
        #expect(OwnedFiles(directory: support, migrating: store.prefs).files[key(file)] == actual)
    }

    @Test func entriesOfEarlierVersionsAreTakenOverOnce() throws {
        let path = "/elsewhere/2026-12-10_bing_Deer-1a2b3c4d_uhd.jpg"
        let sandbox = TestSandbox(defaults: ["ownedFiles": [path: "1:2"]])
        defer { sandbox.remove() }
        let store = sandbox.store()
        #expect(store.ownedFiles.files == [path: "1:2"] && !store.prefs.has(.ownedFiles))
        #expect(OwnedFiles(directory: sandbox.library.directory, migrating: store.prefs).files == [path: "1:2"])
    }

    @Test func aRecordThatCantBeReadIsNeverOverwritten() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let support = sandbox.library.directory
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let record = support.appending(path: OwnedFiles.fileName)
        let earlier = ["/elsewhere/2026-12-10_bing_Deer-1a2b3c4d_uhd.jpg": "1:2"]
        try JSONEncoder().encode(earlier).write(to: record)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: record.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: record.path) }
        let store = sandbox.store()
        #expect(store.ownedFiles.isUnreadable)
        let favorite = sample("fav")
        #expect(await !store.addFavorite(favorite), "not published without a record")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: record.path)
        #expect(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: record)) == earlier, "untouched")

        // Readable again: read first, then changed
        #expect(await store.addFavorite(favorite))
        let file = sandbox.folder.appending(path: favorite.fileName(uhd: true))
        let identity = try #require(Desktop.fileIdentity(file))
        let expected = earlier.merging([key(file): identity]) { $1 }
        #expect(store.ownedFiles.files == expected && !store.ownedFiles.isUnreadable)
        #expect(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: record)) == expected)
    }

    @Test func aBrokenRecordIsSetAside() throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let support = sandbox.library.directory
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try Data("[1".utf8).write(to: support.appending(path: OwnedFiles.fileName))
        let store = sandbox.store()
        #expect(store.ownedFiles.files.isEmpty && !store.ownedFiles.isUnreadable)
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: support.path).contains { $0.hasPrefix("\(OwnedFiles.fileName).broken-") })
    }

    @Test func writesOfTheSameFileShareTheFirstWriter() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let store = sandbox.store()
        let file = sandbox.folder.appending(path: sample("a").fileName(uhd: true))
        let gate = Gate()
        defer { gate.open() }
        let first = Task {
            try await store.writeOwned(file) {
                await gate.wait()
                return try await Desktop.writePartial(Data("first".utf8), for: file)
            }
        }
        try #require(await eventually { gate.isWaiting })
        var secondWrote = false
        let second = Task {
            try await store.writeOwned(file) {
                secondWrote = true
                return try await Desktop.writePartial(Data("second".utf8), for: file)
            }
        }
        gate.open()
        let results = (try await first.value, try await second.value)
        #expect(results == (true, true))
        #expect(try !secondWrote && Data(contentsOf: file) == Data("first".utf8))
        let identity = try #require(Desktop.fileIdentity(file))
        #expect(store.ownedFiles.files == [key(file): identity])
    }

    @Test func entriesInAnUnavailableFolderAreKept() async throws {
        let sandbox = TestSandbox(defaults: ["keepArchive": false])
        defer { sandbox.remove() }
        let unmounted = key(sandbox.directory.appending(path: "Volume/Wallglobe/2026-12-10_bing_Deer-1a2b3c4d_uhd.jpg"))
        let gone = key(sandbox.folder.appending(path: "2026-12-10_bing_Fox-1a2b3c4d_uhd.jpg"))
        sandbox.defaults.set([unmounted: "1:2", gone: "1:3"], forKey: "ownedFiles")
        try FileManager.default.createDirectory(at: sandbox.folder, withIntermediateDirectories: true)
        let store = sandbox.store()
        await store.cleanUpAndWait()
        #expect(store.ownedFiles.files.keys.sorted() == [unmounted], "only an entry whose folder says it is gone is dropped")
    }

    @Test func anotherVolumeAtTheSamePathCannotEraseTheRecord() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let store = sandbox.store()
        let image = sample("other")
        try sandbox.download(image)
        let other = "\(UUID().uuidString)/1/0.0"
        let recorded = [key(sandbox.file(image)): other, key(sandbox.file(sample("missing"))): other]
        try await store.ownedFiles.update { $0 = recorded }
        await store.cleanUpAndWait()
        #expect(store.ownedFiles.files == recorded)
    }

    @Test func quitDrainsTheFinalRecordOfACopy() async throws {
        let sandbox = TestSandbox()
        defer { sandbox.remove() }
        let store = sandbox.store()
        let file = sandbox.file(sample("quitting"))
        let gate = Gate()
        defer { gate.open() }
        let write = Task {
            try await FileTestSeams.$withoutExclusiveRename.withValue(true) {
                try await store.writeOwned(file) {
                    await gate.wait()
                    return try await Desktop.writePartial(Data("copy".utf8), for: file)
                }
            }
        }
        try #require(await eventually { gate.isWaiting && store.hasPendingWrites })
        let quit = Task { await store.finishPendingWrites() }
        await Task.yield()
        gate.open()
        await quit.value
        let actual = try #require(Desktop.fileIdentity(file))
        #expect(OwnedFiles(directory: store.library.directory, migrating: store.prefs).files[key(file)] == actual)
        #expect(try await write.value)
    }
}

/// Shorthands for the files of a store.
extension WallpaperStore {
    var ownedFiles: OwnedFiles { images.ownedFiles }

    func ensureDownloaded(
        _ wallpaper: Wallpaper, for use: DownloadUse = .user, anySize: Bool = false, quiet: Bool = false
    ) async -> URL? {
        await images.image(wallpaper, for: use, anySize: anySize, quiet: quiet)?.url
    }

    func writeOwned(_ file: URL, _ make: @escaping () async throws -> (partial: URL, identity: String)?) async throws -> Bool {
        try await images.writeOwned(file, make)
    }

    func cleanUp() { images.cleanUp() }
    func cleanUpAndWait() async { await images.cleanUpAndWait() }
}

/// The real access to chosen folders, counting what was started and not stopped yet.
@MainActor final class CountedFolderAccess {
    private var counts: [String: Int] = [:]

    func open(_ folder: URL) -> Int { counts[Desktop.canonicalPath(folder)] ?? 0 }
    var isBalanced: Bool { counts.values.allSatisfy { $0 == 0 } }

    var scope: SecurityScope {
        SecurityScope(
            start: { [self] url in
                guard url.startAccessingSecurityScopedResource() else { return false }
                counts[Desktop.canonicalPath(url), default: 0] += 1
                return true
            },
            stop: { [self] url in
                url.stopAccessingSecurityScopedResource()
                counts[Desktop.canonicalPath(url), default: 0] -= 1
            })
    }
}
