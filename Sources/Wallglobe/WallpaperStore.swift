import AppKit
import Observation
import ServiceManagement

/// The app's state and everything it does: fetching feeds, downloading, setting wallpapers, scheduling.
/// Persistence lives in `Preferences` and `Library`, decisions without side effects in `Plan`.
@Observable
final class WallpaperStore {
    enum Collection: String, CaseIterable, Identifiable {
        case recent, favorites
        var id: String { rawValue }
    }

    /// What rotation picks from.
    enum RotationPool: String, CaseIterable, Identifiable {
        case recent, favorites, downloaded
        var id: String { rawValue }
    }

    /// Rotation intervals in minutes (0: off). New daily images still arrive in between.
    static let rotationIntervals = [0, 60, 180, 360, 720]

    // MARK: Preferences

    var source: Source {
        didSet { prefs.set(source.rawValue, .source); feedChanged() }
    }
    var market: String {
        didSet { prefs.set(market, .market); feedChanged() }
    }
    var uhd: Bool {
        didSet { prefs.set(uhd, .uhd) }
    }
    var autoChange: Bool {
        didSet {
            prefs.set(autoChange, .autoChange)
            if autoChange { refresh(force: true, applyNewest: true) }
        }
    }
    var keepArchive: Bool {
        didSet { prefs.set(keepArchive, .keepArchive); cleanUp() }
    }
    var menuBarSymbol: String {
        didSet { prefs.set(menuBarSymbol, .menuBarSymbol) }
    }
    var showDockIcon: Bool {
        didSet { prefs.set(showDockIcon, .showDockIcon); applyDockPolicy(activate: true) }
    }
    /// Minutes between changes (0: off).
    var rotation: Int {
        didSet { prefs.set(rotation, .rotation); rotationRevision += 1; scheduleRotation() }
    }
    var rotationPool: RotationPool {
        didSet { prefs.set(rotationPool.rawValue, .rotationPool); rotationRevision += 1 }
    }
    /// Automatic changes put a different image on each display.
    var perDisplay: Bool {
        didSet { prefs.set(perDisplay, .perDisplay) }
    }
    /// Wallglobe's images on the desktop get a darker variant that macOS shows in Dark Mode.
    var dimInDarkMode: Bool {
        didSet {
            prefs.set(dimInDarkMode, .dimInDarkMode)
            dimmingRevision += 1
            let revision = dimmingRevision
            Task { await updateDimming(revision: revision) }
        }
    }
    /// The login item waits for approval in System Settings → General → Login Items.
    var launchAtLoginNeedsApproval: Bool {
        _ = loginItemCheck
        return SMAppService.mainApp.status == .requiresApproval
    }
    var launchAtLogin: Bool {
        get {
            access(keyPath: \.launchAtLogin)
            _ = loginItemCheck
            return SMAppService.mainApp.status != .notRegistered && SMAppService.mainApp.status != .notFound
        }
        set {
            withMutation(keyPath: \.launchAtLogin) {
                do {
                    if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                    if newValue, SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
                } catch {
                    report(error, String(localized: "Launch at login"))
                }
            }
        }
    }
    private(set) var folder: URL = Desktop.defaultFolder
    /// A custom folder is configured (even if it is currently unavailable).
    var hasCustomFolder: Bool { prefs.data(.folderBookmark) != nil }

    // MARK: State

    private(set) var history: [Wallpaper] = []
    private(set) var favorites: [Wallpaper] = []
    /// What the gallery shows.
    var collection: Collection = .recent {
        didSet {
            if collection != oldValue { index = 0 }
            outside = nil
        }
    }
    private(set) var index = 0
    /// An image shown in the gallery that is in neither list (a random pick from the archive); browsing
    /// goes back into the list.
    private(set) var outside: Wallpaper?
    /// The image Wallglobe last put on the main display (it may have been changed in System Settings since).
    private(set) var applied: Wallpaper?
    private(set) var errorMessage: String?
    /// Problems with the image folder; kept until resolved, refreshes don't clear it.
    private(set) var folderWarning: String?
    private(set) var previews: [String: NSImage] = [:]
    private(set) var failedPreviews: Set<String> = []
    /// What the screens show right now (refreshed on events, not on every redraw); `nil`: unreadable.
    private(set) var shownWallpapers: [URL?] = []
    /// While > 0 (an open or save panel is up, the Dock icon is being switched), the popover and the
    /// window stay open even though they lose focus.
    private(set) var holdingUI = 0 {
        // Synchronously, before the panel or the policy switch takes the focus
        didSet { if (holdingUI > 0) != (oldValue > 0) { onHoldChange?(holdingUI > 0) } }
    }
    @ObservationIgnored var onHoldChange: ((Bool) -> Void)?
    /// Bumped when the login item may have changed in System Settings.
    private(set) var loginItemCheck = 0
    private(set) var refreshing = false
    private var applying = 0
    var isApplying: Bool { applying > 0 }
    var busy: Bool { refreshing || applying > 0 }

    var gallery: [Wallpaper] { collection == .favorites ? favorites : history }
    var current: Wallpaper? { outside ?? (gallery.indices.contains(index) ? gallery[index] : nil) }
    var canShowOlder: Bool { outside != nil ? !gallery.isEmpty : index < gallery.count - 1 }
    var canShowNewer: Bool { outside == nil && index > 0 }
    var hasMultipleDisplays: Bool { NSScreen.screens.count > 1 }

    #if DEBUG
        /// Snapshot mode: never touch the real desktop.
        var dryRun = false
    #endif

    @ObservationIgnored let prefs: Preferences
    @ObservationIgnored let library: Library
    @ObservationIgnored private let client: any WallpaperService
    /// `~/Pictures/Wallglobe`, unless the user chose another folder.
    @ObservationIgnored private let defaultFolder: URL
    /// No automatic work while the Mac sleeps, the screens sleep or another user is active.
    @ObservationIgnored private var sessionActive = true
    @ObservationIgnored private var reapplyTask: Task<Void, Never>?
    /// Bumped when source or region change, so that work for the old feed is dropped.
    @ObservationIgnored private var generation = 0
    /// Bumped for every apply, so that a slow download can't override a newer choice.
    @ObservationIgnored private var applySequence = 0
    /// The sequence number of the last apply the user asked for.
    @ObservationIgnored private var lastUserApply = 0
    /// Bumped when the rotation settings change, so that a slow rotation for the old settings is dropped.
    @ObservationIgnored private var rotationRevision = 0
    /// Bumped when dimming is switched, so that a slow switch can't undo a later one.
    @ObservationIgnored private var dimmingRevision = 0
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    /// A request that came in while a refresh was running: force/applyNewest add up, it stays automatic
    /// (Low Data Mode, cancelled on sleep) only if all merged requests were.
    @ObservationIgnored private var pendingRefresh: (force: Bool, applyNewest: Bool, automatic: Bool)?
    @ObservationIgnored private var automaticRefreshRunning = false
    @ObservationIgnored private var downloads: [String: Task<URL?, Never>] = [:]
    /// Downloads started by background work (cancelled when the Mac goes to sleep).
    @ObservationIgnored private var automaticDownloads: Set<String> = []
    @ObservationIgnored private var scopedFolder: URL?
    @ObservationIgnored private var scheduler: NSBackgroundActivityScheduler?
    @ObservationIgnored private var rotationScheduler: NSBackgroundActivityScheduler?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init(
        preferences: Preferences = Preferences(), library: Library = Library(), client: any WallpaperService = WallpaperClient(),
        folder: URL = Desktop.defaultFolder
    ) {
        prefs = preferences
        self.library = library
        self.client = client
        defaultFolder = folder
        self.folder = folder
        source = Source(rawValue: preferences.string(.source) ?? "") ?? .bing
        market =
            preferences.string(.market).flatMap { WallpaperClient.markets.contains($0) ? $0 : nil } ?? WallpaperClient.defaultMarket
        uhd = preferences.bool(.uhd, default: true)
        autoChange = preferences.bool(.autoChange, default: true)
        keepArchive = preferences.bool(.keepArchive, default: true)
        menuBarSymbol =
            preferences.string(.menuBarSymbol).flatMap { s in MenuBarSymbol.all.first { $0.name == s }?.name } ?? MenuBarSymbol.all[0].name
        showDockIcon = preferences.bool(.showDockIcon, default: false)
        rotation = preferences.int(.rotation).flatMap { Self.rotationIntervals.contains($0) ? $0 : nil } ?? 0
        rotationPool = RotationPool(rawValue: preferences.string(.rotationPool) ?? "") ?? .recent
        perDisplay = preferences.bool(.perDisplay, default: false)
        dimInDarkMode = preferences.bool(.dimInDarkMode, default: false)
        history = library.history(source: source, market: market)
        favorites = library.favorites
    }

    // MARK: Lifecycle

    func start() {
        applyDockPolicy(activate: false)
        resolveFolder()
        let folder = folder
        Task { await Desktop.removeStalePartials(in: folder) }
        // Images seen before the archive existed keep their titles
        library.addToArchive(library.allHistories() + favorites)
        applied = prefs.string(.appliedID).flatMap(wallpaper(withID:))
        if let id = applied?.id, let i = history.firstIndex(where: { $0.id == id }) { index = i }
        updateShownWallpapers()
        observeSystem()
        scheduleChecks()
        scheduleRotation()
        // Not forced: a restart within the hour doesn't cause another request
        refresh(force: history.isEmpty)
    }

    /// The OS runs this check about once an hour at a time that suits it (coalesced with other work,
    /// never waking the Mac). It only uses the network when something is due, see `isDue`.
    private func scheduleChecks() {
        scheduler = schedule("check", every: 60 * 60, rotation: false) { store in
            await store.refreshAndWait(automatic: true)
        }
    }

    private func scheduleRotation() {
        rotationScheduler?.invalidate()
        rotationScheduler = nil
        guard rotation > 0 else { return }
        let interval = TimeInterval(rotation * 60)
        rotationScheduler = schedule("rotate", every: interval, rotation: true) { store in
            await store.rotateIfDue()
        }
    }

    private func schedule(
        _ name: String, every interval: TimeInterval, rotation: Bool,
        _ work: @escaping @MainActor (WallpaperStore) async -> Void
    ) -> NSBackgroundActivityScheduler {
        let s = NSBackgroundActivityScheduler(identifier: "io.github.spielkind.wallglobe.\(name)")
        s.repeats = true
        s.interval = interval
        s.tolerance = interval / 10
        s.qualityOfService = .utility
        s.schedule { [weak self] done in
            Task { @MainActor in
                // macOS asks to defer (e.g. on battery under load, or going to sleep): try again later
                guard let self, (rotation ? self.rotationScheduler : self.scheduler)?.shouldDefer != true else { return done(.deferred) }
                // While the screens sleep there's nothing to do; waking up triggers a check anyway
                guard self.sessionActive else { return done(.finished) }
                await work(self)
                done(.finished)
            }
        }
        return s
    }

    private func observeSystem() {
        let ws = NSWorkspace.shared.notificationCenter
        func on(_ center: NotificationCenter, _ name: Notification.Name, _ action: @escaping @MainActor (WallpaperStore) -> Void) {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { if let self { action(self) } }
                })
        }
        // Coming back (wake, screens wake, unlock, user switch): check – only if something is due
        for name in [
            NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification,
        ] {
            on(ws, name) { store in
                store.sessionActive = true
                store.refresh(automatic: true)
                Task { await store.rotateIfDue() }
            }
        }
        // Going away: stop automatic work so it never holds up sleep
        for name in [
            NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
        ] {
            on(ws, name) { $0.pauseAutomaticWork() }
        }
        on(ws, NSWorkspace.activeSpaceDidChangeNotification) { $0.scheduleReapply() }
        on(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification) { $0.scheduleReapply() }
    }

    private func pauseAutomaticWork() {
        sessionActive = false
        reapplyTask?.cancel()
        for key in automaticDownloads { downloads[key]?.cancel() }
        if automaticRefreshRunning {
            refreshTask?.cancel()
            refreshTask = nil
            pendingRefresh = nil
            generation += 1  // drops the cancelled work's results
            refreshing = false
        }
    }

    // MARK: Refresh

    /// Fetches the feed if due (or forced). With auto-change on, a newly published image is applied once;
    /// `applyNewest` applies the newest image even if it was applied before (after switching feeds).
    func refresh(force: Bool = false, applyNewest: Bool = false, automatic: Bool = false) {
        if automatic && (!sessionActive || !isDue(now: .now)) { return }
        if refreshTask != nil {
            // One refresh at a time; remember the request and run it afterwards
            let pending = pendingRefresh
            pendingRefresh = (
                force || pending?.force == true, applyNewest || pending?.applyNewest == true,
                automatic && (pending?.automatic ?? true)
            )
            return
        }
        let generation = generation
        automaticRefreshRunning = automatic
        refreshTask = Task {
            await runRefresh(force: force, applyNewest: applyNewest, automatic: automatic, generation: generation)
            guard generation == self.generation else { return }
            refreshTask = nil
            if let next = pendingRefresh {
                pendingRefresh = nil
                refresh(force: next.force, applyNewest: next.applyNewest, automatic: next.automatic)
                return
            }
            // Work that waited for the refresh: a due rotation (skipped while refreshing), missing favorites
            await rotateIfDue()
            await downloadMissingFavorites()
        }
    }

    func refreshAndWait(force: Bool = false, automatic: Bool = false) async {
        refresh(force: force, automatic: automatic)
        while let task = refreshTask {
            await task.value
            if refreshTask == task { break }
        }
    }

    private func runRefresh(force: Bool, applyNewest: Bool, automatic: Bool, generation: Int) async {
        let now = Date.now
        // Not due, or a failed attempt less than 10 minutes ago: nothing to do (no network)
        if !force, !isDue(now: now) { return }
        prefs.set(now, .lastAttempt)
        refreshing = true
        defer { if generation == self.generation { refreshing = false } }
        let source = source, market = market
        do {
            var fetched = try await client.fetch(source, market: market, automatic: automatic)
            guard generation == self.generation, !Task.isCancelled else { return }
            if source == .spotlight {
                // Spotlight repeats images on later days; an image seen before keeps its first day, so its
                // downloaded file (named after that day) is found again
                let archived = Dictionary(library.archive.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                fetched = fetched.map { new in archived[new.id].map { new.withDay($0.day) } ?? new }
            }
            prefs.set(Date.now, .lastCheck)
            let selectedID = current?.id
            let merged = Self.merge(fetched, into: history, source: source)
            if merged != history {
                history = merged
                library.saveHistory(history, source: source, market: market)
                library.addToArchive(history)
            }
            prunePreviews()
            errorMessage = nil
            log.notice("Fetched \(fetched.count) \(source.rawValue, privacy: .public) images for \(market, privacy: .public)")
            if collection == .recent { index = selectedID.flatMap { id in history.firstIndex { $0.id == id } } ?? 0 }
            if autoChange, let newest = history.first, applyNewest || newest.id != prefs.string(.autoAppliedID) {
                let images = perDisplay ? Plan.daily(history, count: NSScreen.screens.count) : [newest]
                let outcome = await apply(images, reason: .daily, generation: generation)
                guard generation == self.generation, !Task.isCancelled else { return }
                switch outcome {
                case .applied:
                    prefs.set(newest.id, .autoAppliedID)
                    // The new image of the day stays for a full rotation interval
                    prefs.set(Date.now, .lastRotation)
                    if collection == .recent { index = history.firstIndex { $0.id == newest.id } ?? 0 }
                case .replacedByUserChoice:
                    prefs.set(newest.id, .autoAppliedID)  // the user's pick wins; don't apply this one later
                case .invalidated, .failed:
                    break  // retried with the next due check
                }
            }
            if merged != history || !keepArchive { cleanUp() }
        } catch {
            guard !Task.isCancelled, generation == self.generation, (error as? URLError)?.code != .cancelled else { return }
            // Offline, slow or Low Data Mode during a background check: try again later, no error message
            if automatic, WallpaperClient.isTransient(error) { return }
            report(error, String(localized: "Refresh"))
        }
    }

    /// Bing publishes once a day (at midnight in the market). After that moment Wallglobe checks once and,
    /// if the image isn't there yet, every 30 minutes until it is – about one or two requests a day.
    /// Spotlight has no schedule; it is checked once a day.
    private func isDue(now: Date) -> Bool {
        if let attempt = prefs.date(.lastAttempt), (0..<10 * 60).contains(now.timeIntervalSince(attempt)) { return false }
        // A new image that couldn't be applied yet (download failed or was cancelled by sleep) is retried
        let pendingApply = autoChange && history.first.map { $0.id != prefs.string(.autoAppliedID) } == true
        return pendingApply
            || Self.isDue(source: source, lastCheck: prefs.date(.lastCheck), nextPublication: nextPublication, now: now)
    }

    nonisolated static func isDue(
        source: Source, lastCheck: Date?, nextPublication: Date?, now: Date, calendar: Calendar = .current
    ) -> Bool {
        guard let last = lastCheck, last <= now else { return true }  // never checked, or clock set back
        switch source {
        case .spotlight:
            return !calendar.isDate(last, inSameDayAs: now)
        case .bing:
            guard let next = nextPublication else { return now.timeIntervalSince(last) >= 60 * 60 }
            guard now >= next else { return false }
            return last < next || now.timeIntervalSince(last) >= 30 * 60
        }
    }

    /// When Bing will publish the next image: 24 hours after the newest one.
    var nextPublication: Date? {
        guard source == .bing else { return nil }
        return history.compactMap(\.published).max()?.addingTimeInterval(24 * 60 * 60)
    }

    private func feedChanged() {
        generation += 1
        refreshTask?.cancel()
        refreshTask = nil
        pendingRefresh = nil
        refreshing = false
        prefs.remove(.lastCheck)
        prefs.remove(.lastAttempt)
        history = library.history(source: source, market: market)
        if collection == .recent { index = 0 }
        prunePreviews()
        refresh(force: true, applyNewest: true)
    }

    nonisolated static func merge(_ fetched: [Wallpaper], into old: [Wallpaper], source: Source) -> [Wallpaper] {
        guard source == .spotlight else { return fetched.sorted { $0.day > $1.day } }
        let known = Set(old.map(\.id))
        return Array((fetched.filter { !known.contains($0.id) } + old).prefix(12))
    }

    // MARK: Gallery

    func select(offset: Int) {
        if outside != nil {
            outside = nil  // back into the list, at the image shown before
            return
        }
        index = min(max(index + offset, 0), max(gallery.count - 1, 0))
    }

    /// Shows an image in the gallery: in the list it belongs to, or on its own if it is in none.
    func focus(_ wallpaper: Wallpaper) {
        if let i = gallery.firstIndex(where: { $0.id == wallpaper.id }) {
            outside = nil
            index = i
        } else if let i = history.firstIndex(where: { $0.id == wallpaper.id }) {
            collection = .recent
            index = i
        } else if let i = favorites.firstIndex(where: { $0.id == wallpaper.id }) {
            collection = .favorites
            index = i
        } else {
            outside = wallpaper
        }
    }

    func show(_ collection: Collection) {
        self.collection = collection == .favorites && favorites.isEmpty ? .recent : collection
    }

    /// Whether the image is on every screen right now (it may have been changed in System Settings).
    func isOnDesktop(_ wallpaper: Wallpaper) -> Bool {
        let files = ownFiles(of: wallpaper)
        return !shownWallpapers.isEmpty && shownWallpapers.allSatisfy { $0.map(files.contains) == true }
    }

    /// Whether the image is on at least one screen.
    func isShown(_ wallpaper: Wallpaper) -> Bool {
        let files = ownFiles(of: wallpaper)
        return shownWallpapers.contains { $0.map(files.contains) == true }
    }

    private func ownFiles(of wallpaper: Wallpaper) -> Set<URL> {
        Set(wallpaper.allFileNames.map { folder.appending(path: $0).standardizedFileURL })
    }

    /// Re-reads what the screens show (on opening the menu and after changes).
    func updateShownWallpapers() {
        let shown = NSScreen.screens.map { NSWorkspace.shared.desktopImageURL(for: $0)?.standardizedFileURL }
        if shown != shownWallpapers { shownWallpapers = shown }  // no redraw when nothing changed
        // What the main display shows now – it may have been changed in System Settings or on another Space,
        // or its metadata may only have arrived with the last refresh
        let main = wallpaper(showing: shown.first ?? nil)
        if main?.id != applied?.id { applied = main }
    }

    /// The Wallglobe image a desktop picture belongs to (also its dimmed variant), if any.
    private func wallpaper(showing url: URL?) -> Wallpaper? {
        guard let url, Desktop.isOwnFileName(url.lastPathComponent, includingLegacy: true) else { return nil }
        let parent = url.deletingLastPathComponent().standardizedFileURL.path(percentEncoded: false)
        guard
            ownFolders.contains(where: {
                $0.standardizedFileURL.path(percentEncoded: false).trimmingSuffix("/") == parent.trimmingSuffix("/")
            })
        else { return nil }
        let name = Desktop.undimmedName(url.lastPathComponent)
        let matches: (Wallpaper) -> Bool = { $0.fileNames.contains(name) }
        return history.first(where: matches) ?? favorites.first(where: matches) ?? library.archive.first(where: matches)
    }

    /// Counts how often the menu was opened, so previews released on closing are loaded again.
    private(set) var menuOpenCount = 0

    func menuOpened() {
        menuOpenCount += 1
        loginItemCheck += 1
        updateShownWallpapers()
        if collection == .favorites && favorites.isEmpty { collection = .recent }
    }

    /// Called when the menu closes: decoded previews are the app's biggest memory use.
    /// Keeps the current image's preview (re-creating it on every open costs more than its ~1.4 MB).
    func releasePreviews() {
        let keep = current?.id
        previews = previews.filter { $0.key == keep }
    }

    /// Spotlight has no small previews; its 4K image (~4 MB) is only loaded when asked for.
    func needsPreviewDownload(_ wallpaper: Wallpaper) -> Bool {
        wallpaper.thumbnailURL == nil && cachedFile(for: wallpaper, uhd: false) == nil
    }

    func preview(for wallpaper: Wallpaper, download: Bool = false) async {
        guard previews[wallpaper.id] == nil else { return }
        var file = cachedFile(for: wallpaper, uhd: false)
        var data: Data?
        if file == nil {
            if let thumbnail = wallpaper.thumbnailURL {
                data = try? await client.getImage(thumbnail, automatic: false)
            } else if download {
                // The full image is cached, so applying it later needs no second download
                file = await ensureDownloaded(wallpaper)
            } else {
                return
            }
        }
        if Task.isCancelled { return }  // browsed on – not a failure
        failedPreviews.remove(wallpaper.id)
        // Sized for the preview (392 pt wide at 2x), not the 4K original
        guard let image = await Desktop.thumbnail(of: file, data: data, maxPixel: 800) else {
            failedPreviews.insert(wallpaper.id)
            return
        }
        let gallery = gallery
        previews[wallpaper.id] = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        guard let position = gallery.firstIndex(where: { $0.id == wallpaper.id }) else {
            // Shown outside the lists: keep it and whatever the list shows
            previews = previews.filter { $0.key == wallpaper.id || $0.key == (gallery.indices.contains(index) ? gallery[index].id : nil) }
            return
        }
        // Keep only the current image and its neighbours
        let nearby = Set(gallery[max(0, position - 1)...min(gallery.count - 1, position + 1)].map(\.id))
        previews = previews.filter { nearby.contains($0.key) }
    }

    private func prunePreviews() {
        let ids = Set(history.map(\.id) + favorites.map(\.id))
        previews = previews.filter { ids.contains($0.key) }
        failedPreviews.formIntersection(ids)
    }

    // MARK: Favorites

    func isFavorite(_ wallpaper: Wallpaper) -> Bool { favorites.contains { $0.id == wallpaper.id } }

    /// Favorites are downloaded right away and never cleaned up, so they stay available offline.
    func toggleFavorite(_ wallpaper: Wallpaper) {
        if isFavorite(wallpaper) {
            let selected = current?.id
            favorites.removeAll { $0.id == wallpaper.id }
            library.favorites = favorites
            if collection == .favorites {
                if favorites.isEmpty {
                    collection = .recent
                } else {
                    index = min(selected.flatMap { id in favorites.firstIndex { $0.id == id } } ?? index, favorites.count - 1)
                }
            }
            prunePreviews()
            cleanUp()
        } else {
            favorites.insert(wallpaper, at: 0)
            library.favorites = favorites
            library.addToArchive([wallpaper])
            if collection == .favorites { index += 1 }  // stay on the image shown
            Task { _ = await ensureDownloaded(wallpaper) }
        }
    }

    // MARK: Actions

    func applyCurrent(on screen: NSScreen? = nil) {
        guard let current else { return }
        Task { await apply([current], target: screen.map { .screen(Desktop.key(of: $0)) } ?? .allScreens, reason: .user) }
    }

    /// The newest image of the day, on every display (or the days before on the others, see `perDisplay`).
    @discardableResult
    func applyNewest() async -> Bool {
        if history.isEmpty { await refreshAndWait(force: true) }
        guard !history.isEmpty else { return false }
        let images = perDisplay ? Plan.daily(history, count: NSScreen.screens.count) : [history[0]]
        return await apply(images, reason: .user) == .applied
    }

    /// A random image that is already downloaded – works offline. Falls back to the recent images.
    @discardableResult
    func applyRandom() async -> Bool {
        let downloaded = pool(.downloaded)
        let picks = randomPicks(from: randomPool(downloaded: downloaded))
        guard !picks.isEmpty else { return false }
        if await apply(picks, reason: .user, anySize: true) == .applied {
            focus(picks[0])  // the preview follows
            return true
        }
        // Not downloaded and the network is away: a downloaded one instead
        let offline = randomPicks(from: downloaded, preferring: [])
        guard !offline.isEmpty, offline.map(\.id) != picks.map(\.id),
            await apply(offline, reason: .user, anySize: true) == .applied
        else { return false }
        focus(offline[0])
        return true
    }

    /// Everything available: the downloaded images and the known ones of the last 30 days (archive).
    func randomPool(downloaded: [Wallpaper]) -> [Wallpaper] {
        let since = Wallpaper.dayFormat.string(from: Date.now.addingTimeInterval(-30 * 24 * 60 * 60))
        return Plan.randomPool(downloaded: downloaded, archive: library.archive, source: source, since: since)
    }

    private func rotateIfDue() async {
        guard rotation > 0, sessionActive,
            Plan.isRotationDue(last: prefs.date(.lastRotation), interval: TimeInterval(rotation * 60), now: .now)
        else { return }
        // Not while the new image of the day is being fetched or set – it has priority
        guard !refreshing, !isApplying else { return }
        // Downloaded images first: rotation then works offline and right after wake, before the network is back
        let pool = pool(rotationPool)
        let count = perDisplay ? NSScreen.screens.count : 1
        let onScreen = Set(pool.filter(isShown).map(\.id))
        let downloaded = pool.filter { cachedFile(for: $0, uhd: false) != nil }
        // Enough downloaded images that aren't on screen: use those; otherwise the whole pool (downloads)
        let unseenDownloaded = downloaded.filter { !onScreen.contains($0.id) }
        // Downloaded images not on screen first, then others not on screen (they may need a download)
        let picks = randomPicks(from: unseenDownloaded.count >= count ? downloaded : pool, preferring: Set(downloaded.map(\.id)))
        // Nothing new to show (e.g. a pool of one): leave the wallpaper and the clock alone
        guard !picks.isEmpty, !picks.allSatisfy({ onScreen.contains($0.id) }) else { return }
        if await apply(picks, reason: .rotation, generation: generation, anySize: true) == .applied {
            prefs.set(Date.now, .lastRotation)
            focus(picks[0])
        }
    }

    private func randomPicks(from pool: [Wallpaper], preferring preferred: Set<String> = []) -> [Wallpaper] {
        let onScreen = Set(pool.filter(isShown).map(\.id))
        var generator = SystemRandomNumberGenerator()
        return Plan.randomPick(
            from: pool, count: perDisplay ? NSScreen.screens.count : 1, avoiding: onScreen, preferring: preferred,
            using: &generator)
    }

    /// Images to rotate through. "Downloaded" are those in the archive with a file in the folder.
    func pool(_ pool: RotationPool) -> [Wallpaper] {
        switch pool {
        case .recent: return history
        case .favorites: return favorites
        case .downloaded:
            // One folder listing instead of a file check per archived image (the folder may be on a network drive)
            let names = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? [])
            return library.archive.filter { $0.fileNames.contains(where: names.contains) }
        }
    }

    func saveCopy() async {
        guard let current, let file = await ensureDownloaded(current) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(current.day) \(current.title).jpg"
        panel.allowedContentTypes = [.jpeg]
        guard await present(panel) == .OK, let target = panel.url else { return }
        guard target.resolvingSymlinksInPath().standardizedFileURL != file.resolvingSymlinksInPath().standardizedFileURL else {
            errorMessage = String(localized: "The image is already saved at this location.")
            return
        }
        do {
            // Only an atomic write: an existing file is replaced by the complete copy or left untouched
            try await Desktop.copy(file, to: target)
            // A copy the user saved is theirs – never clean it up, even if it has one of our names
            prefs.ownedFiles[target.standardizedFileURL.path(percentEncoded: false)] = nil
        } catch { report(error, String(localized: "Save")) }
    }

    func openFullSize() async {
        guard let current, let file = await ensureDownloaded(current) else { return }
        NSWorkspace.shared.open(file)
    }

    func revealInFinder() async {
        guard let current, let file = await ensureDownloaded(current) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }

    func openInfo() {
        // Checked again here: only https links ever reach the browser
        if let link = current?.infoURL.flatMap({ WallpaperClient.webLink($0.absoluteString) }) {
            NSWorkspace.shared.open(link)
        }
    }

    /// The file of the image on the main display, for Shortcuts.
    func appliedFile() async -> URL? {
        guard let applied else { return nil }
        // The picture on the main display (the JPEG behind a dimmed variant), else a copy in the folder
        if let shown = shownWallpapers.first ?? nil {
            let jpeg = shown.deletingLastPathComponent().appending(path: Desktop.undimmedName(shown.lastPathComponent))
            if FileManager.default.isReadableFile(atPath: jpeg.path) { return jpeg }
        }
        return await ensureDownloaded(applied, anySize: true)
    }

    /// Adds a favorite and waits until it is downloaded (for Shortcuts).
    func addFavorite(_ wallpaper: Wallpaper) async -> Bool {
        if !isFavorite(wallpaper) { toggleFavorite(wallpaper) }
        return await ensureDownloaded(wallpaper, anySize: true) != nil
    }

    func chooseFolder() async {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.prompt = String(localized: "Choose")
        guard await present(panel) == .OK, let url = panel.url else { return }
        do {
            let bookmark = try url.bookmarkData(options: .withSecurityScope)
            // Only switch when the new folder is actually usable
            var stale = false
            let resolved = try URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, bookmarkDataIsStale: &stale)
            guard resolved.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
            resolved.stopAccessingSecurityScopedResource()
            prefs.set(bookmark, .folderBookmark)
            folderChanged()
        } catch { report(error, String(localized: "Choose folder")) }
    }

    func resetFolder() {
        prefs.remove(.folderBookmark)
        folderChanged()
    }

    // MARK: Applying

    enum ApplyResult {
        case applied
        /// The user chose another image while this one was loading.
        case replacedByUserChoice
        /// The feed changed or the automatic change was switched off meanwhile.
        case invalidated
        case failed
    }

    enum ApplyReason { case user, daily, rotation }

    enum Target: Equatable {
        case allScreens
        case screen(String)
    }

    /// Downloads (if needed) and sets the images: one on every screen, or one per screen in screen order
    /// (repeating if there are fewer images). Skipped when a newer choice or a feed change came in meanwhile.
    @discardableResult
    private func apply(
        _ wallpapers: [Wallpaper], target: Target = .allScreens, reason: ApplyReason, generation: Int? = nil,
        anySize: Bool = false
    ) async -> ApplyResult {
        guard let first = wallpapers.first else { return .failed }
        let generation = generation ?? self.generation
        let rotationRevision = rotationRevision
        applySequence += 1
        let sequence = applySequence
        if reason == .user { lastUserApply = sequence }
        applying += 1
        defer { applying -= 1 }
        #if DEBUG
            if dryRun { return .applied }  // snapshot mode: no download, no desktop change
        #endif
        // Checked after every wait and right before the desktop changes: downloads and dimming take time
        func stillWanted() -> ApplyResult? {
            switch reason {
            case .user: break
            case .daily: guard generation == self.generation, autoChange else { return .invalidated }
            case .rotation:
                guard rotation > 0, sessionActive, rotationRevision == self.rotationRevision, generation == self.generation else {
                    return .invalidated
                }
            }
            guard sequence != applySequence else { return nil }
            // Only the user's own choice counts as "replaced"; a rotation in between just invalidates it
            return lastUserApply > sequence ? .replacedByUserChoice : .invalidated
        }
        // The first image (main display) is required; one for another display that fails to load just
        // leaves that display as it is
        var files: [URL?] = []
        for wallpaper in wallpapers {
            files.append(await ensureDownloaded(wallpaper, automatic: reason != .user, anySize: anySize))
            if let outcome = stillWanted() { return outcome }
        }
        guard files.first != nil, files[0] != nil else { return .failed }
        var shown: [URL?] = []
        for file in files {
            if let file { shown.append(await desktopFile(for: file)) } else { shown.append(nil) }
        }
        if let outcome = stillWanted() { return outcome }
        if !dimInDarkMode { shown = files }  // switched off while the variants were being made

        let screens = NSScreen.screens
        var assignment: [String: URL] = [:]
        switch target {
        case .screen(let key):
            // The display may have been unplugged while the image was loading
            guard screens.contains(where: { Desktop.key(of: $0) == key }) else { return .failed }
            assignment[key] = shown[0]
        case .allScreens:
            for (i, screen) in screens.enumerated() { assignment[Desktop.key(of: screen)] = shown[i % shown.count] }
        }
        let mainFile = shown[0]!
        let (succeeded, error) = Desktop.applyEach { assignment[Desktop.key(of: $0)] }
        // What did change is remembered even if another screen failed
        if !succeeded.isEmpty {
            record(assignment.filter { succeeded.contains($0.key) }, target: target, main: first, mainFile: mainFile, screens: screens)
            // A picked image stays for a full rotation interval
            if reason == .user { prefs.set(Date.now, .lastRotation) }
            updateShownWallpapers()
            cleanUp()
        }
        if let error { report(error, String(localized: "Set wallpaper")) } else { errorMessage = nil }
        log.notice("Applied \(wallpapers.count) image(s) for \(String(describing: reason), privacy: .public)")
        // The main display decides: done once it shows the image, even if another display failed (no
        // endless retries of the daily image for one display that keeps failing)
        return screens.first.map { succeeded.contains(Desktop.key(of: $0)) } == true ? .applied : .failed
    }

    /// Remembers what is where, for new Spaces and displays and to keep the files from being cleaned up.
    private func record(_ assignment: [String: URL], target: Target, main: Wallpaper, mainFile: URL, screens: [NSScreen]) {
        let mainKey = screens.first.map(Desktop.key(of:))
        let paths = assignment.mapValues(\.path)
        switch target {
        case .allScreens:
            if let mainKey, paths[mainKey] != nil { prefs.set(mainFile.path, .appliedPath) }
            // With an image per display, a display that is unplugged right now or failed keeps its own
            let kept = perDisplay ? prefs.screenFiles.filter { paths[$0.key] == nil } : [:]
            let all = kept.merging(paths) { $1 }
            // One map entry less only after a complete apply of one image everywhere, with nothing kept for later
            let uniform = kept.isEmpty && paths.count == screens.count && Set(paths.values).count <= 1
            prefs.screenFiles = uniform ? [:] : all
        case .screen(let key):
            if prefs.string(.appliedPath) == nil { prefs.set(paths[key]!, .appliedPath) }
            prefs.screenFiles = prefs.screenFiles.merging(paths) { $1 }
        }
        // Only when the main display really shows it
        if let mainKey, paths[mainKey] != nil {
            applied = main
            prefs.set(main.id, .appliedID)
        }
        // Inactive Spaces may still show earlier images; keep the recent ones from being cleaned up
        let recent = Array(Set(paths.values)) + prefs.strings(.appliedFiles)
        var seen = Set<String>()
        prefs.set(Array(recent.filter { seen.insert($0).inserted }.prefix(16)), .appliedFiles)
    }

    /// The file to put on the desktop: the image itself, or its light/dark variant when dimming is on.
    private func desktopFile(for file: URL) async -> URL {
        guard dimInDarkMode else { return file }
        let dimmed = file.deletingLastPathComponent().appending(path: Desktop.dimmedName(file.lastPathComponent))
        let path = dimmed.standardizedFileURL.path(percentEncoded: false)
        do {
            if try await Dimming.makeAppearanceImage(from: file, to: dimmed) {
                prefs.ownedFiles[path] = Desktop.fileIdentity(dimmed)
                return dimmed
            }
            // Something was there already: use it only if Wallglobe made it, never adopt someone else's file
            if let identity = prefs.ownedFiles[path], identity == Desktop.fileIdentity(dimmed) { return dimmed }
            return file
        } catch {
            log.error("Dimming failed: \((error as NSError).code, privacy: .public)")
            return file
        }
    }

    /// After switching dimming: swaps Wallglobe's images on the desktop for their (un)dimmed variant.
    private func updateDimming(revision: Int) async {
        #if DEBUG
            if dryRun { return }
        #endif
        let sequence = applySequence
        let ownFolders = ownFolders
        func counterpart(_ path: String) async -> String? {
            let url = URL(filePath: path)
            guard isManaged(url) else { return nil }
            let jpeg = url.deletingLastPathComponent().appending(path: Desktop.undimmedName(url.lastPathComponent))
            guard !Desktop.isMissing(jpeg) else { return nil }
            return await desktopFile(for: jpeg).path
        }
        var replacements: [URL: URL] = [:]
        // What the screens show now – the Space may have changed since the menu was opened
        for case let shown? in Desktop.shownWallpapers where Desktop.isReplaceable(shown, ownFolders: ownFolders) {
            if let path = await counterpart(shown.path) { replacements[shown] = URL(filePath: path) }
        }
        var appliedPath: String?
        if let path = prefs.string(.appliedPath) { appliedPath = await counterpart(path) }
        var screenFiles = prefs.screenFiles
        for (key, path) in screenFiles { if let new = await counterpart(path) { screenFiles[key] = new } }
        // Switched again while the variants were being made: the newer switch does the job
        guard revision == dimmingRevision else { return }
        // An image applied meanwhile already has the right variant and its own bookkeeping
        if sequence == applySequence {
            if let path = appliedPath { prefs.set(path, .appliedPath) }
            prefs.screenFiles = screenFiles
        }
        do {
            try Desktop.apply { screen in
                NSWorkspace.shared.desktopImageURL(for: screen).flatMap { replacements[$0.standardizedFileURL] }
            }
        } catch { report(error, String(localized: "Set wallpaper")) }
        // Remembered like any other applied image (inactive Spaces may keep showing them)
        let recent = replacements.values.map(\.path) + prefs.strings(.appliedFiles)
        var seen = Set<String>()
        prefs.set(Array(recent.filter { seen.insert($0).inserted }.prefix(16)), .appliedFiles)
        updateShownWallpapers()
        cleanUp()
    }

    /// New Spaces and newly connected displays get Wallglobe's image – but only while Wallglobe manages
    /// the wallpaper, and only where the macOS default or an earlier Wallglobe image is shown.
    /// Space switches and display changes often come in bursts: handle them once they have settled.
    private func scheduleReapply() {
        reapplyTask?.cancel()
        reapplyTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            reapply()
            updateShownWallpapers()
        }
    }

    private func reapply() {
        #if DEBUG
            if dryRun { return }
        #endif
        guard autoChange || rotation > 0, sessionActive else { return }
        let screenFiles = prefs.screenFiles, fallback = prefs.string(.appliedPath)
        let ownFolders = ownFolders
        try? Desktop.apply(
            { [self] screen in
                // Only Wallglobe's own images in its folders – the stored paths could have been edited
                (screenFiles[Desktop.key(of: screen)] ?? fallback).map { URL(filePath: $0) }.flatMap { isManaged($0) ? $0 : nil }
            }, onlyReplacing: { Desktop.isReplaceable($0, ownFolders: ownFolders) })
    }

    /// One of Wallglobe's images (or dimmed variants) in its current or default folder, as a regular file.
    private func isManaged(_ url: URL) -> Bool {
        let parent = url.deletingLastPathComponent().standardizedFileURL.path(percentEncoded: false)
        let folders = [folder, defaultFolder].map { $0.standardizedFileURL.path(percentEncoded: false) }
        return folders.contains { $0 == parent || $0 == parent + "/" || $0 + "/" == parent } && Desktop.isOwnFile(url)
    }

    private var ownFolders: [URL] {
        [folder, defaultFolder] + prefs.strings(.appliedFiles).map { URL(filePath: $0).deletingLastPathComponent() }
    }

    // MARK: Files

    /// `anySize`: an HD copy is good enough (offline features), otherwise UHD is preferred when enabled.
    private func cachedFile(for wallpaper: Wallpaper, uhd: Bool) -> URL? {
        // UHD satisfies an HD request, not the other way round
        let names = uhd ? [wallpaper.fileName(uhd: true)] : wallpaper.fileNames.reversed()
        // Only regular files, never a link or folder someone put there under that name
        return names.map { folder.appending(path: $0) }.first(where: Desktop.isOwnFile)
    }

    /// Favorites whose download failed earlier (offline, quit, a gone image) are fetched again –
    /// quietly, as background work.
    private func downloadMissingFavorites() async {
        let generation = generation
        for favorite in favorites where cachedFile(for: favorite, uhd: false) == nil {
            guard generation == self.generation, sessionActive, !Task.isCancelled else { return }
            _ = await ensureDownloaded(favorite, automatic: true, quiet: true)
        }
    }

    private func ensureDownloaded(
        _ wallpaper: Wallpaper, automatic: Bool = false, anySize: Bool = false, quiet: Bool = false
    ) async -> URL? {
        let uhd = uhd
        if anySize, let file = cachedFile(for: wallpaper, uhd: false) { return file }
        if let file = cachedFile(for: wallpaper, uhd: uhd) { return file }
        let key = "\(wallpaper.id)-\(uhd)"
        if let running = downloads[key] {
            if !automatic { automaticDownloads.remove(key) }  // now also wanted by the user
            return await running.value
        }
        if automatic { automaticDownloads.insert(key) }
        let generation = generation
        let task = Task<URL?, Never> {
            defer {
                downloads[key] = nil
                automaticDownloads.remove(key)
            }
            do {
                let (data, gotUHD) = try await client.download(wallpaper, uhd: uhd, automatic: automatic)
                // The folder may have changed while downloading; write to the current one
                let file = folder.appending(path: wallpaper.fileName(uhd: gotUHD))
                // Someone else's file, folder or link under that name is neither used nor overwritten
                if !Desktop.isMissing(file) { return Desktop.isOwnFile(file) ? file : nil }
                try await Desktop.write(data, to: file)
                prefs.ownedFiles[file.standardizedFileURL.path(percentEncoded: false)] = Desktop.fileIdentity(file)
                log.notice("Downloaded \(wallpaper.source.rawValue, privacy: .public) image (\(data.count) bytes)")
                return file
            } catch {
                // Background work stays quiet when the network is away (wake, Low Data Mode); it tries again later
                if !quiet, !Task.isCancelled, generation == self.generation, !(automatic && WallpaperClient.isTransient(error)) {
                    report(error, String(localized: "Download"))
                }
                return nil
            }
        }
        downloads[key] = task
        // 4K wanted but not available (offline): an HD copy on disk is better than nothing
        if let file = await task.value { return file }
        return cachedFile(for: wallpaper, uhd: false)
    }

    /// Without archive mode, deletes images Wallglobe downloaded itself – recorded with their file identity
    /// when written – that are in no history or the favorites any more and not (possibly) on the desktop.
    /// Never touches other files, folders or links, or a file someone put at the same path later.
    func cleanUp() {
        var owned = prefs.ownedFiles
        defer { prefs.ownedFiles = owned }
        for (path, identity) in owned {
            let url = URL(filePath: path)
            let parentExists = FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path(percentEncoded: false))
            // Forget entries whose file is gone or was replaced by another file; keep them while the
            // folder itself is unavailable (unmounted, access lost)
            if parentExists, Desktop.fileIdentity(url) != identity { owned[path] = nil }
        }
        guard !keepArchive else { return }
        let keepNames = Set((library.allHistories() + history + favorites).flatMap(\.allFileNames))
        let shown = Desktop.shownWallpapers.compactMap { $0?.path(percentEncoded: false) }
        let inUse = shown + prefs.strings(.appliedFiles) + prefs.screenFiles.values + [prefs.string(.appliedPath)].compactMap { $0 }
        // Both variants of an image in use: dimming may have been switched on another Space meanwhile, and
        // the JPEG is needed to switch it off again
        let keepPaths = Set(
            inUse
                + inUse.map {
                    URL(filePath: $0).deletingLastPathComponent().appending(path: Desktop.dimmedName(URL(filePath: $0).lastPathComponent))
                        .path(percentEncoded: false)
                }
                + inUse.map {
                    URL(filePath: $0).deletingLastPathComponent().appending(path: Desktop.undimmedName(URL(filePath: $0).lastPathComponent))
                        .path(percentEncoded: false)
                })
        for path in Plan.removableFiles(
            owned: owned, keepNames: keepNames, keepPaths: keepPaths, identity: Desktop.fileIdentity, isOwnFile: Desktop.isOwnFile)
        where (try? FileManager.default.removeItem(at: URL(filePath: path))) != nil {
            owned[path] = nil
        }
    }

    /// Looks an image up in the current history, the favorites and the archive.
    func wallpaper(withID id: String) -> Wallpaper? {
        history.first { $0.id == id } ?? favorites.first { $0.id == id } ?? library.archive.first { $0.id == id }
    }

    // MARK: Folder

    private func folderChanged() {
        // What each screen shows now, if it is a Wallglobe image (resolved while the old folder is still in use)
        let screens = NSScreen.screens
        let shown = screens.map { wallpaper(showing: NSWorkspace.shared.desktopImageURL(for: $0)?.standardizedFileURL) }
        let oldFolder = folder
        let oldScope = resolveFolder(keepingPrevious: true)
        Task {
            // Images already downloaded move along without the network: the wallpapers on screen and the
            // favorites are copied while the old folder is still accessible
            await copyImages(of: shown.compactMap { $0 } + favorites, from: oldFolder)
            oldScope?.stopAccessingSecurityScopedResource()
            // Each screen keeps its image. One move at a time; a choice of the user in between ends it.
            if let first = shown.first ?? nil, shown.allSatisfy({ $0?.id == first.id }) {
                await apply([first], reason: .user, anySize: true)
                return
            }
            for (screen, wallpaper) in zip(screens, shown) {
                guard let wallpaper else { continue }
                let before = applySequence
                await apply([wallpaper], target: .screen(Desktop.key(of: screen)), reason: .user, anySize: true)
                guard applySequence == before + 1 else { return }
            }
        }
    }

    /// Copies Wallglobe's files of these images (both sizes) from a folder into the current one.
    private func copyImages(of wallpapers: [Wallpaper], from oldFolder: URL) async {
        guard oldFolder.standardizedFileURL != folder.standardizedFileURL else { return }
        for name in Set(wallpapers.flatMap(\.fileNames)) {
            let source = oldFolder.appending(path: name), target = folder.appending(path: name)
            guard Desktop.isOwnFile(source), Desktop.isMissing(target), let data = try? Data(contentsOf: source) else { continue }
            do {
                try await Desktop.write(data, to: target)
                prefs.ownedFiles[target.standardizedFileURL.path(percentEncoded: false)] = Desktop.fileIdentity(target)
            } catch { log.error("Copying to the new folder failed: \((error as NSError).code, privacy: .public)") }
        }
    }

    /// `keepingPrevious`: the previous folder stays accessible; the caller stops the returned scope.
    @discardableResult
    private func resolveFolder(keepingPrevious: Bool = false) -> URL? {
        let previous = scopedFolder
        scopedFolder = nil
        folder = defaultFolder
        folderWarning = nil
        defer { if !keepingPrevious, previous != scopedFolder { previous?.stopAccessingSecurityScopedResource() } }
        let keptScope = keepingPrevious ? previous : nil
        guard let data = prefs.data(.folderBookmark) else { return keptScope }
        var stale = false
        if let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &stale),
            url == previous || url.startAccessingSecurityScopedResource()
        {
            scopedFolder = url
            folder = url
            if stale, let fresh = try? url.bookmarkData(options: .withSecurityScope) { prefs.set(fresh, .folderBookmark) }
        } else {
            folderWarning = String(
                localized: "The chosen folder is not accessible – using ~/Pictures/Wallglobe. Choose it again or reset it.")
        }
        return keptScope
    }

    /// Keeps the popover or window open while a panel is up (it takes the focus from them).
    /// The open or save panel that is up, if any – only one at a time.
    @ObservationIgnored private var activePanel: NSSavePanel?

    /// Not modal: the app keeps working (downloads, Shortcuts) while the panel is open. A second request
    /// brings the open panel forward instead of stacking another one.
    private func present(_ panel: NSSavePanel) async -> NSApplication.ModalResponse {
        if let activePanel {
            NSApp.activate()
            activePanel.makeKeyAndOrderFront(nil)
            return .cancel
        }
        activePanel = panel
        holdingUI += 1
        defer {
            holdingUI -= 1
            activePanel = nil
        }
        NSApp.activate()
        return await withCheckedContinuation { continuation in
            panel.begin { continuation.resume(returning: $0) }
        }
    }

    /// `activate`: when switched in Settings – never at launch, which may be in the background (login, Shortcuts).
    private func applyDockPolicy(activate: Bool) {
        let policy: NSApplication.ActivationPolicy = showDockIcon ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        guard activate else {
            NSApp.setActivationPolicy(policy)
            return
        }
        // Switching the policy deactivates the app for a moment, which would close the popover or window
        holdingUI += 1
        NSApp.setActivationPolicy(policy)
        NSApp.activate()
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            holdingUI -= 1
        }
    }

    private func report(_ error: Error, _ context: String) {
        errorMessage = "\(context): \(error.localizedDescription)"
        let code = (error as NSError).code, domain = (error as NSError).domain
        log.error(
            "\(context, privacy: .public) failed: \(domain, privacy: .public) \(code, privacy: .public) – \(String(describing: error))")
    }
}

/// SF Symbols offered for the menu bar, in the style of the system's own menu bar items.
struct MenuBarSymbol: Identifiable {
    let name: String
    let label: LocalizedStringResource
    var id: String { name }

    static let all = [
        MenuBarSymbol(name: "photo", label: "Photo"),
        MenuBarSymbol(name: "photo.on.rectangle.angled", label: "Photos"),
        MenuBarSymbol(name: "photo.stack", label: "Stack"),
        MenuBarSymbol(name: "photo.artframe", label: "Frame"),
        MenuBarSymbol(name: "mountain.2", label: "Mountains"),
        MenuBarSymbol(name: "display", label: "Display"),
    ]
}

extension String {
    fileprivate func trimmingSuffix(_ suffix: String) -> String {
        count > 1 && hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}
