import AppKit
import Observation

/// Observable state for the gallery, settings and Shortcuts. Coordinates the work and rechecks
/// live preferences, lists and displays before changing the desktop or removing a file.
@Observable
final class WallpaperStore: ImageRepositoryHost {
    typealias Collection = GalleryState.Collection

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
            if autoChange {
                // The newest image is wanted, whatever happened before – also later if it can't be had right now
                prefs.handledImages = [:]
                prefs.remove(.feedSwitched)
                refresh(force: true)
            } else {
                applyArbiter.cancelDaily()
            }
        }
    }
    var retention: Retention {
        didSet {
            guard retention != oldValue else { return }
            prefs.set(retention.rawValue, .retention)
            images.storageChanged()
            images.cleanUp()
        }
    }
    var menuBarSymbol: String {
        didSet { prefs.set(menuBarSymbol, .menuBarSymbol) }
    }
    var showDockIcon: Bool {
        didSet { prefs.set(showDockIcon, .showDockIcon); system.dockIcon(showDockIcon, true) }
    }
    /// Minutes between changes (0: off).
    var rotation: Int {
        didSet { prefs.set(rotation, .rotation); applyArbiter.rotationSettingsChanged(); scheduleRotation() }
    }
    var rotationPool: RotationPool {
        didSet { prefs.set(rotationPool.rawValue, .rotationPool); applyArbiter.rotationSettingsChanged() }
    }
    /// Automatic changes put a different image on each display.
    var perDisplay: Bool {
        didSet { prefs.set(perDisplay, .perDisplay) }
    }
    /// Wallglobe's images on the desktop get a darker variant that macOS shows in Dark Mode.
    var dimInDarkMode: Bool {
        didSet {
            prefs.set(dimInDarkMode, .dimInDarkMode)
            Task { await updateDimming() }
        }
    }
    /// The login item waits for approval in System Settings → General → Login Items & Extensions.
    var launchAtLoginNeedsApproval: Bool {
        _ = loginItemCheck
        return system.loginItem.status() == .requiresApproval
    }
    var launchAtLogin: Bool {
        get {
            _ = loginItemCheck
            let status = system.loginItem.status()
            return status != .notRegistered && status != .notFound
        }
        set {
            guard !dryRun else { return }  // never registers a temporary build as login item
            defer { loginItemCheck += 1 }
            do {
                if newValue { try system.loginItem.register() } else { try system.loginItem.unregister() }
                if newValue, system.loginItem.status() == .requiresApproval { system.loginItem.openSettings() }
            } catch {
                report(error, String(localized: "Launch at login"))
            }
        }
    }
    var folder: URL { images.folder }
    /// A custom folder is configured (even if it is currently unavailable).
    var hasCustomFolder: Bool { images.hasCustomFolder }

    // MARK: State

    private(set) var history: [Wallpaper] = [] {
        didSet {
            images.storageChanged()
            updateRecent()
            findOlderImages()
        }
    }
    /// The history and, further back, the downloaded images of this source that the feed no longer has.
    private(set) var recent: [Wallpaper] = []
    @ObservationIgnored private var older: [Wallpaper] = []
    @ObservationIgnored private(set) var olderTask: Task<Void, Never>?
    private(set) var favorites: [Wallpaper] = [] {
        didSet { images.storageChanged() }
    }
    /// The image Wallglobe last put on the main display (it may have been changed in System Settings since).
    private(set) var applied: Wallpaper?
    private(set) var errorMessage: String?
    /// Problems with the image folder; kept until resolved, refreshes don't clear it.
    var folderWarning: String? { images.folderWarning }
    /// Lists (favorites, histories, archive) whose last save failed: their changes are only in memory.
    private(set) var unsavedLists: Set<String> = []
    /// Kept until the lists are saved again – a successful refresh or apply doesn't clear it.
    var saveWarning: String? {
        if unsavedLists.contains(OwnedFiles.fileName) {
            return String(localized: "The list of downloaded files couldn't be saved. Wallglobe will try again.")
        }
        return unsavedLists.isEmpty
            ? nil : String(localized: "Favorites or history couldn't be saved: changes may be lost when Wallglobe quits.")
    }
    /// What the screens show right now (refreshed on events, not on every redraw); `nil`: unreadable.
    private(set) var shownWallpapers: [URL?] = []
    /// The photos in them, as far as they are Wallglobe's.
    private var shownPhotos: [String?] = []
    /// While > 0 (an open, save or share panel is up), the gallery panel and the
    /// window stay open even though they lose focus.
    private(set) var holdingUI = 0 {
        // Synchronously, before the panel or the policy switch takes the focus
        didSet { if (holdingUI > 0) != (oldValue > 0) { onHoldChange?(holdingUI > 0) } }
    }
    @ObservationIgnored var onHoldChange: ((Bool) -> Void)?
    /// Bumped when the login item may have changed in System Settings.
    private(set) var loginItemCheck = 0
    var storageRevision: Int { images.storageRevision }
    private var historyTask: Task<Void, Never>?
    @ObservationIgnored private var startupTask: Task<Void, Never>?
    var refreshing: Bool { refreshQueue.isWorking || historyTask != nil }
    private(set) var lastSuccessfulCheck: Date?
    @ObservationIgnored private var preparingSave: Task<Void, Never>?
    private var applying = 0
    var isApplying: Bool { applying > 0 }
    var busy: Bool { refreshing || applying > 0 }

    private var galleryState = GalleryState()
    private let previewCache = PreviewCache()
    var previews: [String: NSImage] { previewCache.images }
    var failedPreviews: Set<String> { previewCache.failed }
    var collection: Collection {
        get { galleryState.collection }
        set { galleryState.show(newValue, hasFavorites: !favorites.isEmpty) }
    }
    var index: Int { galleryState.index }
    var outside: Wallpaper? { galleryState.outside }
    var gallery: [Wallpaper] { galleryState.items(history: recent, favorites: favorites) }
    var current: Wallpaper? { galleryState.current(in: gallery) }
    var canShowOlder: Bool { galleryState.canShowOlder(in: gallery) }
    var canShowNewer: Bool { galleryState.canShowNewer }
    /// The connected displays, main display first – updated when displays come and go.
    private(set) var displays: [Display] = []
    var hasMultipleDisplays: Bool { displays.count > 1 }

    /// Snapshots and runs without an app bundle (`swift run`): never touch the real desktop or login items.
    var dryRun = false
    /// The settings suite and folder of a `temporary` store, removed by `removeTemporaryData`.
    @ObservationIgnored private let temporaryData: (suite: String, directory: URL)?
    @ObservationIgnored private var stopped = false
    /// When the Mac or its screens last went to sleep, or another user took over.
    @ObservationIgnored private var lastLeft: Date?

    @ObservationIgnored let prefs: Preferences
    @ObservationIgnored let library: Library
    /// The image folder and the files in it.
    let images: ImageRepository
    @ObservationIgnored private let client: any WallpaperService
    /// The screens and their wallpapers (a stand-in in tests).
    @ObservationIgnored let desktop: any DesktopEnvironment
    private var reconciler: DesktopReconciler { DesktopReconciler(desktop: desktop) }
    @ObservationIgnored private let system: SystemHooks

    private let events: SystemEvents
    var sessionActive: Bool { !stopped && events.session == .active }
    @ObservationIgnored private var applyArbiter = ApplyArbiter()
    private var refreshQueue = RefreshQueue()

    /// Bumped when source or region change, so that work for the old feed is dropped.
    @ObservationIgnored private var generation = 0
    /// The last folder change's moving of the wallpapers (tests wait for it).
    @ObservationIgnored private(set) var folderWork: Task<Void, Never>?
    @ObservationIgnored private var favoriteDownloads: Task<Void, Never>?
    /// Tests: runs once a dimming switch has made its variants, before it records them.
    @ObservationIgnored var beforeDimmingBookkeeping: (() async -> Void)?
    /// Reading the favorites again after a failed read (see `setFavorite`).
    @ObservationIgnored private var favoritesReload: Task<Void, Never>?
    /// Favorites changes waiting for that read; quitting waits for them (see `AppDelegate`).
    @ObservationIgnored private(set) var waitingFavoriteChanges = 0
    static func live() -> WallpaperStore {
        WallpaperStore(
            preferences: Preferences(), library: Library(), client: WallpaperClient(),
            folder: Desktop.defaultFolder, desktop: SystemDesktop(), system: .live)
    }

    init(
        preferences: Preferences, library: Library, client: any WallpaperService, folder: URL,
        desktop: any DesktopEnvironment, system: SystemHooks, temporaryData: (suite: String, directory: URL)? = nil
    ) {
        self.temporaryData = temporaryData
        dryRun = temporaryData != nil
        prefs = preferences
        self.library = library
        images = ImageRepository(preferences: preferences, library: library, client: client, folder: folder, scope: system.folderScope)
        self.client = client
        self.desktop = desktop
        self.system = system
        events = SystemEvents(system)
        source = Source(rawValue: preferences.string(.source) ?? "") ?? .bing
        market =
            preferences.string(.market).flatMap { WallpaperClient.markets.contains($0) ? $0 : nil } ?? WallpaperClient.defaultMarket
        uhd = preferences.bool(.uhd, default: true)
        autoChange = preferences.bool(.autoChange, default: true)
        retention = preferences.loadRetention()
        menuBarSymbol =
            preferences.string(.menuBarSymbol).flatMap { s in MenuBarSymbol.all.first { $0.name == s }?.name } ?? MenuBarSymbol.all[0].name
        showDockIcon = preferences.bool(.showDockIcon, default: false)
        rotation = preferences.int(.rotation).flatMap { Self.rotationIntervals.contains($0) ? $0 : nil } ?? 0
        rotationPool = RotationPool(rawValue: preferences.string(.rotationPool) ?? "") ?? .recent
        perDisplay = preferences.bool(.perDisplay, default: false)
        dimInDarkMode = preferences.bool(.dimInDarkMode, default: false)
        lastSuccessfulCheck = preferences.checked(source, market)
        if let handled = preferences.string(.autoAppliedID) {
            if !preferences.has(.handledImages) { preferences.handledImages = [Library.historyName(source, market): handled] }
            preferences.remove(.autoAppliedID)
        }
        favorites = library.favorites
        displays = Self.displays(of: desktop.screens)
        library.onSave = { [weak self] name, saved in
            guard let self else { return }
            if saved {
                unsavedLists.remove(name)
            } else if [Library.favoritesName, Library.archiveName, Library.historyName(source, market)].contains(name) {
                // (a late report of the previous feed's history, no longer in memory, is left out)
                unsavedLists.insert(name)
            }
        }
        images.ownedFiles.onSave = { [weak self] saved in
            guard let self else { return }
            if saved { unsavedLists.remove(OwnedFiles.fileName) } else { unsavedLists.insert(OwnedFiles.fileName) }
        }
        images.host = self
        loadHistory()
    }

    // MARK: Lifecycle

    func start() {
        system.dockIcon(showDockIcon, false)
        startWork()
    }

    /// Everything `start` does but the Dock icon (tests run without an app).
    func startWork() {
        guard !stopped else { return }
        images.start()
        Task { await DurableFile.removeLeftovers(in: library.directory) }
        events.start(
            check: { [weak self] in await self?.refreshAndWait(automatic: true) },
            reapply: { [weak self] in
                await self?.reapply()
                guard !Task.isCancelled else { return }
                self?.updateShownWallpapers()
            },
            onChange: { [weak self] in self?.handle($0) })
        scheduleRotation()
        startupTask = Task { [generation, historyTask] in
            await historyTask?.value
            let stored = await library.allHistories()
            guard !stopped else { return }
            // Images seen before the archive existed keep their titles.
            library.addToArchive((stored ?? []) + favorites)
            findOlderImages()
            if generation == self.generation {
                updateShownWallpapers()
                galleryState.restore(applied, in: recent)
            }
            startupTask = nil
            if !refreshQueue.isRunning { refresh(force: history.isEmpty, automatic: true) }
        }
    }

    var hasPendingWrites: Bool { waitingFavoriteChanges > 0 || images.hasPendingWrites }

    /// Allow a pending favorites change and the final record of an exFAT copy to finish before quitting.
    func finishPendingWrites() async {
        let deadline = ContinuousClock.now + .seconds(5)
        while waitingFavoriteChanges > 0, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        stop()
        await images.finishWrites()
        Library.waitForPendingWrites()
        OwnedFiles.waitForPendingWrites()
    }

    /// Stop producers before draining the two persistence queues.
    func stop() {
        guard !stopped else { return }
        stopped = true
        generation += 1
        applyArbiter.invalidateAll()
        events.stop()
        historyTask?.cancel()
        historyTask = nil
        olderTask?.cancel()
        startupTask?.cancel()
        preparingSave?.cancel()
        refreshQueue.cancel()
        favoriteDownloads?.cancel()
        folderWork?.cancel()
        images.stop()
        Library.waitForPendingWrites()
        OwnedFiles.waitForPendingWrites()
    }

    private func scheduleRotation() {
        guard !stopped else { return }
        events.scheduleRotation(minutes: rotation) { [weak self] in await self?.rotateIfDue() }
    }

    private func handle(_ change: SystemEvents.Change) {
        switch change {
        case .leaving: pauseAutomaticWork()
        case .returning: resumeAutomaticWork()
        case .networkReturned(let usable): networkCameBack(usable: usable)
        case .volumeMounted:
            images.storageChanged()
            retryFolder()
        case .volumeUnmounted(let volume): images.volumeUnmounted(volume)
        case .appActivated: checkLoginItem()
        case .spaceChanged: images.storageChanged()
        case .displaysChanged:
            images.storageChanged()
            updateDisplays()
        }
    }

    /// `usable`: background downloads may use the network.
    private func networkCameBack(usable: Bool) {
        guard sessionActive, !refreshQueue.deferNetworkReturn(usable: usable) else { return }
        // A new image that couldn't be set yet doesn't wait for the 10-minute pause after a failed attempt
        refresh(force: usable && schedule().step(force: true, automatic: true) == .setImage, automatic: true)
        // Without a check (none due), favorites that couldn't be downloaded are still fetched
        if usable, !refreshQueue.isRunning { scheduleMissingFavorites() }
    }

    private func resumeAutomaticWork() {
        retryFolder()
        guard sessionActive else { return }
        // Sleep may have cancelled a pending Space or display update.
        updateDisplays()
        updateShownWallpapers()
        refresh(automatic: true)
        Task { await rotateIfDue() }
    }

    private func pauseAutomaticWork() {
        lastLeft = .now
        // What is interrupted here is made up for on waking, also if the pause after an earlier attempt isn't over
        if refreshQueue.isWorking { prefs.remove(.lastAttempt) }
        applyArbiter.cancelAutomatic()
        favoriteDownloads?.cancel()
        favoriteDownloads = nil
        images.cancelAutomaticDownloads()
        if case .cancelled(let userRequest) = refreshQueue.pause(sessionInactive: events.session == .inactive), let userRequest {
            enqueue(userRequest)
        }
    }

    // MARK: Refresh

    /// Fetches the feed if due (or forced). With auto-change on, a newly published image is applied once.
    func refresh(force: Bool = false, automatic: Bool = false) {
        enqueue(.init(force: force, automatic: automatic))
    }

    @discardableResult
    private func enqueue(_ request: RefreshQueue.Request) -> RefreshQueue.Request {
        guard !stopped else { return request }
        if !request.automatic { galleryState.followNewest() }
        saveUnsavedLists()  // also when not due (no network needed)
        // Until the history is loaded, only runRefresh can decide whether an image needs a retry.
        if request.automatic {
            guard sessionActive else { return request }
            if historyTask == nil, schedule().step(force: request.force, automatic: true) == .nothing { return request }
        }
        return submit(request)
    }

    @discardableResult
    private func submit(_ request: RefreshQueue.Request) -> RefreshQueue.Request {
        refreshQueue.enqueue(request) {
            Task {
                await runRefresh(request)
                switch refreshQueue.finish(request) {
                case .superseded: return
                case .refresh(let next):
                    // Even when the first check made the second redundant, it must drain the queue.
                    saveUnsavedLists()
                    submit(next)
                    return
                case .network(let usable):
                    networkCameBack(usable: usable)
                    if refreshQueue.isRunning { return }
                case .idle: break
                }
                // Work that waited for the refresh: a due rotation and missing favorites.
                guard request.wanted else { return }
                await rotateIfDue { request.wanted }
                if request.wanted { scheduleMissingFavorites() }
            }
        }
    }

    func refreshAndWait(force: Bool = false, automatic: Bool = false) async {
        refresh(force: force, automatic: automatic)
        await waitForRefresh()
    }

    /// A rotation or download after the fetch can change the UI's error message, not this request's result.
    func checkForNewImages() async throws {
        try Task.checkCancellation()
        let request = enqueue(.init(force: true, automatic: false))
        await withTaskCancellationHandler {
            await waitForRefresh()
        } onCancel: {
            request.withdraw()
        }
        try Task.checkCancellation()
        try request.outcome.get()
    }

    private func waitForRefresh() async {
        await waitForLibrary()
        while let task = refreshQueue.currentTask {
            await task.value
            if refreshQueue.currentTask == task { break }
        }
    }

    /// Switching the feed, sleep (for automatic checks) and quitting cancel it.
    private func runRefresh(_ request: RefreshQueue.Request) async {
        await waitForLibrary()
        guard !Task.isCancelled, request.wanted, !request.automatic || sessionActive else { return }
        let now = Date.now
        if request.automatic || !request.force, let switched = prefs.date(.feedSwitched), !schedule(at: now).feedIsDue {
            // Checked before the switch, so without a new check: what is in the list isn't new for the desktop
            prefs.remove(.feedSwitched)
            if let newest = schedule(at: now).published.first {
                settle(newest, isKnown: source == .spotlight || newest.isPublished(at: switched))
            }
        }
        let schedule = schedule(at: now), step = schedule.step(force: request.force, automatic: request.automatic)
        // A shortcut may wait for it
        if !schedule.feedIsDue, step != .fetch { request.result = .success(()) }
        if step == .nothing { return }
        refreshQueue.beginWork(request)
        // Only an attempt that ended counts: one interrupted by sleep is made up for on waking
        func attempted() {
            if !Task.isCancelled, sessionActive, lastLeft.map({ $0 < now }) != false { prefs.set(now, .lastAttempt) }
        }
        if step == .setImage {
            await applyDailyIfNeeded(request)
            attempted()
            return
        }
        let source = source, market = market
        do {
            // A daily shortcut can also join an already running manual check. With an offline
            // fallback, no feed request needs to hold that shortcut waiting for connectivity.
            let fetched = try await client.fetch(source, market: market, automatic: request.automatic || !schedule.published.isEmpty)
            guard !Task.isCancelled, request.wanted else { return }
            let archive = source == .spotlight ? library.archive : []
            let checked = Date.now, previousCheck = prefs.checked(source, market)
            prefs.recordCheck(checked, source: source, market: market)
            lastSuccessfulCheck = checked
            request.result = .success(())
            let selectedID = galleryState.listed(in: gallery)?.id
            // Not what a feed just switched to had before
            let isTriedOut = prefs.handledImages[feed] == nil && prefs.date(.feedSwitched) != nil
            // The stored list may be older than the last check, if it couldn't be saved. Bing's may have a future image
            let lastNewest = source == .spotlight ? prefs.checkedImage(source, market) ?? history.first?.id : nil
            let wasOutstanding =
                !isTriedOut && (lastNewest.map { autoChange && $0 != prefs.handledImages[feed] } ?? self.schedule().imageIsPending)
            let merged = Plan.mergeHistory(fetched, into: history, source: source, archive: archive)
            if let first = merged.first { prefs.recordCheckedImage(first.id, source: source, market: market) }
            let changed = merged != history, isNew = merged.first?.id != history.first?.id
            if changed {
                history = merged
                library.saveHistory(history, source: source, market: market)
                library.addToArchive(history)
            }
            prunePreviews()
            errorMessage = nil
            log.notice("Fetched \(fetched.count) \(source.rawValue, privacy: .public) images for \(market, privacy: .public)")
            galleryState.listChecked(selected: selectedID, isNew: isNew, in: recent)
            // What was there when the feed was switched isn't new: the desktop waits for the next image. Unless no
            // daily image was ever set (the first launch)
            let switched = prefs.date(.feedSwitched)
            prefs.remove(.feedSwitched)
            if let newest = self.schedule().published.first {
                // Spotlight has no publication times and other images for every request. Only the first check of a day
                // brings a new one; its images may be ones it had on an earlier day
                let isKnown =
                    source == .spotlight
                    ? [switched, previousCheck].contains { $0.map { Calendar.current.isDate($0, inSameDayAs: checked) } == true }
                    : switched.map(newest.isPublished) == true
                settle(newest, isKnown: isKnown && !wasOutstanding)
            }
            await applyDailyIfNeeded(request)
            attempted()
            if !Task.isCancelled, changed || retention != .always { images.cleanUp() }
        } catch {
            guard !Task.isCancelled, request.wanted, (error as? URLError)?.code != .cancelled else { return }
            // Without a network nothing was asked of the server: no pause, the next event may retry
            if !WallpaperClient.isOffline(error) { attempted() }
            // Offline, slow or Low Data Mode during a background check: try again later, no error message
            if request.automatic, WallpaperClient.isTransient(error) { return }
            request.result = .failure(.message(report(error, String(localized: "Refresh"))))
        }
    }

    private func applyDailyIfNeeded(_ request: RefreshQueue.Request) async {
        let schedule = schedule(), available = schedule.published
        guard request.wanted, sessionActive, let newest = available.first,
            schedule.imageIsPending, !applyArbiter.userIsChoosing
        else { return }
        let images = perDisplay ? Plan.daily(available, count: desktop.screens.count) : [newest]
        let change = applyArbiter.begin(.allScreens, reason: .daily, generation: generation)
        defer { applyArbiter.finish(change) }
        let outcome = await apply(images, for: change, unchanged: { request.wanted })
        guard !Task.isCancelled, outcome == .applied else { return }
        dailyImageHandled(newest.id)
        prefs.set(Date.now, .lastRotation)
        galleryState.showList()
        galleryState.selectRecent(newest.id, in: recent)
    }

    /// What is due at `now`, with the settings and records of this moment.
    private func schedule(at now: Date = .now) -> FeedSchedule {
        FeedSchedule(
            now: now, source: source, history: history, autoChange: autoChange, checkedImageID: prefs.checkedImage(source, market),
            handledImageID: prefs.handledImages[feed], lastCheck: prefs.checked(source, market), lastAttempt: prefs.date(.lastAttempt))
    }

    private var feed: String { Library.historyName(source, market) }

    /// Decides once whether the desktop waits for the next image. Unless no daily image was ever set (the first launch).
    private func settle(_ newest: Wallpaper, isKnown: Bool) {
        guard !prefs.handledImages.isEmpty else { return }
        if isKnown {
            prefs.handledImages[feed] = newest.id
        } else if prefs.handledImages[feed] == nil {
            prefs.handledImages[feed] = ""  // no image: it stays outstanding, also after a look at another feed
        }
    }

    /// The newest image is on the desktop, or the user's choice stands in for it. Other feeds start afresh.
    private func dailyImageHandled(_ id: String) { prefs.handledImages = [feed: id] }

    private func feedChanged() {
        // Back in a feed after a look at others: it goes on where it was, also with an image still to be set
        if prefs.handledImages[feed] == nil {
            prefs.set(Date.now, .feedSwitched)
        } else {
            prefs.remove(.feedSwitched)
        }
        prefs.set(Date.now, .lastRotation)  // no due rotation in the middle of trying out
        generation += 1
        applyArbiter.cancelAutomatic()
        // Bing's list only changes with a new image. Spotlight has other images for every request: one a day is enough
        let check = RefreshQueue.Request(force: source == .bing, automatic: false)
        refreshQueue.cancel(replacedBy: check)
        favoriteDownloads?.cancel()
        favoriteDownloads = nil
        lastSuccessfulCheck = prefs.checked(source, market)
        errorMessage = nil  // about the feed before
        prefs.remove(.lastAttempt)
        older = []
        history = []
        loadHistory()
        // The previous feed's history is no longer in memory to be saved again (it is fetched again when chosen)
        unsavedLists = unsavedLists.filter {
            [Library.favoritesName, Library.archiveName, OwnedFiles.fileName, Library.historyName(source, market)].contains($0)
        }
        galleryState.showList()
        galleryState.selectRecent(nil, in: recent)
        prunePreviews()
        enqueue(check)
    }

    /// A feed switch invalidates the previous read. On retry keep the current selection and append
    /// stored Spotlight entries – Bing's in-memory history already contains its entire latest feed.
    private func loadHistory(retrying: Bool = false) {
        historyTask?.cancel()
        historyTask = Task { [source, market] in
            let stored = await library.history(source: source, market: market)
            guard !Task.isCancelled else { return }
            historyTask = nil
            installHistory(stored, retrying: retrying)
            if retrying, !library.isUnreadable(Library.historyName(source, market)) {
                library.saveHistory(history, source: source, market: market)
            }
        }
    }

    private func installHistory(_ stored: [Wallpaper], retrying: Bool) {
        let limit = Plan.historyLimit(source), stored = Plan.addingReturnedDays(stored)
        if !retrying || history.isEmpty {
            history = Array(stored.prefix(limit))
        } else if source == .spotlight {
            let known = Set(history.map(\.id))
            history = Array((history + stored.filter { !known.contains($0.id) }).prefix(limit))
        }
    }

    func waitForLibrary() async {
        await startupTask?.value
        while let task = historyTask { await task.value }
    }

    // MARK: Gallery

    private func prunePreviews() {
        previewCache.prune(keeping: recent + favorites + [outside].compactMap { $0 })
    }

    /// Looks in the folder which images of the archive can be browsed offline. The selection stays.
    private func findOlderImages() {
        guard !stopped else { return }
        olderTask?.cancel()
        olderTask = Task { [source] in
            let listing = await images.listing(), now = Date.now
            guard !Task.isCancelled, images.isCurrent(listing.folder) else { return }
            let found = library.archive.filter { $0.source == source && $0.isPublished(at: now) && listing.contains($0) }
            guard found != older else { return }
            let selected = outside == nil ? current?.id : nil
            older = found
            updateRecent()
            if let selected { galleryState.selectRecent(selected, in: recent) }
        }
    }

    /// Bing has the same photo under another id in each region. A version that needs no download counts first, then the
    /// current region's and a favorite.
    private func onePerPhoto(_ images: [Wallpaper], downloaded: Set<String> = []) -> [Wallpaper] {
        Plan.onePerPhoto(images) { image in
            let isFavorite = favorites.contains { $0.id == image.id }
            return [downloaded.contains(image.id), image.isFrom(market: market), isFavorite].reduce(0) {
                $0 * 2 + ($1 ? 1 : 0)
            }
        }
    }

    private func updateRecent() {
        // Not before the history: after a switch of the feed the gallery starts with its newest image
        guard let oldest = history.map(\.day).min() else { return recent = [] }
        let known = Set(history.map(\.photo))
        // Only what is further back: other regions' images of the last days would start over at the newest day
        let earlier = source == .bing ? older.filter { $0.day < oldest } : older
        recent = history + onePerPhoto(earlier).filter { !known.contains($0.photo) }.sorted { $0.day > $1.day }
    }

    func select(offset: Int) {
        galleryState.select(offset: offset, in: gallery)
    }

    /// Shows an image in the gallery: in the list it belongs to, or on its own if it is in none.
    func focus(_ wallpaper: Wallpaper) {
        galleryState.focus(wallpaper, history: recent, favorites: favorites)
    }

    /// Whether the image is on every screen right now (it may have been changed in System Settings).
    func isOnDesktop(_ wallpaper: Wallpaper) -> Bool {
        let shown = screensShowing(wallpaper)
        return !shown.isEmpty && !shown.contains(false)
    }

    /// Whether the image is on at least one screen.
    func isShown(_ wallpaper: Wallpaper) -> Bool {
        screensShowing(wallpaper).contains(true)
    }

    /// Another region's version of a photo counts as the photo.
    private func screensShowing(_ wallpaper: Wallpaper) -> [Bool] {
        let files = images.possibleFiles(of: wallpaper), photo = wallpaper.photo
        return zip(shownWallpapers, shownPhotos).map { file, shown in shown == photo || file.map(files.contains) == true }
    }

    /// Re-reads what the screens show (on opening the menu and after changes).
    func updateShownWallpapers() {
        let shown = Desktop.shownWallpapers(on: desktop)
        let wallpapers = shown.map(wallpaper(showing:)), photos = wallpapers.map { $0?.photo }
        if shown != shownWallpapers { shownWallpapers = shown }  // no redraw when nothing changed
        if photos != shownPhotos { shownPhotos = photos }
        // What the main display shows now – it may have been changed in System Settings or on another Space,
        // or its metadata may only have arrived with the last refresh
        let main = wallpapers.first ?? nil
        if main?.id != applied?.id { applied = main }
    }

    /// The Wallglobe image a desktop picture belongs to (also its dimmed variant), if any.
    private func wallpaper(showing url: URL?) -> Wallpaper? {
        guard let url, Desktop.isOwnFileName(url.lastPathComponent) else { return nil }
        let parent = url.deletingLastPathComponent()
        guard images.ownFolders.contains(where: { ImageRepository.isSameFolder($0, parent) }) else { return nil }
        let name = Desktop.undimmedName(url.lastPathComponent)
        let matches: (Wallpaper) -> Bool = { $0.fileNames.contains(name) }
        return history.first(where: matches) ?? favorites.first(where: matches) ?? library.archive.first(where: matches)
    }

    func menuOpened() {
        checkLoginItem()
        updateDisplays()
        updateShownWallpapers()
        findOlderImages()
    }

    /// The login item may have been approved or removed in System Settings: read it again.
    func checkLoginItem() { loginItemCheck += 1 }

    func openLoginItemSettings() { system.loginItem.openSettings() }

    func menuClosed() {
        preparingSave?.cancel()
        preparingSave = nil
        previewCache.release(keeping: current?.id)
    }

    /// Spotlight has no small previews, and its 4K image (~2 MB) couldn't be loaded without asking.
    func needsPreviewDownload(_ wallpaper: Wallpaper) -> Bool { previewCache.needsDownload(wallpaper.id) }

    func isLoadingPreviewDownload(_ wallpaper: Wallpaper) -> Bool { previewCache.isLoading(wallpaper.id) }

    /// Loads the 4K image for a preview if there is no small one, unless the connection is expensive or in Low Data Mode.
    func loadMissingPreview(for wallpaper: Wallpaper) async {
        guard wallpaper.thumbnailURL == nil, previews[wallpaper.id] == nil, !isLoadingPreviewDownload(wallpaper) else { return }
        _ = await images.image(wallpaper, for: .automatic, quiet: true)
        await preview(for: wallpaper)
    }

    func preview(for wallpaper: Wallpaper, download: Bool = false) async {
        guard previews[wallpaper.id] == nil else { return }
        var file = await images.cachedImage(for: wallpaper)
        var data: Data?
        if file == nil {
            if let thumbnail = wallpaper.thumbnailURL {
                data = try? await client.getImage(thumbnail, automatic: false)
            } else if download {
                file = await images.image(wallpaper, for: .preview)
            } else {
                previewCache.waitForConsent(wallpaper.id)
                return
            }
        }
        await previewCache.decode(wallpaper.id, file: file?.url, data: data, width: Int(Layout.previewWidth) * 2) {
            PreviewCache.neighbourhood(in: gallery, selection: galleryState)
        }
        withExtendedLifetime(file) {}
    }

    // MARK: Favorites

    func isFavorite(_ wallpaper: Wallpaper) -> Bool { favorites.contains { $0.isSamePhoto(as: wallpaper) } }

    /// Favorites are downloaded right away and never cleaned up, so they stay available offline.
    func toggleFavorite(_ wallpaper: Wallpaper) {
        let add = !isFavorite(wallpaper)
        if library.favoritesUnreadable {
            Task { await setFavorite(wallpaper, add) }
        } else {
            changeFavorite(wallpaper, add: add)
        }
    }

    /// Adds or removes a favorite. If the favorites file couldn't be read before, it is read again first and
    /// the change made to what it holds; while it stays unreadable nothing changes and an error is shown.
    /// Changes made while the file is read again share one read; its result is installed once, and each
    /// change is then made to the list as it is by then (with the changes before it).
    @discardableResult
    func setFavorite(_ wallpaper: Wallpaper, _ add: Bool) async -> Bool {
        if library.favoritesUnreadable {
            waitingFavoriteChanges += 1
            defer { waitingFavoriteChanges -= 1 }
            let reload =
                favoritesReload
                ?? Task {
                    // Installed right away: nothing can change the old list once the file counts as readable
                    if let stored = await library.reloadFavorites() {
                        installFavorites(stored)
                        images.recoverFavorites()
                    }
                    favoritesReload = nil
                }
            favoritesReload = reload
            await reload.value
            guard !library.favoritesUnreadable else {
                errorMessage = String(localized: "Favorites can't be changed: the favorites file can't be read.")
                return false
            }
        }
        if isFavorite(wallpaper) != add { return changeFavorite(wallpaper, add: add) }
        return true
    }

    private func installFavorites(_ stored: [Wallpaper]) {
        favorites = stored
        galleryState.updateFavorites(favorites)
        prunePreviews()
    }

    @discardableResult
    private func changeFavorite(_ wallpaper: Wallpaper, add: Bool) -> Bool {
        let updated = add ? [wallpaper] + favorites : favorites.filter { !$0.isSamePhoto(as: wallpaper) }
        guard library.saveFavorites(updated) else {
            errorMessage = String(localized: "Favorites couldn't be changed. The list may be too large.")
            return false
        }
        if !add {
            let selected = current?.id
            favorites = updated
            galleryState.updateFavorites(favorites, keeping: selected)
            prunePreviews()
            images.cleanUp()
        } else {
            favorites = updated
            library.addToArchive([wallpaper])
            galleryState.favoriteAdded()
            Task { _ = await images.image(wallpaper) }
        }
        return true
    }

    // MARK: Actions

    func applyCurrent() { pickCurrent(for: .allScreens) }

    /// Sets the current image on one display – if it is still connected (the menu may have been open
    /// while displays changed).
    func applyCurrent(onDisplay display: Display) {
        updateDisplays()
        guard displays.contains(display) else { return }
        pickCurrent(for: .screen(display.number))
    }

    private func pickCurrent(for target: ApplyArbiter.Target) {
        guard !stopped, let current else { return }
        let request = applyArbiter.begin(target, reason: .user, generation: generation)
        Task {
            defer { applyArbiter.finish(request) }
            await apply([current], for: request)
        }
    }

    /// A connected display: its stable key (see `Desktop.keys`), its current number and a name for the menu.
    /// Identical monitors can swap keys when they are rearranged; the number tells them apart while connected.
    struct Display: Identifiable, Equatable {
        let id: String
        let number: CGDirectDisplayID
        let name: String
    }

    func updateDisplays() {
        let current = Self.displays(of: desktop.screens)
        if current != displays { displays = current }
    }

    static func displays(of screens: [DesktopScreen]) -> [Display] {
        screens.enumerated().map { index, screen in
            Display(id: screen.key, number: screen.number, name: displayName(screen.name, index: index, names: screens.map(\.name)))
        }
    }

    /// Two monitors of the same model have the same name; the main one is marked, others numbered.
    static func displayName(_ name: String, index: Int, names: [String]) -> String {
        if index == 0 { return String(localized: "\(name) (main display)") }
        return names.filter({ $0 == name }).count > 1 ? "\(name) \(index + 1)" : name
    }

    /// The newest image of the day, on every display (or the days before on the others, see `perDisplay`).
    @discardableResult
    func applyNewest() async -> Bool {
        guard !stopped, !Task.isCancelled else { return false }
        let generation = generation
        let request = applyArbiter.begin(.allScreens, reason: .user, generation: generation)
        defer { applyArbiter.finish(request) }
        await waitForLibrary()
        guard generation == self.generation, stillWanted(request) else { return false }
        if refreshQueue.isRunning {
            await waitForRefresh()
        } else {
            let schedule = schedule(), hasFallback = !schedule.published.isEmpty
            // With a fallback, don't wait for connectivity before using it.
            if !hasFallback || schedule.feedIsDue { await refreshAndWait(force: true, automatic: hasFallback) }
        }
        let available = schedule().published
        guard generation == self.generation, stillWanted(request), let newest = available.first else { return false }
        let images = perDisplay ? Plan.daily(available, count: desktop.screens.count) : [newest]
        guard await apply(images, for: request, anySize: schedule().feedIsDue) == .applied else { return false }
        focus(newest)
        return true
    }

    /// A random image that is already downloaded – works offline. Falls back to the recent images.
    @discardableResult
    func applyRandom() async -> Bool {
        guard !stopped, !Task.isCancelled else { return false }
        let request = applyArbiter.begin(.allScreens, reason: .user, generation: generation)
        defer { applyArbiter.finish(request) }
        await waitForLibrary()
        guard stillWanted(request) else { return false }
        let downloaded = await pool(.downloaded)
        guard stillWanted(request) else { return false }
        let picks = randomPicks(from: randomPool(downloaded: downloaded))
        guard !picks.isEmpty else { return false }
        let result = await apply(picks, for: request, anySize: true)
        if result == .applied {
            focus(picks[0])  // the preview follows
            return true
        }
        // Not downloaded and the network is away: a downloaded one instead – unless another image was
        // chosen meanwhile, which wins
        guard result == .failed, stillWanted(request) else { return false }
        let offline = randomPicks(from: downloaded, preferring: [])
        guard !offline.isEmpty, offline.map(\.id) != picks.map(\.id),
            await apply(offline, for: request, anySize: true) == .applied
        else { return false }
        focus(offline[0])
        return true
    }

    /// Everything available: the downloaded images and the known ones of the last 30 days (archive).
    func randomPool(downloaded: [Wallpaper]) -> [Wallpaper] {
        let since = Wallpaper.dayFormat.string(from: Date.now.addingTimeInterval(-30 * 24 * 60 * 60))
        let now = Date.now
        let pool = Plan.randomPool(downloaded: downloaded, archive: library.archive, source: source, since: since)
        return onePerPhoto(pool.filter { $0.isPublished(at: now) }, downloaded: Set(downloaded.map(\.id)))
    }

    private func rotateIfDue(while wanted: @escaping @MainActor () -> Bool = { true }) async {
        let chosenPool = rotationPool
        func mayRotate() -> Bool {
            // Not while the new image of the day is being fetched or set – it has priority
            wanted() && rotation > 0 && sessionActive && !refreshing && !isApplying
                && !applyArbiter.userIsChoosing && rotationPool == chosenPool
                && Plan.isRotationDue(last: prefs.date(.lastRotation), interval: TimeInterval(rotation * 60), now: .now)
        }
        guard mayRotate() else { return }
        // Downloaded images first: rotation then works offline and right after wake, before the network is back
        let (pool, downloadedIDs, folder) = await listedPool(rotationPool)
        // The folder or settings changed, an image was set or rotation ran while it was being listed: that wins
        guard images.isCurrent(folder), mayRotate() else { return }
        let count = perDisplay ? desktop.screens.count : 1
        let onScreen = onScreen(in: pool)
        let downloaded = pool.filter { downloadedIDs.contains($0.id) }
        // Enough downloaded images that aren't on screen: use those; otherwise the whole pool (downloads)
        let unseenDownloaded = downloaded.filter { !onScreen.contains($0.id) }
        // Downloaded images not on screen first, then others not on screen (they may need a download)
        let picks = randomPicks(from: unseenDownloaded.count >= count ? downloaded : pool, preferring: Set(downloaded.map(\.id)))
        // Nothing new to show (e.g. a pool of one): leave the wallpaper and the clock alone
        guard !picks.isEmpty, !picks.allSatisfy({ onScreen.contains($0.id) }) else { return }
        let request = applyArbiter.begin(.allScreens, reason: .rotation, generation: generation)
        defer { applyArbiter.finish(request) }
        if await apply(picks, for: request, anySize: true, unchanged: wanted) == .applied {
            prefs.set(Date.now, .lastRotation)
            focus(picks[0])
        }
    }

    /// The images whose photo is on a display, also if that shows another region's version of it.
    private func onScreen(in pool: [Wallpaper]) -> Set<String> {
        let photos = Set(shownWallpapers.compactMap { wallpaper(showing: $0)?.photo })
        return Set(pool.filter { photos.contains($0.photo) }.map(\.id))
    }

    private func randomPicks(from pool: [Wallpaper], preferring preferred: Set<String> = []) -> [Wallpaper] {
        let onScreen = onScreen(in: pool)
        var generator = SystemRandomNumberGenerator()
        return Plan.randomPick(
            from: pool, count: perDisplay ? desktop.screens.count : 1, avoiding: onScreen, preferring: preferred,
            using: &generator)
    }

    /// Images to rotate through. "Downloaded" are those in the archive with a file in the folder.
    func pool(_ pool: RotationPool) async -> [Wallpaper] { await listedPool(pool).images }

    /// The pool, which of its images have a file in the folder, and the folder that was listed.
    private func listedPool(_ pool: RotationPool) async -> (images: [Wallpaper], downloaded: Set<String>, folder: ImageFolder) {
        let listing = await images.listing()
        let pooled =
            switch pool {
            case .recent: history
            case .favorites: favorites
            case .downloaded: onePerPhoto(library.archive.filter(listing.contains))
            }
        let now = Date.now
        let available = pooled.filter { $0.isPublished(at: now) }
        return (available, Set(available.filter(listing.contains).map(\.id)), listing.folder)
    }

    /// The full-size file, never just the gallery thumbnail. This does not start a download.
    func cachedSize(of wallpaper: Wallpaper) async -> ImageDimensions? {
        await images.cachedSize(of: wallpaper)
    }

    func fileToShare(_ wallpaper: Wallpaper) async -> ImageLease? {
        guard current?.id == wallpaper.id, let file = await images.image(wallpaper),
            !Task.isCancelled, current?.id == wallpaper.id
        else { return nil }
        return file
    }

    @discardableResult
    func requestSaveCopy() -> Task<Void, Never> {
        preparingSave?.cancel()
        let save = Task { await saveCopy() }
        preparingSave = save
        return save
    }

    func saveCopy() async {
        guard !Task.isCancelled, let current, let file = await images.image(current),
            !Task.isCancelled, current.id == self.current?.id
        else { return }
        // The dialog may stay open for long: the file and access to its folder are kept until it is copied
        defer { withExtendedLifetime(file) {} }
        guard let target = await system.saveLocation("\(current.day) \(current.title).jpg", hold) else { return }
        guard target.resolvingSymlinksInPath().standardizedFileURL != file.url.resolvingSymlinksInPath().standardizedFileURL else {
            errorMessage = String(localized: "The image is already saved at this location.")
            return
        }
        do {
            // Only an atomic write: an existing file is replaced by the complete copy or left untouched
            try await Desktop.copy(file.url, to: target)
            await images.disown(target)
        } catch { report(error, String(localized: "Save")) }
    }

    func openFullSize() async {
        guard let current, let file = await images.image(current) else { return }
        system.open(file.url)
    }

    func revealInFinder() async {
        guard let current, let file = await images.image(current) else { return }
        system.reveal(file.url)
    }

    func openInfo() {
        // Checked again here: only https links ever reach the browser
        if let link = current?.infoURL.flatMap({ WallpaperClient.webLink($0.absoluteString) }) {
            system.open(link)
        }
    }

    /// The image on the main display, for Shortcuts. Read here: later the file may be gone, or its folder closed.
    func appliedFile() async -> (data: Data, type: String)? {
        guard let applied else { return nil }
        // The picture on the main display (the JPEG behind a dimmed variant), else a copy in the folder
        if let shown = shownWallpapers.first ?? nil {
            let jpeg = shown.deletingLastPathComponent().appending(path: Desktop.undimmedName(shown.lastPathComponent))
            if let data = try? await Desktop.read(jpeg) { return (data, jpeg.pathExtension) }
        }
        guard let file = await images.image(applied, anySize: true) else { return nil }
        defer { withExtendedLifetime(file) {} }
        return try? await (Desktop.read(file.url), file.url.pathExtension)
    }

    /// Shortcuts must not report success for a favorite saved only in memory.
    func addFavorite(_ wallpaper: Wallpaper) async -> Bool {
        if isFavorite(wallpaper), unsavedLists.contains(Library.favoritesName) { library.saveFavorites(favorites) }
        guard await setFavorite(wallpaper, true) else { return false }
        let file = await images.image(wallpaper, anySize: true)
        await Library.waitForSaveReports()
        return file != nil && isFavorite(wallpaper) && !unsavedLists.contains(Library.favoritesName)
    }

    func chooseFolder() async {
        guard let url = await system.folderLocation(folder, hold) else { return }
        // The folder in use chosen again: nothing changes (and its access must not end)
        guard !ImageRepository.isSameFolder(url, folder) else { return }
        do { changeFolder(to: try images.bookmark(for: url)) } catch { report(error, String(localized: "Choose folder")) }
    }

    func resetFolder() { changeFolder(to: nil) }

    // MARK: Applying

    enum ApplyResult {
        case applied
        /// The request was cancelled, superseded or no longer applicable.
        case invalidated
        case failed
    }

    private func stillWanted(_ request: ApplyArbiter.Request) -> Bool {
        guard !Task.isCancelled, !stopped else { return false }
        return applyArbiter.isCurrent(request, session: events.session)
    }

    /// Downloads (if needed) and sets the images: one on every screen, or one per screen in screen order
    /// (repeating if there are fewer images). A feed change invalidates only automatic requests.
    @discardableResult
    private func apply(
        _ wallpapers: [Wallpaper], for request: ApplyArbiter.Request,
        anySize: Bool = false, unchanged: (@MainActor () -> Bool)? = nil
    ) async -> ApplyResult {
        guard stillWanted(request), !wallpapers.isEmpty else { return .invalidated }
        if dryRun { return .applied }  // no download, no desktop change
        applying += 1
        defer { applying -= 1 }
        let prepared = await images.prepare(
            wallpapers, for: request, anySize: anySize, dimmed: { dimInDarkMode }, wanted: { stillWanted(request) })
        guard let prepared else { return .invalidated }
        // From here on without another suspension. The files stay readable and safe from the cleanup until then
        defer { withExtendedLifetime(prepared) {} }
        // Dimming may have been switched off while the variants were being made
        let shown = prepared.map { dimInDarkMode ? $0?.shown.url : $0?.original.url }
        // The main display's image is required
        guard case .some(.some) = shown.first else { return .failed }
        // Checked right before the desktop changes (the download and the variants take time)
        if let unchanged, !unchanged() { return .invalidated }
        return set(shown, for: request)
    }

    private func set(_ shown: [URL?], for request: ApplyArbiter.Request) -> ApplyResult {
        let target = request.target, reason = request.reason
        let screens = desktop.screens
        var assignment: [String: URL] = [:]
        switch target {
        case .screen(let number):
            // The display may have been unplugged while the image was loading
            guard let screen = screens.first(where: { $0.number == number }) else { return .failed }
            assignment[screen.key] = shown[0]
        case .allScreens:
            for (i, screen) in screens.enumerated() { assignment[screen.key] = shown[i % shown.count] }
        }
        let (succeeded, error) = reconciler.set { assignment[$0.key] }
        let mainSucceeded = screens.first.map { succeeded.contains($0.key) } == true
        // What did change is remembered even if another screen failed
        if !succeeded.isEmpty {
            let manualPick = applyArbiter.standsInForDaily(request, generation: self.generation, mainSucceeded: mainSucceeded)
            record(assignment.filter { succeeded.contains($0.key) }) { intent, files in
                switch target {
                case .allScreens: intent.showEverywhere(files, on: screens.map(\.key), keepingOthers: perDisplay)
                case .screen: intent.show(files, on: screens.map(\.key))
                }
            }
            // A picked image stays for a full rotation interval
            if !reason.automatic { prefs.set(Date.now, .lastRotation) }
            if manualPick, autoChange, let newest = schedule().published.first {
                // Spotlight's list may be older than the last check, if it couldn't be saved
                dailyImageHandled(source == .spotlight ? prefs.checkedImage(source, market) ?? newest.id : newest.id)
            }
            updateShownWallpapers()
            images.cleanUp()
        }
        if let error {
            report(error, String(localized: "Set wallpaper"))
        } else if !shown.contains(nil) {
            errorMessage = nil  // otherwise it says why an image couldn't be loaded
        }
        log.notice("Applied \(shown.count) image(s) for \(String(describing: reason), privacy: .public)")
        // The main display decides: done once it shows the image, even if another display failed (no
        // endless retries of the daily image for one display that keeps failing)
        return mainSucceeded ? .applied : .failed
    }

    /// Remembers what is where, for new Spaces and displays and to keep the files from being cleaned up.
    private func record(_ files: [String: URL], change: (inout DesktopIntent, [String: String]) -> Void) {
        let paths = files.mapValues(\.path)
        var intent = prefs.desktopIntent
        change(&intent, paths)
        prefs.desktopIntent = intent
        remember(Array(Set(paths.values)))
    }

    /// Inactive Spaces may still show earlier images; keeps the recent ones from being cleaned up.
    private func remember(_ files: [String]) {
        var seen = Set<String>()
        let recent = (files + prefs.strings(.appliedFiles)).filter { seen.insert($0).inserted }
        prefs.set(Array(recent.prefix(16)), .appliedFiles)
    }

    /// Lists that couldn't be saved are written again with each check (due or not, online or not) – the cause
    /// (a full disk, say) may be gone, and an unchanged list isn't written otherwise. Only those in memory.
    private func saveUnsavedLists() {
        let historyName = Library.historyName(source, market)
        if unsavedLists.contains(historyName), historyTask == nil {
            if library.isUnreadable(historyName) {
                loadHistory(retrying: true)
            } else {
                library.saveHistory(history, source: source, market: market)
            }
        }
        if unsavedLists.contains(Library.favoritesName), !library.favoritesUnreadable { library.favorites = favorites }
        if unsavedLists.contains(Library.archiveName) {
            library.archive = Library.merged(history, into: library.archive)
        }
        images.saveRecordAgain()
    }

    /// Wallglobe's files on the displays, the main one first, and those remembered for other Spaces and displays.
    private var filesInUse: [URL] {
        Desktop.shownWallpapers(on: desktop).compactMap { $0 } + prefs.desktopIntent.files.map { URL(filePath: $0) }
    }

    /// Swaps files for others with the same image (canonical path → new file). An image set or chosen
    /// meanwhile isn't among them and stays.
    private func replaceFiles(_ files: [String: URL]) {
        guard !files.isEmpty else { return }
        var intent = prefs.desktopIntent
        let error = reconciler.replace(files, in: &intent)
        prefs.desktopIntent = intent
        remember(Array(Set(files.values.map(\.path))))
        if let error { report(error, String(localized: "Set wallpaper")) }
        updateShownWallpapers()
    }

    /// After switching dimming: Wallglobe's images get their (un)dimmed variant.
    private func updateDimming() async {
        if dryRun { return }
        let dimmed = dimInDarkMode
        var variants: [String: ImageLease]
        repeat {
            variants = [:]
            for file in filesInUse { variants[Desktop.canonicalPath(file)] = await images.counterpart(of: file, dimmed: dimmed) }
            await beforeDimmingBookkeeping?()
            // Switched again while the variants were being made: the newer switch does the job
            guard !stopped, dimmed == dimInDarkMode else { return }
            // Another folder is in use by now: looked at again there
        } while !variants.values.allSatisfy(images.isCurrent)
        replaceFiles(variants.mapValues(\.url))
        images.cleanUp()
    }

    /// New Spaces and newly connected displays get Wallglobe's image – but only while Wallglobe manages
    /// the wallpaper, and only where the macOS default or an earlier Wallglobe image is shown.
    private func reapply() async {
        if dryRun { return }
        var done = false
        while !done, !Task.isCancelled, autoChange || rotation > 0, sessionActive {
            let intent = prefs.desktopIntent
            // An image set meanwhile wins. It may be for another display only, so the rest is looked at again
            done = await reconciler.showOnNewlyVisible(intent, from: images) {
                !Task.isCancelled && (autoChange || rotation > 0) && sessionActive && prefs.desktopIntent == intent
            }
        }
    }

    // MARK: Files

    var feedGeneration: Int { generation }

    var shownPaths: [String] { Desktop.shownWallpapers(on: desktop).compactMap { $0?.path(percentEncoded: false) } }

    func trackDownload(of wallpaper: Wallpaper, using fetch: () async -> ImageLease?) async -> ImageLease? {
        await previewCache.trackDownload(of: wallpaper, using: fetch)
    }

    func downloadFailed(_ error: Error) { report(error, String(localized: "Download")) }

    func imageBlocked(by file: URL) {
        errorMessage = String(
            localized: "A damaged or unknown file blocks this image. Delete it to download the image again: \(Desktop.displayPath(file))")
    }

    /// An unrelated favorite must not hold up a completed refresh or its Shortcut.
    private func scheduleMissingFavorites() {
        guard !stopped, sessionActive, !favorites.isEmpty, favoriteDownloads == nil else { return }
        favoriteDownloads = Task {
            await downloadMissingFavorites()
            if !Task.isCancelled { favoriteDownloads = nil }
        }
    }

    /// Favorites whose download failed earlier (offline, quit, a gone image) are fetched again –
    /// quietly, as background work.
    private func downloadMissingFavorites() async {
        let missing = await images.missingImages(of: favorites)
        for favorite in favorites where missing.contains(favorite.id) {
            guard sessionActive, !Task.isCancelled else { return }
            _ = await images.image(favorite, for: .automatic, quiet: true)
        }
    }

    func retryStorageReads() async {
        await waitForLibrary()
        await favoritesReload?.value
        await library.retryUnreadableLists { name, items in
            if name == Library.favoritesName {
                installFavorites(items)
            } else if name == Library.historyName(source, market) {
                installHistory(items, retrying: true)
            }
        }
        await images.readRecordAgain()
    }

    /// A read-only estimate. Applying a setting requires a second, matching scan.
    func storagePreview(for policy: Retention) async -> StoragePreview {
        await waitForLibrary()
        return await images.storagePreview(for: policy)
    }

    /// A non-nil result needs another confirmation, even when only the identities changed.
    func confirmRetention(_ preview: StoragePreview) async -> StoragePreview? {
        let current = await storagePreview(for: preview.policy)
        guard !Task.isCancelled, !stopped, current.canEvaluate, current == preview else { return current }
        images.approveRemovals(current.candidates)
        if retention == current.policy { images.cleanUp() } else { retention = current.policy }
        return nil
    }

    /// Looks an image up in the current history, the favorites and the archive.
    func wallpaper(withID id: String) -> Wallpaper? {
        history.first { $0.id == id } ?? favorites.first { $0.id == id } ?? library.archive.first { $0.id == id }
    }

    // MARK: Folder

    /// `bookmark`: the folder the user chose; `nil`: the default one.
    /// Wallglobe's images on the desktop and in the memory for it move along, each once its file is there. One
    /// that can't be had stays where it is.
    private func changeFolder(to bookmark: Data?) {
        let moving = imagesInUse  // looked up while the old folder is still in use
        errorMessage = nil  // it may be about an earlier move
        images.useFolder(bookmark)
        move(moving, byUser: true)
    }

    /// A volume was mounted or the Mac woke up: the chosen folder may be there again, or one that an interrupted
    /// change still has to copy from.
    private func retryFolder() {
        let moving = imagesInUse
        images.retryFolder()
        if images.hasUnfinishedChange { move(moving, byUser: false) }
    }

    /// Wallglobe's images on the displays and those remembered, with all the names each may have in its folder:
    /// dimming may be switched before it moves.
    private var imagesInUse: [(image: Wallpaper, files: Set<String>)] {
        var found: [(image: Wallpaper, files: Set<String>)] = []
        for file in filesInUse {
            guard let image = wallpaper(showing: file) else { continue }
            let folder = file.deletingLastPathComponent()
            let files = image.allFileNames.map { Desktop.canonicalPath(folder.appending(path: $0)) }
            if let known = found.firstIndex(where: { $0.image.id == image.id }) {
                found[known].files.formUnion(files)
            } else {
                found.append((image, Set(files)))
            }
        }
        return found
    }

    private func move(_ moving: [(image: Wallpaper, files: Set<String>)], byUser: Bool) {
        let folder = images.current
        folderWork = Task {
            // Images already downloaded move along without the network. The copies are kept from the cleanup until
            // all are in use
            let copies = await images.copyFromEarlierFolders(moving.map(\.image) + favorites, all: true)
            defer { withExtendedLifetime(copies) {} }
            if dryRun { return }
            for (image, files) in moving {
                // Another folder chosen meanwhile moves the images itself
                guard images.isCurrent(folder) else { return }
                guard let file = await images.imageToMove(image, quiet: !byUser, dimmed: { dimInDarkMode }) else {
                    if byUser, images.isCurrent(folder), errorMessage == nil,
                        filesInUse.contains(where: { files.contains(Desktop.canonicalPath($0)) })
                    {
                        errorMessage = String(localized: "An image in use couldn't be moved to the new folder.")
                    }
                    continue
                }
                guard images.isCurrent(file) else { return }
                replaceFiles(Dictionary(uniqueKeysWithValues: files.map { ($0, file.url) }))
            }
            images.cleanUp()
            findOlderImages()
        }
    }

    /// A save, open or share panel is up or gone: it takes the focus from the gallery panel or window, which
    /// stay open.
    func hold(_ up: Bool) { holdingUI += up ? 1 : -1 }

    @discardableResult
    private func report(_ error: Error, _ context: String) -> String {
        let message = String(localized: "\(context): \(error.localizedDescription)")
        errorMessage = message
        let code = (error as NSError).code, domain = (error as NSError).domain
        log.error(
            "\(context, privacy: .public) failed: \(domain, privacy: .public) \(code, privacy: .public) – \(String(describing: error))")
        return message
    }

    /// Deletes the settings and folders of a `temporary` store (nothing for the real one).
    func removeTemporaryData() {
        guard let (suite, directory) = temporaryData else { return }
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: URL.libraryDirectory.appending(path: "Preferences/\(suite).plist"))
        try? FileManager.default.removeItem(at: directory)
    }
}
