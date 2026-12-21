import AppKit
import Observation
import Synchronization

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
    var retention: Retention {
        didSet {
            guard retention != oldValue else { return }
            prefs.set(retention.rawValue, .retention)
            // Older versions must not interpret a limited duration as "delete everything unprotected".
            prefs.set(retention != .current, .keepArchive)
            storageRevision += 1
            cleanUp()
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
    /// The login item waits for approval in System Settings → General → Login Items & Extensions.
    var launchAtLoginNeedsApproval: Bool {
        _ = loginItemCheck
        return system.loginItem.status() == .requiresApproval
    }
    var launchAtLogin: Bool {
        get {
            access(keyPath: \.launchAtLogin)
            _ = loginItemCheck
            let status = system.loginItem.status()
            return status != .notRegistered && status != .notFound
        }
        set {
            guard !dryRun else { return }  // never registers a temporary build as login item
            withMutation(keyPath: \.launchAtLogin) {
                do {
                    if newValue { try system.loginItem.register() } else { try system.loginItem.unregister() }
                    if newValue, system.loginItem.status() == .requiresApproval { system.loginItem.openSettings() }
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

    private(set) var history: [Wallpaper] = [] {
        didSet { storageRevision += 1 }
    }
    private(set) var favorites: [Wallpaper] = [] {
        didSet { storageRevision += 1 }
    }
    /// What the gallery shows.
    var collection: Collection = .recent {
        didSet {
            if collection != oldValue { index = 0; navigationRevision += 1 }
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
    private(set) var previews: [String: NSImage] = [:]
    private(set) var failedPreviews: Set<String> = []
    /// Images without a small preview (Spotlight) whose full image isn't downloaded yet – found when the
    /// preview was asked for, so the view needs no file check per redraw.
    private(set) var awaitingPreviewDownload: Set<String> = []
    /// Images whose full image is being downloaded for their preview (asked for with `download`).
    private(set) var loadingPreviewDownload: Set<String> = []
    /// What the screens show right now (refreshed on events, not on every redraw); `nil`: unreadable.
    private(set) var shownWallpapers: [URL?] = []
    /// While > 0 (an open, save or share panel is up), the gallery panel and the
    /// window stay open even though they lose focus.
    private(set) var holdingUI = 0 {
        // Synchronously, before the panel or the policy switch takes the focus
        didSet { if (holdingUI > 0) != (oldValue > 0) { onHoldChange?(holdingUI > 0) } }
    }
    @ObservationIgnored var onHoldChange: ((Bool) -> Void)?
    /// Bumped when the login item may have changed in System Settings.
    private(set) var loginItemCheck = 0
    private(set) var storageRevision = 0
    private var fetching = false
    private var historyTask: Task<Void, Never>?
    @ObservationIgnored private var startupTask: Task<Void, Never>?
    var refreshing: Bool { fetching || historyTask != nil }
    private(set) var lastSuccessfulCheck: Date?
    @ObservationIgnored private var shareSequence = 0
    @ObservationIgnored private var preparingSave: Task<Void, Never>?
    private var applying = 0 {
        didSet { if applying == 0 { resumeApplyWaiters() } }
    }
    /// The applies past their downloads (making variants, setting, recording).
    @ObservationIgnored private var settingDesktop = 0 {
        didSet { if settingDesktop == 0 { resumeApplyWaiters() } }
    }
    /// Waiting in `noApplyRunning` until the running applies have ended; they check again when resumed.
    @ObservationIgnored private var applyWaiters: [CheckedContinuation<Void, Never>] = []
    var isApplying: Bool { applying > 0 }
    var busy: Bool { refreshing || applying > 0 }

    var gallery: [Wallpaper] { collection == .favorites ? favorites : history }
    var current: Wallpaper? { outside ?? (gallery.indices.contains(index) ? gallery[index] : nil) }
    var canShowOlder: Bool { outside != nil ? !gallery.isEmpty : index < gallery.count - 1 }
    var canShowNewer: Bool { outside == nil && index > 0 }
    /// The connected displays, main display first – updated when displays come and go.
    private(set) var displays: [Display] = []
    var hasMultipleDisplays: Bool { displays.count > 1 }

    /// Snapshots and runs without an app bundle (`swift run`): never touch the real desktop or login items.
    var dryRun = false
    /// The settings suite and folder of a `temporary` store, removed by `removeTemporaryData`.
    @ObservationIgnored private let temporaryData: (suite: String, directory: URL)?
    @ObservationIgnored private var stopped = false

    @ObservationIgnored let prefs: Preferences
    @ObservationIgnored let library: Library
    /// The files Wallglobe wrote – the only ones cleanup may delete.
    @ObservationIgnored let ownedFiles: OwnedFiles
    @ObservationIgnored private let client: any WallpaperService
    /// The screens and their wallpapers (a stand-in in tests).
    @ObservationIgnored let desktop: any DesktopEnvironment
    @ObservationIgnored private let system: SystemHooks
    /// `~/Pictures/Wallglobe`, unless the user chose another folder.
    @ObservationIgnored private let defaultFolder: URL
    /// No automatic work while the Mac sleeps, the screens sleep or another user is active. Each is
    /// tracked on its own: the screens waking up while the session is still inactive resumes nothing.
    @ObservationIgnored private var away: Set<Absence> = []
    private var sessionActive: Bool { away.isEmpty }
    private enum Absence { case systemAsleep, screensAsleep, sessionInactive }
    @ObservationIgnored private var reapplyTask: Task<Void, Never>?
    /// Bumped when source or region change, so that work for the old feed is dropped.
    @ObservationIgnored private var generation = 0
    /// Bumped for every apply when it starts, so that a slow download can't override a newer choice.
    @ObservationIgnored private var applySequence = 0
    /// Picks on different displays can finish in either order. An all-display action supersedes every pick.
    @ObservationIgnored private var displayPicks: [CGDirectDisplayID: Int] = [:]
    /// Bumped whenever an apply has changed the desktop and its bookkeeping (`record`) – unlike
    /// `applySequence`, only by an apply that got that far, also one that was already running.
    @ObservationIgnored private var desktopChanges = 0
    /// The last folder change's moving of the wallpapers (tests wait for it).
    @ObservationIgnored private(set) var folderWork: Task<Void, Never>?
    @ObservationIgnored private var favoriteRecovery: Task<Void, Never>?
    @ObservationIgnored private var favoriteDownloads: Task<Void, Never>?
    /// The part of `desktopChanges` that moving the wallpapers to a new folder made (see `folderChanged`).
    @ObservationIgnored private var folderMoves = 0
    /// The sequence number of the last apply the user asked for.
    @ObservationIgnored private var lastUserApply = 0
    @ObservationIgnored private var lastSuccessfulPick = 0
    @ObservationIgnored private var userChoices = 0
    @ObservationIgnored private var navigationRevision = 0
    /// Bumped when the rotation settings change, so that a slow rotation for the old settings is dropped.
    @ObservationIgnored private var rotationRevision = 0
    /// Bumped when dimming is switched, so that a slow switch can't undo a later one.
    @ObservationIgnored private var dimmingRevision = 0
    /// Tests: runs once a dimming switch has made its variants, before it records them.
    @ObservationIgnored var beforeDimmingBookkeeping: (() async -> Void)?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var backoff = FeedBackoff()
    /// A request that came in while a refresh was running: force/applyNewest add up, it stays automatic
    /// (Low Data Mode, cancelled on sleep) only if all merged requests were.
    private final class RefreshRequest {
        var force: Bool
        var applyNewestAfter: Int?
        var automatic: Bool
        var result: Result<Void, WallglobeError> = .failure(.failed)
        // Cancellation handlers can run off the main actor. A coalesced check may have other callers.
        nonisolated private let callers = Mutex(1)
        var wanted: Bool { callers.withLock { $0 > 0 } }
        func join() { callers.withLock { $0 += 1 } }
        nonisolated func withdraw() { callers.withLock { $0 -= 1 } }

        init(force: Bool, applyNewestAfter: Int? = nil, automatic: Bool) {
            self.force = force
            self.applyNewestAfter = applyNewestAfter
            self.automatic = automatic
        }
    }
    @ObservationIgnored private var pendingRefresh: RefreshRequest?
    @ObservationIgnored private var automaticRefreshRunning = false
    /// A running download, shared by everyone who asks for the same image and size.
    private struct Download {
        let token: UUID
        let task: Task<URL?, Never>
        /// Started by background work: cancelled when the Mac goes to sleep, replaced when the user asks for it.
        let automatic: Bool
        /// Also wanted for something other than a preview (applying, a favorite, …).
        var pinned: Bool
        /// Previews waiting for it; when the last one is cancelled (the menu closed) and it isn't pinned, it stops.
        var previewWaiters = 0
        /// Set when the user's request replaced it: whoever waited for this one gets that one's result.
        let handoff = Handoff()
    }
    private final class Handoff {
        var successor: Download?
    }
    @ObservationIgnored private var downloads: [String: Download] = [:]
    @ObservationIgnored private var scopedFolder: URL?
    @ObservationIgnored private var scheduler: NSBackgroundActivityScheduler?
    @ObservationIgnored private var rotationScheduler: NSBackgroundActivityScheduler?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// Bumped when the folder changes, so that moving images to an earlier choice stops.
    @ObservationIgnored private var folderRevision = 0
    /// Files being written (path → the writer), from before they are recorded as Wallglobe's until they
    /// have their name.
    @ObservationIgnored private var writers: [String: Task<Bool, Error>] = [:]
    @ObservationIgnored private var cleanupTask: Task<Void, Never>?
    @ObservationIgnored private var confirmedRemovals: [String: String]?
    /// Files being deleted by the cleanup (off the main actor); downloads and writes wait for it.
    @ObservationIgnored private var deletion: Task<Set<String>, Never>?
    /// Files being checked off the main actor (`reservedCachedFile`), with how many checks: never deleted meanwhile.
    @ObservationIgnored private var checking: [String: Int] = [:]
    /// Files that got their name since the cleanup's last scan started (see `runCleanUp`).
    @ObservationIgnored private var publishedSinceScan: Set<String> = []
    /// Watches for the network coming back: a background check that found none is retried then.
    @ObservationIgnored private var networkTask: Task<Void, Never>?
    /// The network came back while a refresh was running (see `networkCameBack`): whether it is usable.
    @ObservationIgnored private var networkReturned: Bool?
    @ObservationIgnored private var cleanupAgain = false
    /// Reading the favorites again after a failed read (see `setFavorite`).
    @ObservationIgnored private var favoritesReload: Task<Void, Never>?
    /// Favorites changes waiting for that read; quitting waits for them (see `AppDelegate`).
    @ObservationIgnored private(set) var waitingFavoriteChanges = 0
    /// Files that block an image (see `reportBlocked`), logged and reported already.
    @ObservationIgnored private var blockedFiles: Set<String> = []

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
        ownedFiles = OwnedFiles(directory: library.directory, migrating: preferences)
        self.client = client
        self.desktop = desktop
        self.system = system
        defaultFolder = folder
        self.folder = folder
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
        if let last = preferences.date(.lastCheck) {
            if !preferences.has(.feedChecks), preferences.string(.market) == market {
                lastSuccessfulCheck = last
                preferences.recordCheck(last, source: source, market: market)
            } else if preferences.has(.feedChecks), last != lastSuccessfulCheck {
                // The implicit system region changed while the app was closed.
                preferences.remove(.lastCheck)
                preferences.remove(.lastAttempt)
                preferences.remove(.checkedImageID)
            }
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
        ownedFiles.onSave = { [weak self] saved in
            guard let self else { return }
            if saved { unsavedLists.remove(OwnedFiles.fileName) } else { unsavedLists.insert(OwnedFiles.fileName) }
        }
        loadHistory()
    }

    // MARK: Lifecycle

    func start() {
        system.dockIcon(showDockIcon, false)
        startWork()
    }

    /// Everything `start` does but the Dock icon (tests run without an app).
    func startWork() {
        resolveFolder()
        recoverFavorites(from: defaultFolder)
        let folder = folder
        Task {
            await Desktop.recoverTrash(in: folder)
            await Desktop.removeStalePartials(in: folder)
            await DurableFile.removeLeftovers(in: library.directory)
        }
        observeSystem()
        scheduleChecks()
        scheduleRotation()
        startupTask = Task { [generation, historyTask, navigationRevision] in
            await historyTask?.value
            let stored = await library.allHistories()
            guard !stopped else { return }
            // Images seen before the archive existed keep their titles.
            library.addToArchive((stored ?? []) + favorites)
            if generation == self.generation {
                applied = prefs.string(.appliedID).flatMap(wallpaper(withID:))
                if collection == .recent, navigationRevision == self.navigationRevision,
                    let id = applied?.id, let i = history.firstIndex(where: { $0.id == id })
                {
                    index = i
                }
                updateShownWallpapers()
            }
            startupTask = nil
            if refreshTask == nil { refresh(force: history.isEmpty, automatic: true) }
        }
    }

    var hasPendingWrites: Bool { waitingFavoriteChanges > 0 || !writers.isEmpty }

    /// Allow a pending favorites change and the final record of an exFAT copy to finish before quitting.
    func finishPendingWrites() async {
        let deadline = ContinuousClock.now + .seconds(5)
        while waitingFavoriteChanges > 0, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        stop()
        // No new writers can start. A slow copy must still commit its final identity.
        for writer in writers.values { _ = try? await writer.value }
        Library.waitForPendingWrites()
        OwnedFiles.waitForPendingWrites()
    }

    /// Stop producers before draining the two persistence queues.
    func stop() {
        guard !stopped else { return }
        stopped = true
        generation += 1
        applySequence += 1
        displayPicks.removeAll()
        folderRevision += 1
        dimmingRevision += 1
        scheduler?.invalidate()
        rotationScheduler?.invalidate()
        observers.forEach {
            system.workspaceNotifications.removeObserver($0)
            system.appNotifications.removeObserver($0)
        }
        observers.removeAll()
        historyTask?.cancel()
        historyTask = nil
        startupTask?.cancel()
        preparingSave?.cancel()
        networkTask?.cancel()
        refreshTask?.cancel()
        reapplyTask?.cancel()
        favoriteRecovery?.cancel()
        favoriteDownloads?.cancel()
        folderWork?.cancel()
        cleanupTask?.cancel()
        deletion?.cancel()
        for download in downloads.values { download.task.cancel() }
        Library.waitForPendingWrites()
        OwnedFiles.waitForPendingWrites()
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
        let s = system.makeScheduler("io.github.spielkind.wallglobe.\(name)")
        s.repeats = true
        s.interval = interval
        s.tolerance = interval / 10
        s.qualityOfService = .utility
        s.schedule { [weak self] done in
            Task { @MainActor in
                // macOS asks to defer (e.g. on battery under load, or going to sleep): try again later
                guard let self, (rotation ? self.rotationScheduler : self.scheduler)?.shouldDefer != true else { return done(.deferred) }
                // While the screens sleep there's nothing to do; waking up triggers a check anyway
                guard !self.stopped, self.sessionActive else { return done(.finished) }
                await work(self)
                done(.finished)
            }
        }
        return s
    }

    private func observeSystem() {
        let ws = system.workspaceNotifications
        func on(_ center: NotificationCenter, _ name: Notification.Name, _ action: @escaping @MainActor (WallpaperStore) -> Void) {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { if let self { action(self) } }
                })
        }
        let absences: [(Absence, leaving: Notification.Name, back: Notification.Name)] = [
            (.systemAsleep, NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
            (.screensAsleep, NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
            (.sessionInactive, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification),
        ]
        for (absence, leaving, back) in absences {
            // Going away: stop automatic work so it never holds up sleep
            on(ws, leaving) { store in
                store.away.insert(absence)
                store.pauseAutomaticWork()
            }
            // Coming back (wake, screens wake, unlock, user switch): check – only if something is due
            on(ws, back) { store in
                store.away.remove(absence)
                store.resumeAutomaticWork()
            }
        }
        // A custom folder on a volume that wasn't mounted at launch
        on(ws, NSWorkspace.didMountNotification) {
            $0.storageRevision += 1; $0.retryFolder()
        }
        observers.append(
            ws.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] note in
                let volume = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
                MainActor.assumeIsolated { self?.volumeUnmounted(volume) }
            })
        on(ws, NSWorkspace.activeSpaceDidChangeNotification) {
            $0.storageRevision += 1; $0.scheduleReapply()
        }
        // Back from System Settings, where the login item may have been approved
        on(system.appNotifications, NSApplication.didBecomeActiveNotification) { $0.checkLoginItem() }
        on(system.appNotifications, NSApplication.didChangeScreenParametersNotification) { store in
            store.storageRevision += 1
            store.updateDisplays()
            store.scheduleReapply()
        }
        // Background checks don't wait for a network: when one comes back, a due check runs (feeds may use
        // any network); when one comes back that background downloads may use (not in Low Data Mode, not
        // expensive), missing images are fetched, too
        let network = system.network()
        networkTask = Task { [weak self] in
            var wasSatisfied = true, wasUsable = true
            for await (satisfied, usable) in network {
                if (satisfied && !wasSatisfied) || (usable && !wasUsable) { self?.networkCameBack(usable: usable) }
                (wasSatisfied, wasUsable) = (satisfied, usable)
            }
        }
    }

    /// `usable`: background downloads may use the network.
    private func networkCameBack(usable: Bool) {
        guard sessionActive else { return }
        // A check running now may still be failing for lack of network: checked again once it has ended
        if refreshTask != nil {
            networkReturned = networkReturned == true || usable
            return
        }
        // A new image that couldn't be set yet doesn't wait for the 10-minute pause after a failed attempt
        refresh(force: usable && pendingApply && !feedDue(now: .now), automatic: true)
        // Without a check (none due), favorites that couldn't be downloaded are still fetched
        if usable, refreshTask == nil { scheduleMissingFavorites() }
    }

    private func resumeAutomaticWork() {
        retryFolder()
        guard sessionActive else { return }
        refresh(automatic: true)
        Task { await rotateIfDue() }
    }

    private func pauseAutomaticWork() {
        reapplyTask?.cancel()
        favoriteDownloads?.cancel()
        favoriteDownloads = nil
        networkReturned = nil
        for (key, download) in downloads where download.automatic {
            downloads[key] = nil  // first, so nobody joins a download that is being cancelled
            download.task.cancel()
        }
        if automaticRefreshRunning {
            // A request of the user waiting behind it isn't paused by sleep: it runs now. With another
            // user active it is dropped – it could set the wallpaper of a session nobody is looking at
            let userRequest = away.contains(.sessionInactive) ? nil : pendingRefresh.flatMap { $0.automatic ? nil : $0 }
            refreshTask?.cancel()
            refreshTask = nil
            pendingRefresh = nil
            generation += 1  // drops the cancelled work's results
            fetching = false
            if let userRequest { enqueue(userRequest) }
        }
    }

    // MARK: Refresh

    /// Fetches the feed if due (or forced). With auto-change on, a newly published image is applied once;
    /// `applyNewest` applies the newest image even if it was applied before (after switching feeds).
    func refresh(force: Bool = false, applyNewest: Bool = false, automatic: Bool = false) {
        enqueue(RefreshRequest(force: force, applyNewestAfter: applyNewest ? lastSuccessfulPick : nil, automatic: automatic))
    }

    @discardableResult
    private func enqueue(_ request: RefreshRequest) -> RefreshRequest {
        guard !stopped else { return request }
        saveUnsavedLists()  // also when not due (no network needed)
        // Until the history is loaded, only runRefresh can decide whether an image needs a retry.
        if request.automatic && (!sessionActive || (!request.force && historyTask == nil && !isDue(now: .now))) { return request }
        if refreshTask != nil {
            // One refresh at a time; remember the request and run it afterwards
            if let pending = pendingRefresh, pending.wanted {
                pending.join()
                pending.force = request.force || pending.force
                pending.applyNewestAfter = request.applyNewestAfter ?? pending.applyNewestAfter
                pending.automatic = request.automatic && pending.automatic
                return pending
            }
            pendingRefresh = request
            return request
        }
        let generation = generation
        automaticRefreshRunning = request.automatic
        refreshTask = Task {
            await runRefresh(request, generation: generation)
            guard generation == self.generation else { return }
            refreshTask = nil
            automaticRefreshRunning = false
            let next = pendingRefresh
            pendingRefresh = nil
            if let next, next.wanted {
                enqueue(next)
                return
            }
            if let usable = networkReturned {
                networkReturned = nil
                networkCameBack(usable: usable)
                if refreshTask != nil { return }
            }
            // Work that waited for the refresh: a due rotation (skipped while refreshing), missing favorites
            guard request.wanted else { return }
            await rotateIfDue()
            scheduleMissingFavorites()
        }
        return request
    }

    func refreshAndWait(force: Bool = false, automatic: Bool = false) async {
        refresh(force: force, automatic: automatic)
        await waitForRefresh()
    }

    /// A rotation or download after the fetch can change the UI's error message, not this request's result.
    func checkForNewImages() async throws {
        try Task.checkCancellation()
        let request = enqueue(RefreshRequest(force: true, automatic: false))
        await withTaskCancellationHandler {
            await waitForRefresh()
        } onCancel: {
            request.withdraw()
        }
        try Task.checkCancellation()
        try request.result.get()
    }

    private func waitForRefresh() async {
        await waitForLibrary()
        while let task = refreshTask {
            await task.value
            if refreshTask == task { break }
        }
    }

    private func runRefresh(_ request: RefreshRequest, generation: Int) async {
        await waitForLibrary()
        guard generation == self.generation, !Task.isCancelled, request.wanted else { return }
        let now = Date.now
        if !request.force, !isDue(now: now) { return }
        let previousAttempt = prefs.date(.lastAttempt)
        prefs.set(now, .lastAttempt)
        fetching = true
        defer { if generation == self.generation { fetching = false } }
        // A second Spotlight fetch would pick different images instead of retrying the outstanding one.
        if request.automatic, pendingApply, !feedDue(now: now) {
            await applyDailyIfNeeded(request, generation: generation)
            return
        }
        let source = source, market = market
        do {
            // A daily shortcut can also join an already running manual check. With an offline
            // fallback, no feed request needs to hold that shortcut waiting for connectivity.
            var fetched = try await client.fetch(source, market: market, automatic: request.automatic || !publishedHistory.isEmpty)
            guard generation == self.generation, !Task.isCancelled, request.wanted else { return }
            backoff = FeedBackoff()
            if source == .spotlight {
                // Spotlight repeats images on later days; an image seen before keeps its first day, so its
                // downloaded file (named after that day) is found again
                let archived = Dictionary(library.archive.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                fetched = fetched.map { new in archived[new.id].map { new.withDay($0.day) } ?? new }
            }
            let checked = Date.now
            prefs.set(checked, .lastCheck)
            prefs.recordCheck(checked, source: source, market: market)
            lastSuccessfulCheck = checked
            request.result = .success(())
            let selectedID = current?.id
            let merged = Self.merge(fetched, into: history, source: source)
            if let first = merged.first { prefs.set(first.id, .checkedImageID) }
            let changed = merged != history
            if changed {
                history = merged
                library.saveHistory(history, source: source, market: market)
                library.addToArchive(history)
            }
            prunePreviews()
            errorMessage = nil
            log.notice("Fetched \(fetched.count) \(source.rawValue, privacy: .public) images for \(market, privacy: .public)")
            if collection == .recent { index = selectedID.flatMap { id in history.firstIndex { $0.id == id } } ?? 0 }
            await applyDailyIfNeeded(request, generation: generation)
            if generation == self.generation, changed || retention != .always { cleanUp() }
        } catch {
            // Without a network nothing was asked of the server: no 10-minute pause, the next event may retry
            if WallpaperClient.isOffline(error), generation == self.generation,
                prefs.date(.lastAttempt).map({ abs($0.timeIntervalSince(now)) < 1 }) == true
            {
                if let previousAttempt { prefs.set(previousAttempt, .lastAttempt) } else { prefs.remove(.lastAttempt) }
            }
            guard !Task.isCancelled, request.wanted, generation == self.generation, (error as? URLError)?.code != .cancelled else { return }
            if !WallpaperClient.isOffline(error) { backoff.failed() }
            // Offline, slow or Low Data Mode during a background check: try again later, no error message
            if request.automatic, WallpaperClient.isTransient(error) { return }
            request.result = .failure(.message(report(error, String(localized: "Refresh"))))
        }
    }

    private func applyDailyIfNeeded(_ request: RefreshRequest, generation: Int) async {
        let available = publishedHistory
        guard request.wanted, autoChange, sessionActive, userChoices == 0, let newest = available.first,
            request.applyNewestAfter == lastSuccessfulPick || pendingApply
        else { return }
        let images = perDisplay ? Plan.daily(available, count: desktop.screens.count) : [newest]
        let outcome = await apply(images, reason: .daily, generation: generation, unchanged: { request.wanted })
        guard generation == self.generation, !Task.isCancelled, outcome == .applied else { return }
        prefs.set(newest.id, .autoAppliedID)
        prefs.set(Date.now, .lastRotation)
        if collection == .recent { index = history.firstIndex { $0.id == newest.id } ?? 0 }
    }

    /// A minimum interval for the existing scheduler and wake events, not an extra timer.
    nonisolated struct FeedBackoff {
        private var minutes: TimeInterval = 0
        private(set) var delay: TimeInterval = 10 * 60

        mutating func failed() {
            minutes = min(max(10, minutes * 2), 300)
            if minutes > 10 { delay = minutes * 60 * .random(in: 1...1.2) }
        }
    }

    /// Bing publishes once a day (at midnight in the market). After that moment Wallglobe checks once and,
    /// if the image isn't there yet, every 30 minutes until it is – about one or two requests a day.
    /// Spotlight has no schedule; it is checked once a day.
    private func isDue(now: Date) -> Bool {
        if let attempt = prefs.date(.lastAttempt), (0..<backoff.delay).contains(now.timeIntervalSince(attempt)) { return false }
        return pendingApply || feedDue(now: now)
    }

    private func feedDue(now: Date) -> Bool {
        // The check may have succeeded but its history failed to reach disk before quitting.
        if let expected = prefs.string(.checkedImageID) {
            if expected != history.first?.id { return true }
        } else if pendingApply {
            // Older versions didn't record the ID of a successful check. Validate once before retrying.
            return true
        }
        return Self.isDue(source: source, lastCheck: prefs.date(.lastCheck), nextPublication: nextPublication, now: now)
    }

    private var publishedHistory: [Wallpaper] {
        let now = Date.now
        return history.filter { $0.isPublished(at: now) }
    }

    /// A new image that couldn't be applied yet (download failed or was cancelled by sleep): it is retried.
    private var pendingApply: Bool {
        autoChange && publishedHistory.first.map { $0.id != prefs.string(.autoAppliedID) } == true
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

    /// A preview of tomorrow's image must not postpone today's check by another day.
    var nextPublication: Date? {
        guard source == .bing else { return nil }
        let now = Date.now
        let starts = history.compactMap(\.published)
        let upcoming = starts.filter { $0 > now && $0.timeIntervalSince(now) <= Bing.maxFutureStart }.min()
        let regular = starts.filter { $0 <= now }.max()?.addingTimeInterval(24 * 60 * 60)
        return [regular, upcoming].compactMap { $0 }.min()
    }

    private func feedChanged() {
        generation += 1
        refreshTask?.cancel()
        refreshTask = nil
        favoriteDownloads?.cancel()
        favoriteDownloads = nil
        pendingRefresh = nil
        fetching = false
        backoff = FeedBackoff()
        prefs.remove(.lastCheck)
        prefs.remove(.checkedImageID)
        lastSuccessfulCheck = prefs.checked(source, market)
        prefs.remove(.lastAttempt)
        history = []
        loadHistory()
        // The previous feed's history is no longer in memory to be saved again (it is fetched again when chosen)
        unsavedLists = unsavedLists.filter {
            [Library.favoritesName, Library.archiveName, OwnedFiles.fileName, Library.historyName(source, market)].contains($0)
        }
        if collection == .recent { index = 0 }
        prunePreviews()
        refresh(force: true, applyNewest: true)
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
        let limit = Self.historyLimit(source)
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

    /// Spotlight images kept in the history (merged from several fetches).
    nonisolated static let spotlightHistoryLimit = 12
    /// Bing images kept: the feed's (it serves 8), an oversized feed doesn't make a huge history file.
    nonisolated static let bingHistoryLimit = 8

    nonisolated static func historyLimit(_ source: Source) -> Int { source == .spotlight ? spotlightHistoryLimit : bingHistoryLimit }

    nonisolated static func merge(_ fetched: [Wallpaper], into old: [Wallpaper], source: Source) -> [Wallpaper] {
        guard source == .spotlight else { return Array(fetched.sorted { $0.day > $1.day }.prefix(bingHistoryLimit)) }
        let known = Set(old.map(\.id))
        return Array((fetched.filter { !known.contains($0.id) } + old).prefix(spotlightHistoryLimit))
    }

    // MARK: Gallery

    func select(offset: Int) {
        navigationRevision += 1
        if outside != nil {
            outside = nil  // back into the list, at the image shown before
            return
        }
        index = min(max(index + offset, 0), max(gallery.count - 1, 0))
    }

    /// Shows an image in the gallery: in the list it belongs to, or on its own if it is in none.
    func focus(_ wallpaper: Wallpaper) {
        navigationRevision += 1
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
        let shown = Desktop.shownWallpapers(on: desktop)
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
        checkLoginItem()
        updateDisplays()
        updateShownWallpapers()
        if collection == .favorites && favorites.isEmpty { collection = .recent }
    }

    /// The login item may have been approved or removed in System Settings: read it again.
    func checkLoginItem() { loginItemCheck += 1 }

    func openLoginItemSettings() { system.loginItem.openSettings() }

    /// Called when the menu closes: decoded previews are the app's biggest memory use.
    /// Keeps the current image's preview (re-creating it on every open costs more than its ~1.4 MB).
    func releasePreviews() {
        shareSequence += 1
        preparingSave?.cancel()
        preparingSave = nil
        let keep = current?.id
        previews = previews.filter { $0.key == keep }
    }

    /// Spotlight has no small previews; its 4K image (~4 MB) is only loaded when asked for.
    func needsPreviewDownload(_ wallpaper: Wallpaper) -> Bool { awaitingPreviewDownload.contains(wallpaper.id) }

    func isLoadingPreviewDownload(_ wallpaper: Wallpaper) -> Bool { loadingPreviewDownload.contains(wallpaper.id) }

    func preview(for wallpaper: Wallpaper, download: Bool = false) async {
        guard previews[wallpaper.id] == nil else { return }
        var file = await cachedFileInBackground(for: wallpaper, uhd: false)
        var data: Data?
        if file == nil {
            if let thumbnail = wallpaper.thumbnailURL {
                data = try? await client.getImage(thumbnail, automatic: false)
            } else if download {
                awaitingPreviewDownload.remove(wallpaper.id)
                // The full image is cached, so applying it later needs no second download. Stops when the
                // menu closes, unless something else needs the image, too.
                loadingPreviewDownload.insert(wallpaper.id)
                file = await ensureDownloaded(wallpaper, forPreview: true)
                loadingPreviewDownload.remove(wallpaper.id)
            } else {
                // Already on its way (asked for before browsing away and back): it shows up when it's there
                if !loadingPreviewDownload.contains(wallpaper.id) { awaitingPreviewDownload.insert(wallpaper.id) }
                return
            }
        }
        // The menu closed or the user browsed on meanwhile – not a failure, and nothing to keep
        guard !Task.isCancelled, previewNeighbourhood.contains(wallpaper.id) else { return }
        failedPreviews.remove(wallpaper.id)
        // Sized for the preview (392 pt wide at 2x), not the 4K original
        let image = await Desktop.thumbnail(of: file, data: data, width: Int(Layout.previewWidth) * 2)
        let keep = previewNeighbourhood
        guard !Task.isCancelled, keep.contains(wallpaper.id) else { return }
        guard let image else {
            failedPreviews.insert(wallpaper.id)
            return
        }
        // Keep only the current image and its neighbours
        previews = previews.filter { keep.contains($0.key) }
        previews[wallpaper.id] = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    /// The images whose previews are worth keeping: the current one and its neighbours in the list (or,
    /// for an image shown outside the lists, the one the list shows).
    private var previewNeighbourhood: Set<String> {
        let gallery = gallery
        guard gallery.indices.contains(index) else { return Set([outside?.id].compactMap { $0 }) }
        if let outside { return [outside.id, gallery[index].id] }
        return Set(gallery[max(0, index - 1)...min(gallery.count - 1, index + 1)].map(\.id))
    }

    private func prunePreviews() {
        let ids = Set(history.map(\.id) + favorites.map(\.id))
        previews = previews.filter { ids.contains($0.key) }
        failedPreviews.formIntersection(ids)
        awaitingPreviewDownload.formIntersection(ids)
    }

    // MARK: Favorites

    func isFavorite(_ wallpaper: Wallpaper) -> Bool { favorites.contains { $0.id == wallpaper.id } }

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
                        recoverFavorites(from: defaultFolder)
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
        if collection == .favorites {
            if favorites.isEmpty { collection = .recent } else { index = min(index, favorites.count - 1) }
        }
        prunePreviews()
    }

    @discardableResult
    private func changeFavorite(_ wallpaper: Wallpaper, add: Bool) -> Bool {
        let updated = add ? [wallpaper] + favorites : favorites.filter { $0.id != wallpaper.id }
        guard library.saveFavorites(updated) else {
            errorMessage = String(localized: "Favorites couldn't be changed. The list may be too large.")
            return false
        }
        if !add {
            let selected = current?.id
            favorites = updated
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
            favorites = updated
            library.addToArchive([wallpaper])
            if collection == .favorites { index += 1 }  // stay on the image shown
            Task { _ = await ensureDownloaded(wallpaper) }
        }
        return true
    }

    // MARK: Actions

    func applyCurrent() {
        guard let current else { return }
        Task { await apply([current], reason: .user) }
    }

    /// Sets the current image on one display – if it is still connected (the menu may have been open
    /// while displays changed).
    func applyCurrent(onDisplay display: Display) {
        updateDisplays()
        guard let current, displays.contains(display) else { return }
        Task { await apply([current], target: .screen(display.number), reason: .user) }
    }

    /// A connected display: its stable key (see `Desktop.key`), its current number and a name for the menu.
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
        guard !Task.isCancelled else { return false }
        userChoices += 1
        defer { userChoices -= 1 }
        let generation = generation, choice = lastUserApply, changes = desktopChanges
        await waitForLibrary()
        guard !Task.isCancelled, generation == self.generation, choice == lastUserApply else { return false }
        if refreshTask != nil {
            await waitForRefresh()
        } else if publishedHistory.isEmpty || feedDue(now: .now) {
            // With a fallback, don't wait for connectivity before using it.
            await refreshAndWait(force: true, automatic: !publishedHistory.isEmpty)
        }
        let available = publishedHistory
        guard !Task.isCancelled, generation == self.generation, choice == lastUserApply, let newest = available.first else { return false }
        let screens = desktop.screens
        let images = perDisplay ? Plan.daily(available, count: screens.count) : [newest]
        if changes != desktopChanges, !screens.isEmpty,
            screens.enumerated().allSatisfy({ i, screen in
                guard let url = desktop.imageURL(for: screen) else { return false }
                return ownFiles(of: images[i % images.count]).contains(url.standardizedFileURL)
            })
        {
            focus(newest)
            return true
        }
        guard await apply(images, reason: .user, anySize: feedDue(now: .now)) == .applied else { return false }
        focus(newest)
        return true
    }

    /// A random image that is already downloaded – works offline. Falls back to the recent images.
    @discardableResult
    func applyRandom() async -> Bool {
        userChoices += 1
        defer { userChoices -= 1 }
        let started = applySequence
        await waitForLibrary()
        let downloaded = await pool(.downloaded)
        // Another image was set while the folder was being listed: that choice wins
        guard applySequence == started else { return false }
        let picks = randomPicks(from: randomPool(downloaded: downloaded))
        guard !picks.isEmpty else { return false }
        let sequence = applySequence + 1
        let result = await apply(picks, reason: .user, anySize: true)
        if result == .applied {
            focus(picks[0])  // the preview follows
            return true
        }
        // Not downloaded and the network is away: a downloaded one instead – unless another image was
        // chosen meanwhile, which wins
        guard result == .failed, applySequence == sequence else { return false }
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
        let now = Date.now
        return Plan.randomPool(downloaded: downloaded, archive: library.archive, source: source, since: since)
            .filter { $0.isPublished(at: now) }
    }

    private func rotateIfDue() async {
        guard rotation > 0, sessionActive,
            Plan.isRotationDue(last: prefs.date(.lastRotation), interval: TimeInterval(rotation * 60), now: .now)
        else { return }
        // Not while the new image of the day is being fetched or set – it has priority
        guard !refreshing, !isApplying, userChoices == 0 else { return }
        let revision = rotationRevision, last = prefs.date(.lastRotation), sequence = applySequence, generation = generation
        // Downloaded images first: rotation then works offline and right after wake, before the network is back
        let (pool, downloadedIDs) = await listedPool(rotationPool)
        // Settings changed, an image was set or rotation ran while the folder was being listed: that wins
        guard rotation > 0, sessionActive, !refreshing, !isApplying, userChoices == 0, revision == rotationRevision,
            sequence == applySequence,
            generation == self.generation, prefs.date(.lastRotation) == last,
            Plan.isRotationDue(last: last, interval: TimeInterval(rotation * 60), now: .now)
        else { return }
        let count = perDisplay ? desktop.screens.count : 1
        let onScreen = Set(pool.filter(isShown).map(\.id))
        let downloaded = pool.filter { downloadedIDs.contains($0.id) }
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
            from: pool, count: perDisplay ? desktop.screens.count : 1, avoiding: onScreen, preferring: preferred,
            using: &generator)
    }

    /// Images to rotate through. "Downloaded" are those in the archive with a file in the folder.
    func pool(_ pool: RotationPool) async -> [Wallpaper] { await listedPool(pool).images }

    /// The pool and which of its images have a file in the folder – from one folder listing off the main
    /// thread instead of a file check per image (the folder may be on a network drive).
    private func listedPool(_ pool: RotationPool) async -> (images: [Wallpaper], downloaded: Set<String>) {
        let names = await Desktop.fileNames(in: folder)
        let isDownloaded = { (wallpaper: Wallpaper) in wallpaper.fileNames.contains(where: names.contains) }
        let images =
            switch pool {
            case .recent: history
            case .favorites: favorites
            case .downloaded: library.archive.filter(isDownloaded)
            }
        let now = Date.now
        let available = images.filter { $0.isPublished(at: now) }
        return (available, Set(available.filter(isDownloaded).map(\.id)))
    }

    /// The full-size file, never just the gallery thumbnail. This does not start a download.
    func cachedSize(of wallpaper: Wallpaper) async -> ImageDimensions? {
        let revision = folderRevision
        let candidates = wallpaper.fileNames.map { folder.appending(path: $0) } + fallbackFiles(for: wallpaper)
        let keys = await reserve(candidates)
        defer { release(keys) }
        guard revision == folderRevision, !Task.isCancelled else { return nil }
        let size = await ImageFileChecks.cachedSize(candidates, owned: ownedFiles.files)
        return revision == folderRevision ? size : nil
    }

    func fileToShare(_ wallpaper: Wallpaper) async -> URL? {
        shareSequence += 1
        let request = shareSequence
        guard current?.id == wallpaper.id, let file = await ensureDownloaded(wallpaper),
            !Task.isCancelled, request == shareSequence, current?.id == wallpaper.id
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
        let revision = navigationRevision
        guard !Task.isCancelled, let current, let file = await ensureDownloaded(current),
            !Task.isCancelled, revision == navigationRevision, current.id == self.current?.id
        else { return }
        guard let target = await system.saveLocation("\(current.day) \(current.title).jpg", hold) else { return }
        guard target.resolvingSymlinksInPath().standardizedFileURL != file.resolvingSymlinksInPath().standardizedFileURL else {
            errorMessage = String(localized: "The image is already saved at this location.")
            return
        }
        do {
            // Only an atomic write: an existing file is replaced by the complete copy or left untouched
            try await Desktop.copy(file, to: target)
            // A copy the user saved is theirs – never clean it up, even if it has one of our names
            try? await ownedFiles.update { $0[Self.ownedKey(target)] = nil }
        } catch { report(error, String(localized: "Save")) }
    }

    func openFullSize() async {
        guard let current, let file = await ensureDownloaded(current) else { return }
        system.open(file)
    }

    func revealInFinder() async {
        guard let current, let file = await ensureDownloaded(current) else { return }
        system.reveal(file)
    }

    func openInfo() {
        // Checked again here: only https links ever reach the browser
        if let link = current?.infoURL.flatMap({ WallpaperClient.webLink($0.absoluteString) }) {
            system.open(link)
        }
    }

    /// The file of the image on the main display, for Shortcuts.
    func appliedFile() async -> URL? {
        guard let applied else { return nil }
        // The picture on the main display (the JPEG behind a dimmed variant), else a copy in the folder
        if let shown = shownWallpapers.first ?? nil {
            let jpeg = shown.deletingLastPathComponent().appending(path: Desktop.undimmedName(shown.lastPathComponent))
            if await ImageFileChecks.isReadableFile(jpeg) { return jpeg }
        }
        return await ensureDownloaded(applied, anySize: true)
    }

    /// Shortcuts must not report success for a favorite saved only in memory.
    func addFavorite(_ wallpaper: Wallpaper) async -> Bool {
        if isFavorite(wallpaper), unsavedLists.contains(Library.favoritesName) { library.saveFavorites(favorites) }
        guard await setFavorite(wallpaper, true) else { return false }
        let file = await ensureDownloaded(wallpaper, anySize: true)
        await Library.waitForSaveReports()
        return file != nil && isFavorite(wallpaper) && !unsavedLists.contains(Library.favoritesName)
    }

    func chooseFolder() async {
        guard let url = await system.folderLocation(folder, hold) else { return }
        // The folder in use chosen again: nothing changes (and its access must not end)
        guard !Self.isSameFolder(url, folder) else { return }
        do {
            let bookmark = try url.bookmarkData(options: .withSecurityScope)
            // Only switch when the new folder is actually usable
            var stale = false
            let resolved = try URL(resolvingBookmarkData: bookmark, options: Self.bookmarkResolution, bookmarkDataIsStale: &stale)
            guard Self.canAccess(resolved) else { throw CocoaError(.fileReadNoPermission) }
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
        /// The feed changed or the automatic change was switched off meanwhile.
        case invalidated
        case failed
    }

    enum ApplyReason { case user, daily, rotation }

    enum Target: Equatable {
        case allScreens
        /// One display, by its number (`Desktop.number`).
        case screen(CGDirectDisplayID)
    }

    /// Downloads (if needed) and sets the images: one on every screen, or one per screen in screen order
    /// (repeating if there are fewer images). Skipped when a newer choice or a feed change came in meanwhile.
    @discardableResult
    private func apply(
        _ wallpapers: [Wallpaper], target: Target = .allScreens, reason: ApplyReason, generation: Int? = nil,
        anySize: Bool = false, folderMove: Bool = false, unchanged: (@MainActor () -> Bool)? = nil
    ) async -> ApplyResult {
        guard !stopped, !Task.isCancelled, let first = wallpapers.first else { return .invalidated }
        let generation = generation ?? self.generation
        let rotationRevision = rotationRevision
        applySequence += 1
        let sequence = applySequence
        let manual = reason == .user && !folderMove
        if manual { lastUserApply = sequence; userChoices += 1 }
        let single: CGDirectDisplayID?
        if case .screen(let number) = target, !folderMove {
            single = number
            displayPicks[number] = sequence
        } else {
            single = nil
            displayPicks.removeAll()
        }
        applying += 1
        defer {
            if let single, displayPicks[single] == sequence { displayPicks.removeValue(forKey: single) }
            if manual { userChoices -= 1 }
            applying -= 1
        }
        if dryRun { return .applied }  // no download, no desktop change
        // Checked after every wait and right before the desktop changes: downloads and dimming take time
        func stillWanted() -> ApplyResult? {
            guard !Task.isCancelled, !stopped, !away.contains(.sessionInactive) else { return .invalidated }
            switch reason {
            case .user: break
            case .daily: guard generation == self.generation, autoChange, sessionActive else { return .invalidated }
            case .rotation:
                guard rotation > 0, sessionActive, rotationRevision == self.rotationRevision, generation == self.generation else {
                    return .invalidated
                }
            }
            if let single, displayPicks[single] == sequence { return nil }
            return sequence == applySequence ? nil : .invalidated
        }
        // The first image (main display) is required; one for another display that fails to load just
        // leaves that display as it is
        var files: [URL?] = []
        for wallpaper in wallpapers {
            files.append(await ensureDownloaded(wallpaper, automatic: reason != .user, anySize: anySize))
            if let outcome = stillWanted() { return outcome }
        }
        guard files.first != nil, files[0] != nil else { return .failed }
        settingDesktop += 1
        defer { settingDesktop -= 1 }
        var shown: [URL?] = []
        for file in files {
            if let file { shown.append(await desktopFile(for: file)) } else { shown.append(nil) }
        }
        if let outcome = stillWanted() { return outcome }
        // Checked right before the desktop changes (the download and the variants take time)
        if let unchanged, !unchanged() { return .invalidated }
        if !dimInDarkMode { shown = files }  // switched off while the variants were being made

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
        let mainFile = shown[0]!
        let (succeeded, error) = Desktop.applyEach({ assignment[$0.key] }, on: desktop)
        // What did change is remembered even if another screen failed
        if !succeeded.isEmpty {
            record(
                assignment.filter { succeeded.contains($0.key) }, target: target, main: first, mainFile: mainFile, screens: screens,
                folderMove: folderMove)
            if folderMove { folderMoves += 1 }
            // A picked image stays for a full rotation interval
            if reason == .user {
                prefs.set(Date.now, .lastRotation)
                if !folderMove, target == .allScreens, generation == self.generation,
                    let main = screens.first, succeeded.contains(main.key)
                {
                    lastSuccessfulPick = sequence
                    if autoChange, let newest = publishedHistory.first { prefs.set(newest.id, .autoAppliedID) }
                }
            }
            updateShownWallpapers()
            cleanUp()
        }
        if let error { report(error, String(localized: "Set wallpaper")) } else { errorMessage = nil }
        log.notice("Applied \(wallpapers.count) image(s) for \(String(describing: reason), privacy: .public)")
        // The main display decides: done once it shows the image, even if another display failed (no
        // endless retries of the daily image for one display that keeps failing)
        return screens.first.map { succeeded.contains($0.key) } == true ? .applied : .failed
    }

    /// Remembers what is where, for new Spaces and displays and to keep the files from being cleaned up.
    private func record(
        _ assignment: [String: URL], target: Target, main: Wallpaper, mainFile: URL, screens: [DesktopScreen], folderMove: Bool
    ) {
        desktopChanges += 1
        let mainKey = screens.first?.key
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
        case .screen:
            if prefs.string(.appliedPath) == nil || (folderMove && mainKey.flatMap { paths[$0] } != nil) {
                prefs.set(mainFile.path, .appliedPath)
            }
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
        do {
            // Something there already is used only if Wallglobe made it, never someone else's file
            let ours = try await writeOwned(dimmed) { try await Dimming.makeAppearancePartial(from: file, for: dimmed) }
            return ours ? dimmed : file
        } catch {
            log.error("Dimming failed: \((error as NSError).code, privacy: .public)")
            return file
        }
    }

    private func resumeApplyWaiters() {
        let waiters = applyWaiters
        applyWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// Returns once no image is being set – `pastDownload`: once none is past its download (one still
    /// downloading may take minutes without a network, and makes its variant only later).
    private func noApplyRunning(pastDownload: Bool = false) async {
        while (pastDownload ? settingDesktop : applying) > 0 { await withCheckedContinuation { applyWaiters.append($0) } }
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
        if ownedFiles.needsRetry { Task { try? await ownedFiles.update { _ in } } }
    }

    /// After switching dimming: swaps Wallglobe's images on the desktop for their (un)dimmed variant.
    private func updateDimming(revision: Int) async {
        if dryRun { return }
        // An image being set right now is set first – with its variant for the new setting, or the switch
        // below swaps it – whether it succeeds or not. One still downloading makes its variant for the new
        // setting itself
        await noApplyRunning(pastDownload: true)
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
        for case let shown? in Desktop.shownWallpapers(on: desktop) where Desktop.isReplaceable(shown, ownFolders: ownFolders) {
            if let path = await counterpart(shown.path) { replacements[shown] = URL(filePath: path) }
        }
        // Old path → its counterpart, for what is remembered as shown
        var counterparts: [String: String] = [:]
        for path in Set(prefs.screenFiles.values).union([prefs.string(.appliedPath)].compactMap { $0 }) {
            if let new = await counterpart(path) { counterparts[path] = new }
        }
        await beforeDimmingBookkeeping?()
        // Switched again while the variants were being made: the newer switch does the job
        guard revision == dimmingRevision else { return }
        // Swapped in what is remembered now: an image set meanwhile (on one display, say) already has the
        // right variant and stays as it is recorded
        if let path = prefs.string(.appliedPath), let new = counterparts[path] { prefs.set(new, .appliedPath) }
        prefs.screenFiles = prefs.screenFiles.mapValues { counterparts[$0] ?? $0 }
        do {
            try Desktop.apply(
                { [desktop] screen in desktop.imageURL(for: screen).flatMap { replacements[$0.standardizedFileURL] } }, on: desktop)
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
            await reapply()
            updateShownWallpapers()
        }
    }

    private func reapply() async {
        if dryRun { return }
        guard autoChange || rotation > 0, sessionActive else { return }
        let screenFiles = prefs.screenFiles, fallback = prefs.string(.appliedPath), sequence = applySequence
        let wanted = Dictionary(
            desktop.screens.compactMap { screen in (screenFiles[screen.key] ?? fallback).map { (screen.key, URL(filePath: $0)) } },
            uniquingKeysWith: { first, _ in first })
        let shown = Dictionary(
            desktop.screens.compactMap { screen in desktop.imageURL(for: screen).map { (screen.key, $0) } },
            uniquingKeysWith: { first, _ in first })
        // The file checks off the main thread: the folder or a picture shown may be on a network drive
        let (managed, replaceable) = await ImageFileChecks.reapplyChecks(
            wanted: Set(wanted.values), shown: Set(shown.values), folders: [folder, defaultFolder], ownFolders: ownFolders)
        // Meanwhile an image may have been set, or the screens changed: that newer state wins
        guard !Task.isCancelled, autoChange || rotation > 0, sessionActive, sequence == applySequence,
            prefs.screenFiles == screenFiles, prefs.string(.appliedPath) == fallback
        else { return }
        // Only Wallglobe's own images in its folders – the stored paths could have been edited – and only on
        // a screen that still shows the picture checked here for it
        try? Desktop.apply(
            { [desktop] screen in
                guard let current = desktop.imageURL(for: screen), current == shown[screen.key], replaceable.contains(current) else {
                    return nil
                }
                return wanted[screen.key].flatMap { managed.contains($0) ? $0 : nil }
            }, on: desktop)
    }

    /// One of Wallglobe's images (or dimmed variants) in its current or default folder, as a regular file.
    private func isManaged(_ url: URL) -> Bool { ImageFileChecks.isManaged(url, folders: [folder, defaultFolder]) }

    private var ownFolders: [URL] {
        [folder, defaultFolder] + prefs.strings(.appliedFiles).map { URL(filePath: $0).deletingLastPathComponent() }
    }

    // MARK: Files

    /// Where a downloaded image may be. `uhd: false`: an HD copy is good enough (offline features), and UHD
    /// satisfies an HD request, not the other way round.
    private func cachedFileCandidates(for wallpaper: Wallpaper, uhd: Bool) -> [URL] {
        if !uhd { return wallpaper.fileNames.reversed().map { folder.appending(path: $0) } }
        let regular = folder.appending(path: wallpaper.fileName(uhd: true))
        guard wallpaper.hasSizes else { return [regular] }
        let upgrade = folder.appending(path: wallpaper.fileName(uhd: true, upgrade: true))
        return ownedFiles.files[Self.ownedKey(upgrade)] == nil ? [regular] : [upgrade, regular]
    }

    private func fallbackFiles(for wallpaper: Wallpaper) -> [URL] {
        guard !Self.isSameFolder(folder, defaultFolder), isFavorite(wallpaper) else { return [] }
        return wallpaper.fileNames.map { defaultFolder.appending(path: $0) }
    }

    /// The downloaded image – only a complete regular file, never a link or folder someone put there under
    /// that name – checked off the main thread (the folder may be on a network drive).
    private func cachedFileInBackground(for wallpaper: Wallpaper, uhd: Bool) async -> URL? {
        let candidates = cachedFileCandidates(for: wallpaper, uhd: uhd) + fallbackFiles(for: wallpaper)
        return await ImageFileChecks.firstCachedImage(candidates, owned: ownedFiles.files)
    }

    /// `fileStates` with the files reserved meanwhile (see `reserve`). A folder changed meanwhile: `stale`.
    private func reservedFileStates(_ urls: [URL], beforeCheck: (@Sendable () async -> Void)? = nil) async -> [ImageFileChecks.FileState] {
        let revision = folderRevision
        let keys = await reserve(urls)
        defer { release(keys) }
        guard revision == folderRevision else { return urls.map { _ in .stale } }
        if let beforeCheck { await beforeCheck() }
        let states = await ImageFileChecks.fileStates(urls, owned: ownedFiles.files)
        return revision == folderRevision ? states : urls.map { _ in .stale }
    }

    /// Reserves files, so the cleanup leaves them alone until `release` (see `checking`): once a deletion
    /// that is running has ended, and with no suspension in between – a deletion can't start before.
    private func reserve(_ urls: [URL]) async -> [String] {
        await waitForDeletion()
        let keys = urls.map(Self.ownedKey)
        for key in keys { checking[key, default: 0] += 1 }
        return keys
    }

    private func release(_ keys: [String]) {
        for key in keys {
            checking[key, default: 1] -= 1
            if checking[key] == 0 { checking[key] = nil }
        }
    }

    /// Keep the reservation through the header check: a legacy HD copy may occupy the UHD slot.
    private func reservedCachedFile(for wallpaper: Wallpaper, uhd: Bool, anySize: Bool = false) async -> (url: URL, upgrade: Bool)? {
        let revision = folderRevision
        let candidates =
            uhd && anySize
            ? wallpaper.fileNames.map { folder.appending(path: $0) }
            : cachedFileCandidates(for: wallpaper, uhd: uhd)
        let keys = await reserve(candidates)
        defer { release(keys) }
        guard revision == folderRevision,
            let file = await ImageFileChecks.firstCachedImage(candidates, owned: ownedFiles.files),
            revision == folderRevision
        else { return nil }
        guard uhd, !anySize, wallpaper.hasSizes, file.lastPathComponent == wallpaper.fileName(uhd: true),
            let identity = ownedFiles.files[Self.ownedKey(file)]
        else { return (file, false) }
        let upgrade = await ImageFileChecks.isSmallerCopy(file, identity: identity)
        return revision == folderRevision ? (file, upgrade) : nil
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
        let generation = generation
        let missing = await ImageFileChecks.missingFiles(
            Dictionary(favorites.map { ($0.id, cachedFileCandidates(for: $0, uhd: false)) }, uniquingKeysWith: { first, _ in first }),
            owned: ownedFiles.files)
        for favorite in favorites where missing.contains(favorite.id) {
            guard generation == self.generation, sessionActive, !Task.isCancelled else { return }
            _ = await ensureDownloaded(favorite, automatic: true, quiet: true)
        }
    }

    /// `forPreview`: stops when the waiting preview is cancelled (the menu closed) and nothing else needs it.
    func ensureDownloaded(
        _ wallpaper: Wallpaper, automatic: Bool = false, anySize: Bool = false, quiet: Bool = false, forPreview: Bool = false
    ) async -> URL? {
        // Checked off the main actor, reserved meanwhile (see `reservedFileStates`)
        let uhd = uhd
        var cached = await reservedCachedFile(for: wallpaper, uhd: uhd, anySize: anySize)
        // Never wait for a whole drive to finish recovering just to open one favorite.
        if cached == nil, !Task.isCancelled, !stopped, !fallbackFiles(for: wallpaper).isEmpty {
            await copyImages(of: [wallpaper], from: defaultFolder)
            cached = await reservedCachedFile(for: wallpaper, uhd: uhd, anySize: anySize)
        }
        if let cached, !cached.upgrade { return cached.url }
        let upgrade = cached?.upgrade == true
        // A cache lookup may have outlived the active session, before a download existed to cancel.
        guard !stopped, !Task.isCancelled, !automatic || sessionActive else { return nil }
        let key = "\(wallpaper.id)-\(uhd)"
        var download: Download
        // A cancelled download that hasn't ended yet is not joined
        if let running = downloads[key], !running.task.isCancelled, automatic || !running.automatic {
            download = running
        } else {
            // A background download may not use Low Data Mode or an expensive network and doesn't wait for
            // one: the user's request replaces it – and takes over whatever else was waiting for it
            let replaced = downloads.removeValue(forKey: key)
            replaced?.task.cancel()
            download = startDownload(wallpaper, key: key, uhd: uhd, upgrade: upgrade, automatic: automatic, quiet: quiet)
            download.pinned = replaced?.pinned == true
            replaced?.handoff.successor = download
        }
        if forPreview { download.previewWaiters += 1 } else { download.pinned = true }
        downloads[key] = download
        while true {
            let token = download.token, task = download.task
            let file: URL?
            if forPreview {
                file = await withTaskCancellationHandler {
                    await task.value
                } onCancel: {
                    Task { @MainActor in self.previewLeft(key, token) }
                }
            } else {
                file = await task.value
            }
            if let file { return file }
            // Replaced by the user's request meanwhile: that one brings the image
            guard !Task.isCancelled, let successor = download.handoff.successor else { break }
            FileTestSeams.followingReplacement?()
            download = successor
        }
        // 4K wanted but not available (offline): an HD copy on disk is better than nothing
        guard !Task.isCancelled else { return nil }
        return await reservedCachedFile(for: wallpaper, uhd: false)?.url
    }

    /// A preview stopped waiting for a download: the last one cancels it, unless something else needs it.
    /// The entry goes first, so nobody joins a download that is being cancelled.
    private func previewLeft(_ key: String, _ token: UUID) {
        guard var download = downloads[key], download.token == token else { return }
        download.previewWaiters -= 1
        if download.previewWaiters <= 0, !download.pinned {
            downloads[key] = nil
            download.task.cancel()
        } else {
            downloads[key] = download
        }
    }

    /// Something at an image's name that isn't a usable image – a file left half-written (e.g. by a drive
    /// pulled while copying), someone else's file, a folder – blocks the image: it is never replaced or
    /// deleted, and the user is told to remove it – on each of their own requests, for background work once
    /// per run.
    private func reportBlocked(_ file: URL, user: Bool) {
        let first = blockedFiles.insert(Self.ownedKey(file)).inserted
        if first { log.error("Something at an image's name blocks it") }
        if user || first {
            errorMessage = String(
                localized:
                    "A damaged or unknown file blocks this image. Delete it to download the image again: \(Desktop.displayPath(file))")
        }
    }

    private func startDownload(_ wallpaper: Wallpaper, key: String, uhd: Bool, upgrade: Bool, automatic: Bool, quiet: Bool) -> Download {
        let generation = generation
        let token = UUID()
        let task = Task<URL?, Never> {
            defer { if downloads[key]?.token == token { downloads[key] = nil } }
            do {
                // Already there (another request published it meanwhile): no network. Not downloaded again
                // and again only to find the name taken.
                let planned = folder.appending(path: wallpaper.fileName(uhd: uhd, upgrade: upgrade))
                // An upgrade has its fallback in the original UHD slot, otherwise in the HD slot.
                let fallback = folder.appending(path: wallpaper.fileName(uhd: upgrade))
                let candidates = uhd && wallpaper.hasSizes ? [planned, fallback] : [planned]
                let before = await reservedFileStates(candidates)
                // Given up meanwhile (sleep, a preview whose menu closed): nothing is reported or written
                guard !Task.isCancelled, !automatic || sessionActive else { return nil }
                switch before[0] {
                case .usable: return planned
                case .blocked:
                    reportBlocked(planned, user: !automatic)
                    return nil
                case .missing, .stale: break  // stale: looked at again once downloaded
                }
                let data: Data, gotUHD: Bool
                let hasHD = before.dropFirst().first == .usable
                do {
                    (data, gotUHD) = try await client.download(wallpaper, uhd: uhd, automatic: automatic, allowHDFallback: !hasHD)
                } catch {
                    if hasHD, !Task.isCancelled, let hd = await reservedCachedFile(for: wallpaper, uhd: false) { return hd.url }
                    throw error
                }
                if upgrade, !gotUHD, let copy = await reservedCachedFile(for: wallpaper, uhd: false) { return copy.url }
                // Written to the current folder – it may change while downloading, or while it is looked at.
                // Someone else's file, folder or link under that name is neither used nor overwritten.
                var file: URL
                var state: ImageFileChecks.FileState
                repeat {
                    file = folder.appending(path: wallpaper.fileName(uhd: gotUHD, upgrade: upgrade))
                    state = await reservedFileStates([file], beforeCheck: FileTestSeams.beforePublicationCheck)[0]
                    if Task.isCancelled { return nil }
                } while state == .stale
                switch state {
                case .usable: return file
                case .blocked:
                    reportBlocked(file, user: !automatic)
                    return nil
                case .missing, .stale: break
                }
                guard try await writeOwned(file, { try await Desktop.writePartial(data, for: file) }) else { return nil }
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
        return Download(token: token, task: task, automatic: automatic, pinned: false)
    }

    /// The key of a file in `ownedFiles` (see `Desktop.canonicalPath`).
    nonisolated private static func ownedKey(_ url: URL) -> String { Desktop.canonicalPath(url) }

    /// Writes a file and records it as Wallglobe's – before it appears under its name, so a crash in
    /// between leaves no file of ours unrecorded: the record is on disk first (see `OwnedFiles.update`); if
    /// it can't be saved, the file doesn't get its name. `make` writes the temporary file (`nil`: something
    /// is at `file` already). Returns whether the file at `file` is Wallglobe's now: written here, or by
    /// another of its writers that finished first. Writes of the same file at once share the first one.
    func writeOwned(_ file: URL, _ make: @escaping () async throws -> (partial: URL, identity: String)?) async throws -> Bool {
        let path = Self.ownedKey(file)
        if let writer = writers[path] { return try await writer.value }
        guard !stopped else { throw CancellationError() }
        let writer = Task { try await publishOwned(file, path: path, make) }
        writers[path] = writer
        defer { if writers[path] == writer { writers[path] = nil } }
        return try await writer.value
    }

    private func publishOwned(_ file: URL, path: String, _ make: () async throws -> (partial: URL, identity: String)?) async throws
        -> Bool
    {
        await waitForDeletion()
        guard let (partial, identity) = try await make() else { return isRecordedOwnFile(file) }
        let previous = ownedFiles.files[path]
        do {
            try await ownedFiles.update { $0[path] = identity }
            // A copy instead of the temporary file itself (exFAT, FAT): recorded once it is complete on disk
            if let copied = try await Desktop.publish(partial, to: file) {
                // The file is already complete. Keep its new identity in memory and retry a failed flush.
                do { try await ownedFiles.update { $0[path] = copied } } catch {
                    log.error("Recording the published copy failed: \((error as NSError).code, privacy: .public)")
                }
            }
            publishedSinceScan.insert(path)
            storageRevision += 1
            return true
        } catch {
            Desktop.unlinkFile(partial)  // gone already if publishing failed
            if ownedFiles.files[path] == identity { try? await ownedFiles.update { $0[path] = previous } }
            // Put there by an earlier writer of Wallglobe's
            if (error as? CocoaError)?.code == .fileWriteFileExists, isRecordedOwnFile(file) { return true }
            throw error
        }
    }

    /// Waits while the cleanup deletes files – a file it is about to delete must not be used or replaced.
    private func waitForDeletion() async {
        while let task = deletion {
            FileTestSeams.waitingForDeletion?()
            _ = await task.value
            if deletion == task { break }
        }
    }

    /// A regular file with our naming scheme that is still the file Wallglobe recorded at that path (as far
    /// as an identity recorded by an earlier version can tell – enough to use the file, never to delete it).
    private func isRecordedOwnFile(_ file: URL) -> Bool {
        guard Desktop.isOwnFileName(file.lastPathComponent), let recorded = ownedFiles.files[Self.ownedKey(file)],
            let ids = Desktop.identities(file)
        else { return false }
        return Desktop.isLegacyIdentity(recorded) ? ids.legacy == recorded : ids.current == recorded
    }

    /// Applies retention only to downloads recorded with their file identity that are no longer
    /// in any history or the favorites and not (possibly) on the desktop.
    /// Never touches other files, folders or links, or a file someone put at the same path later.
    /// Runs in the background, one at a time; a request while one runs repeats it afterwards.
    func cleanUp() {
        guard !stopped else { return }
        if cleanupTask != nil {
            cleanupAgain = true
            return
        }
        cleanupTask = Task {
            repeat {
                cleanupAgain = false
                await runCleanUp()
            } while cleanupAgain
            cleanupTask = nil
        }
    }

    /// `cleanUp`, waiting until it is done.
    func cleanUpAndWait() async {
        cleanUp()
        while let task = cleanupTask { await task.value }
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
        if ownedFiles.isUnreadable {
            await ownedFiles.retryReading(preview: true)
            if !ownedFiles.isUnreadable { storageRevision += 1 }
        }
    }

    /// A read-only estimate. Applying a setting requires a second, matching scan.
    func storagePreview(for policy: Retention) async -> StoragePreview {
        await waitForLibrary()
        let revision = storageRevision
        let owned = ownedFiles.files
        let scan = await ImageFileChecks.scan(owned: owned, historiesIn: library.directory, dataIn: library.directory, preview: true)
        let sizes = scan.sizes.filter { ownedFiles.files[$0.key] == owned[$0.key] }
        let eligible = removableFiles(after: scan, policy: policy, preview: true).filter { sizes[$0.key] != nil }
        return StoragePreview(
            policy: policy, count: sizes.count, bytes: sizes.values.reduce(0, +), candidates: eligible,
            removableBytes: eligible.keys.reduce(Int64(0)) { $0 + (sizes[$1] ?? 0) },
            canEvaluate: revision == storageRevision && scan.protection != nil && !library.hasUnreadableLists && !ownedFiles.isUnreadable
                && !isApplying && deletion == nil
        )
    }

    /// A non-nil result needs another confirmation, even when only the identities changed.
    func confirmRetention(_ preview: StoragePreview) async -> StoragePreview? {
        let current = await storagePreview(for: preview.policy)
        guard !Task.isCancelled, !stopped, current.canEvaluate, current == preview else { return current }
        confirmedRemovals = current.candidates
        if retention == current.policy { cleanUp() } else { retention = current.policy }
        return nil
    }

    private func runCleanUp() async {
        let policy = retention, approved = confirmedRemovals, revision = storageRevision
        confirmedRemovals = nil
        publishedSinceScan.removeAll()
        func currentScan() -> Bool {
            guard !Task.isCancelled, !stopped, policy == retention else { return false }
            guard revision == storageRevision else {
                // A history may already have changed and left memory, or the drive disappeared.
                if confirmedRemovals == nil { confirmedRemovals = approved }
                cleanupAgain = true
                return false
            }
            return true
        }
        // Off the main thread: a file check per recorded file and the stored histories (the folder may
        // be on a network drive)
        let scan = await ImageFileChecks.scan(
            owned: ownedFiles.files, historiesIn: policy == .always ? nil : library.directory, dataIn: library.directory)
        await FileTestSeams.afterCleanupScan?()
        guard currentScan() else { return }
        let removable = removableFiles(after: scan, policy: policy).filter { approved == nil || approved?[$0.key] == $0.value }
        // Off the main actor; the identity is checked once more while deleting, and never recursively.
        // Downloads and writes wait until it is done.
        var removed: Set<String> = []
        if !removable.isEmpty {
            let task = Task {
                await Desktop.removeOwnFiles(removable) { [self] path in
                    guard !stopped, !isApplying, storageRevision == revision, !library.hasUnreadableLists,
                        writers[path] == nil, checking[path] == nil, ownedFiles.files[path] == removable[path]
                    else { return false }
                    let shown = Desktop.shownWallpapers(on: desktop).compactMap { $0?.path(percentEncoded: false) }
                    return !Plan.protectedPaths(shown).contains(Desktop.canonicalPath(URL(filePath: path)))
                }
            }
            deletion = task
            removed = await task.value
            if deletion == task { deletion = nil }
        }
        guard currentScan() else { return }
        await updateOwnedFiles(after: scan, removable: removable, removed: removed)
        if !removed.isEmpty || !scan.gone.isEmpty { storageRevision += 1 }
    }

    /// The recorded files to delete, rechecked after the scan: files may have been written, applied or
    /// recorded meanwhile.
    private func removableFiles(after scan: ImageFileChecks.OwnedFilesScan, policy: Retention, preview: Bool = false) -> [String: String] {
        // Nothing is deleted on an incomplete picture: a history or the favorites that can't be read might
        // name the file, an image being set might be one of them, and the record of what is Wallglobe's may
        // be incomplete. Images that lists only partly read or set aside may name are kept (`protection`)
        guard policy != .always, let protection = scan.protection, !library.hasUnreadableLists, !isApplying, !ownedFiles.isUnreadable
        else { return [:] }
        let keepNames = Set((protection.images + history + favorites).flatMap(\.allFileNames)).union(library.retainedFileNames)
        let shown = Desktop.shownWallpapers(on: desktop).compactMap { $0?.path(percentEncoded: false) }
        let inUse =
            shown + prefs.strings(.appliedFiles) + prefs.screenFiles.values + [prefs.string(.appliedPath)].compactMap { $0 }
        let keepPaths = Plan.protectedPaths(inUse)
        let candidates = ownedFiles.files.filter {
            writers[$0.key] == nil && checking[$0.key] == nil && (preview || !publishedSinceScan.contains($0.key))
        }
        var removable: [String: String] = [:]
        for path in Plan.removableFiles(
            owned: candidates, keepNames: keepNames, keepHashes: protection.hashes, keepPaths: keepPaths, policy: policy,
            identity: { scan.identities[$0.path(percentEncoded: false)] }, isOwnFile: { Desktop.isOwnFileName($0.lastPathComponent) })
        {
            removable[path] = candidates[path]
        }
        return removable
    }

    /// Updates the record of Wallglobe's files after a cleanup.
    private func updateOwnedFiles(after scan: ImageFileChecks.OwnedFilesScan, removable: [String: String], removed: Set<String>) async {
        // Forget entries whose file is gone or was replaced by another file – unless it is being written
        // or got its name while the scan ran (entries in a folder that is unavailable are never "gone")
        try? await ownedFiles.update { owned in
            for (path, identity) in scan.gone where owned[path] == identity && writers[path] == nil && !publishedSinceScan.contains(path) {
                owned[path] = nil
            }
            for (path, upgrade) in scan.upgrades where owned[path] == upgrade.legacy { owned[path] = upgrade.identity }
            for path in removed where owned[path] == removable[path] { owned[path] = nil }
            // Last: an entry forgotten above (its file deleted or gone) isn't moved to its key
            for (path, key) in scan.rekeys where owned[key] == nil && !removed.contains(path) {
                guard let identity = owned[path] else { continue }
                owned[key] = identity
                owned[path] = nil
            }
        }
    }

    /// Looks an image up in the current history, the favorites and the archive.
    func wallpaper(withID id: String) -> Wallpaper? {
        history.first { $0.id == id } ?? favorites.first { $0.id == id } ?? library.archive.first { $0.id == id }
    }

    // MARK: Folder

    private func folderChanged() {
        favoriteRecovery?.cancel()
        // What each screen shows now, if it is a Wallglobe image (resolved while the old folder is still in use)
        let screens = desktop.screens
        let files = Desktop.shownWallpapers(on: desktop)
        let shown = files.map(wallpaper(showing:))
        let oldFolder = folder
        let oldScope = resolveFolder(keepingPrevious: true)
        folderRevision += 1
        let revision = folderRevision, sequence = applySequence, changes = desktopChanges - folderMoves
        folderWork = Task {
            do {
                // The access handed over by `resolveFolder` is never the one of the folder in use (chosen
                // again meanwhile, it has an access of its own), so it always ends here
                defer { oldScope?.stopAccessingSecurityScopedResource() }
                // Images already downloaded move along without the network: the wallpapers on screen and the
                // favorites are copied while the old folder is still accessible
                await copyImages(of: shown.compactMap { $0 } + favorites, from: oldFolder)
            }
            // Another folder or image chosen meanwhile (or set automatically): that choice wins
            // An image being set right now ends first: if it got onto the desktop, it replaced what was shown
            await noApplyRunning()
            guard revision == folderRevision, sequence == applySequence, changes == desktopChanges - folderMoves else { return }
            // Each screen keeps its image. One move at a time; a choice of the user in between ends it.
            // The moves' own changes don't count as a newer choice for a folder change that follows
            // (counted in `apply` itself: a choice recorded while a move waits isn't the move's)
            // A picture set in System Settings meanwhile stays – also one set while a move downloads
            // (and no other folder chosen meanwhile, which moves the images itself)
            @MainActor func stillShown(_ i: Int) -> Bool {
                revision == folderRevision && desktop.imageURL(for: screens[i])?.standardizedFileURL == files[i]
            }
            @MainActor func move(_ wallpaper: Wallpaper, _ target: Target, _ unchanged: @escaping @MainActor () -> Bool) async
                -> ApplyResult
            {
                await apply([wallpaper], target: target, reason: .user, anySize: true, folderMove: true, unchanged: unchanged)
            }
            // The same image everywhere moves in one step – unless a screen got another picture or a display was
            // connected meanwhile (it would get the image, too): then the screens move one by one
            let all: @MainActor () -> Bool = {
                self.desktop.screens.map(\.key) == screens.map(\.key) && screens.indices.allSatisfy(stillShown)
            }
            if let first = shown.first ?? nil, shown.allSatisfy({ $0?.id == first.id }), all() {
                let before = applySequence
                let result = await move(first, .allScreens, all)
                // Stopped by a change on the desktop, not by a newer choice: one by one
                guard result == .invalidated, applySequence == before + 1, revision == folderRevision else { return }
            }
            for (i, (screen, wallpaper)) in zip(screens, shown).enumerated() {
                guard let wallpaper, stillShown(i) else { continue }
                let before = applySequence
                _ = await move(wallpaper, .screen(screen.number)) { stillShown(i) }
                guard applySequence == before + 1, revision == folderRevision else { return }
            }
        }
    }

    /// Copies Wallglobe's files of these images (both sizes) from a folder into the current one.
    private func copyImages(of wallpapers: [Wallpaper], from oldFolder: URL) async {
        let folder = folder
        guard oldFolder.standardizedFileURL != folder.standardizedFileURL else { return }
        for name in Set(wallpapers.flatMap(\.fileNames)) {
            guard !Task.isCancelled, !stopped, Self.isSameFolder(folder, self.folder) else { return }
            let source = oldFolder.appending(path: name), target = folder.appending(path: name)
            // Checked and read off the main actor (either folder may be on a network drive), reserved meanwhile
            let keys = await reserve([source, target])
            let data =
                await ImageFileChecks.fileStates([source, target], owned: ownedFiles.files) == [.usable, .missing]
                ? try? await Desktop.read(source) : nil
            release(keys)
            guard !Task.isCancelled, let data, Self.isSameFolder(folder, self.folder) else { continue }
            do {
                _ = try await writeOwned(target) { try await Desktop.writePartial(data, for: target) }
            } catch { log.error("Copying to the new folder failed: \((error as NSError).code, privacy: .public)") }
        }
    }

    /// No dialogs, and a volume that isn't mounted stays unmounted (the folder is tried again on mount).
    private static let bookmarkResolution: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI, .withoutMounting]

    /// Whether a security-scoped folder can be opened; the access is given back right away.
    private static func canAccess(_ url: URL) -> Bool {
        guard url.startAccessingSecurityScopedResource() else { return false }
        defer { url.stopAccessingSecurityScopedResource() }
        return true
    }

    nonisolated static func isSameFolder(_ a: URL?, _ b: URL?) -> Bool {
        guard let a, let b else { return false }
        func path(_ url: URL) -> String {
            let path = url.standardizedFileURL.path(percentEncoded: false)
            return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        }
        return path(a) == path(b)
    }

    private func volumeUnmounted(_ volume: URL?) {
        storageRevision += 1
        guard let volume, let active = scopedFolder else { return }
        let root = Desktop.canonicalPath(volume), path = Desktop.canonicalPath(active)
        guard path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/") else { return }
        favoriteRecovery?.cancel()
        folderRevision += 1
        active.stopAccessingSecurityScopedResource()
        scopedFolder = nil
        folder = defaultFolder
        folderWarning = String(localized: "The chosen folder is not accessible – using ~/Pictures/Wallglobe. Choose it again or reset it.")
    }

    /// The custom folder couldn't be opened earlier: tries again (a volume was mounted, the Mac woke up).
    private func retryFolder() {
        guard folderWarning != nil, hasCustomFolder else { return }
        let previous = folder
        resolveFolder()
        recoverFavorites(from: previous)
    }

    private func recoverFavorites(from previous: URL) {
        guard folderWarning == nil, !Self.isSameFolder(previous, folder), !favorites.isEmpty else { return }
        favoriteRecovery?.cancel()
        let revision = folderRevision
        favoriteRecovery = Task {
            guard revision == folderRevision else { return }
            await copyImages(of: favorites, from: previous)
        }
    }

    /// `keepingPrevious`: the previous folder stays accessible; the caller stops the returned scope, which is
    /// never the access of the folder in use afterwards (that one is kept, not returned, or newly started).
    /// Each successful `startAccessingSecurityScopedResource` is balanced by exactly one stop: the
    /// folder in use resolved again keeps its access instead of starting (and later losing) another.
    @discardableResult
    private func resolveFolder(keepingPrevious: Bool = false) -> URL? {
        let previous = scopedFolder, before = folder
        // Every effective change counts (a chosen folder, reset, recovered or lost again): work that looked
        // at the old folder meanwhile knows (see `reservedFileStates`)
        defer { if !Self.isSameFolder(before, folder) { folderRevision += 1; storageRevision += 1 } }
        scopedFolder = nil
        folder = defaultFolder
        folderWarning = nil
        var keptAccess = false
        if let data = prefs.data(.folderBookmark) {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: data, options: Self.bookmarkResolution, bookmarkDataIsStale: &stale) {
                if let previous, Self.isSameFolder(url, previous) {
                    scopedFolder = previous
                    keptAccess = true
                } else if url.startAccessingSecurityScopedResource() {
                    scopedFolder = url
                }
            }
            if let scopedFolder {
                folder = scopedFolder
                if stale, let fresh = try? scopedFolder.bookmarkData(options: .withSecurityScope) { prefs.set(fresh, .folderBookmark) }
            } else {
                folderWarning = String(
                    localized: "The chosen folder is not accessible – using ~/Pictures/Wallglobe. Choose it again or reset it.")
            }
        }
        // The previous access is no longer needed unless it is still the folder in use
        guard let previous, !keptAccess else { return nil }
        if keepingPrevious { return previous }
        previous.stopAccessingSecurityScopedResource()
        return nil
    }

    /// A save, open or share panel is up or gone: it takes the focus from the gallery panel or window, which
    /// stay open.
    func hold(_ up: Bool) { holdingUI += up ? 1 : -1 }

    @discardableResult
    private func report(_ error: Error, _ context: String) -> String {
        let message = "\(context): \(error.localizedDescription)"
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

extension String {
    fileprivate func trimmingSuffix(_ suffix: String) -> String {
        count > 1 && hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}
