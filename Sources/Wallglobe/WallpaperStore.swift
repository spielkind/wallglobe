import AppKit
import Observation
import ServiceManagement

@Observable
final class WallpaperStore {
    // MARK: Preferences (persisted in UserDefaults)

    var source: Source = Source(rawValue: Pref.string(.source) ?? "") ?? .bing {
        didSet { Pref.set(source.rawValue, .source); feedChanged() }
    }
    var market: String =
        Pref.string(.market).flatMap { WallpaperClient.markets.contains($0) ? $0 : nil }
        ?? WallpaperClient.defaultMarket
    {
        didSet { Pref.set(market, .market); feedChanged() }
    }
    var uhd: Bool = Pref.bool(.uhd, default: true) {
        didSet { Pref.set(uhd, .uhd) }
    }
    var autoChange: Bool = Pref.bool(.autoChange, default: true) {
        didSet {
            Pref.set(autoChange, .autoChange)
            if autoChange { refresh(force: true, applyNewest: true) }
        }
    }
    var keepArchive: Bool = Pref.bool(.keepArchive, default: true) {
        didSet { Pref.set(keepArchive, .keepArchive); cleanUp() }
    }
    var menuBarSymbol: String =
        Pref.string(.menuBarSymbol).flatMap { s in MenuBarSymbol.all.first { $0.name == s }?.name }
        ?? MenuBarSymbol.all[0].name
    {
        didSet { Pref.set(menuBarSymbol, .menuBarSymbol) }
    }
    var showDockIcon: Bool = Pref.bool(.showDockIcon, default: false) {
        didSet { Pref.set(showDockIcon, .showDockIcon); applyDockPolicy() }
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
                    report(error, "Launch at login")
                }
            }
        }
    }
    private(set) var folder: URL = Desktop.defaultFolder
    /// A custom folder is configured (even if it is currently unavailable).
    var hasCustomFolder: Bool { Pref.data(.folderBookmark) != nil }

    // MARK: State

    private(set) var history: [Wallpaper] = []
    private(set) var index = 0
    /// The image Wallglobe set last (it may have been changed in System Settings since).
    private(set) var appliedID: String? = Pref.string(.appliedID)
    private(set) var errorMessage: String?
    /// Problems with the image folder; kept until resolved, refreshes don't clear it.
    private(set) var folderWarning: String?
    private(set) var previews: [String: NSImage] = [:]
    private(set) var failedPreviews: Set<String> = []
    /// What the screens show right now (refreshed on events, not on every redraw).
    private(set) var shownWallpapers: Set<URL> = []
    /// Bumped when the login item may have changed in System Settings.
    private(set) var loginItemCheck = 0
    private(set) var refreshing = false
    private var applying = 0
    var isApplying: Bool { applying > 0 }
    var busy: Bool { refreshing || applying > 0 }

    var current: Wallpaper? { history.indices.contains(index) ? history[index] : nil }

    #if DEBUG
        /// Snapshot mode: never touch the real desktop.
        var dryRun = false
    #endif

    @ObservationIgnored private let client = WallpaperClient()
    /// No automatic work while the Mac sleeps, the screens sleep or another user is active.
    @ObservationIgnored private var sessionActive = true
    @ObservationIgnored private var reapplyTask: Task<Void, Never>?
    /// Bumped when source or region change, so that work for the old feed is dropped.
    @ObservationIgnored private var generation = 0
    /// Bumped for every apply, so that a slow download can't override a newer choice.
    @ObservationIgnored private var applySequence = 0
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    /// A request that came in while a refresh was running: force/applyNewest add up, it stays automatic
    /// (Low Data Mode, cancelled on sleep) only if all merged requests were.
    @ObservationIgnored private var pendingRefresh: (force: Bool, applyNewest: Bool, automatic: Bool)?
    @ObservationIgnored private var downloads: [String: Task<URL?, Never>] = [:]
    /// Downloads started by background work (cancelled when the Mac goes to sleep).
    @ObservationIgnored private var automaticDownloads: Set<String> = []
    @ObservationIgnored private var scopedFolder: URL?
    @ObservationIgnored private var scheduler: NSBackgroundActivityScheduler?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    // MARK: Lifecycle

    func start() {
        applyDockPolicy()
        resolveFolder()
        history = loadHistory()
        if let applied = appliedID, let i = history.firstIndex(where: { $0.id == applied }) { index = i }
        updateShownWallpapers()
        observeSystem()
        scheduleChecks()
        // Not forced: a restart within the hour doesn't cause another request
        refresh(force: history.isEmpty)
    }

    /// The OS runs this check about once an hour at a time that suits it (coalesced with other work,
    /// never waking the Mac). It only uses the network when something is due, see `isDue`.
    private func scheduleChecks() {
        let s = NSBackgroundActivityScheduler(identifier: "io.github.spielkind.wallglobe.check")
        s.repeats = true
        s.interval = 60 * 60
        s.tolerance = 15 * 60
        s.qualityOfService = .utility
        s.schedule { [weak self] done in
            Task { @MainActor in
                // macOS asks to defer (e.g. on battery under load, or going to sleep): try again later
                guard let self, self.scheduler?.shouldDefer != true else { return done(.deferred) }
                // While the screens sleep there's nothing to do; waking up triggers a check anyway
                guard self.sessionActive else { return done(.finished) }
                await self.refreshAndWait(automatic: true)
                done(.finished)
            }
        }
        scheduler = s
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
            }
        }
    }

    @ObservationIgnored private var automaticRefreshRunning = false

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
        Pref.set(now.timeIntervalSince1970, .lastAttempt)
        refreshing = true
        defer { if generation == self.generation { refreshing = false } }
        let source = source, market = market
        do {
            let fetched = try await client.fetch(source, market: market, automatic: automatic)
            guard generation == self.generation, !Task.isCancelled else { return }
            Pref.set(Date.now.timeIntervalSince1970, .lastCheck)
            let selectedID = current?.id
            let merged = merge(fetched, into: history, source: source)
            if merged != history {
                history = merged
                saveHistory()
            }
            prunePreviews()
            errorMessage = nil
            log.notice("Fetched \(fetched.count) \(source.rawValue, privacy: .public) images for \(market, privacy: .public)")
            index = selectedID.flatMap { id in history.firstIndex { $0.id == id } } ?? 0
            if autoChange, let newest = history.first, applyNewest || newest.id != Pref.string(.autoAppliedID) {
                let outcome = await apply(newest, automatic: true, generation: generation)
                guard generation == self.generation, !Task.isCancelled else { return }
                switch outcome {
                case .applied:
                    Pref.set(newest.id, .autoAppliedID)
                    index = history.firstIndex { $0.id == newest.id } ?? 0
                case .replacedByUserChoice:
                    Pref.set(newest.id, .autoAppliedID)  // the user's pick wins; don't apply this one later
                case .invalidated, .failed:
                    break  // retried with the next due check
                }
            }
            if merged != history || !keepArchive { cleanUp() }
        } catch {
            guard !Task.isCancelled, generation == self.generation, (error as? URLError)?.code != .cancelled else { return }
            // Offline, slow or Low Data Mode during a background check: try again later, no error message
            if automatic, WallpaperClient.isTransient(error) { return }
            report(error, "Refresh")
        }
    }

    /// Bing publishes once a day (at midnight in the market). After that moment Wallglobe checks once and,
    /// if the image isn't there yet, every 30 minutes until it is – about one or two requests a day.
    /// Spotlight has no schedule; it is checked once a day.
    private func isDue(now: Date) -> Bool {
        if let attempt = Pref.date(.lastAttempt), (0..<10 * 60).contains(now.timeIntervalSince(attempt)) { return false }
        // A new image that couldn't be applied yet (download failed or was cancelled by sleep) is retried
        let pendingApply = autoChange && history.first.map { $0.id != Pref.string(.autoAppliedID) } == true
        return pendingApply
            || Self.isDue(source: source, lastCheck: Pref.date(.lastCheck), nextPublication: nextPublication, now: now)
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
        Pref.remove(.lastCheck)
        Pref.remove(.lastAttempt)
        history = loadHistory()
        index = 0
        prunePreviews()
        refresh(force: true, applyNewest: true)
    }

    private func merge(_ fetched: [Wallpaper], into old: [Wallpaper], source: Source) -> [Wallpaper] {
        guard source == .spotlight else { return fetched.sorted { $0.day > $1.day } }
        let known = Set(old.map(\.id))
        return Array((fetched.filter { !known.contains($0.id) } + old).prefix(12))
    }

    // MARK: Actions

    func select(offset: Int) {
        index = min(max(index + offset, 0), max(history.count - 1, 0))
    }

    func applyCurrent() {
        guard let current else { return }
        Task { await apply(current, automatic: false, generation: generation) }
    }

    /// Whether the image is on every screen right now (it may have been changed in System Settings).
    func isOnDesktop(_ wallpaper: Wallpaper) -> Bool {
        let files = Set(wallpaper.fileNames.map { folder.appending(path: $0).standardizedFileURL })
        return !shownWallpapers.isEmpty && shownWallpapers.isSubset(of: files)
    }

    /// Re-reads what the screens show (on opening the menu and after changes). A screen whose wallpaper
    /// can't be read counts as "not ours".
    func updateShownWallpapers() {
        let shown = NSScreen.screens.map { NSWorkspace.shared.desktopImageURL(for: $0)?.standardizedFileURL }
        let value = shown.contains(nil) ? [URL(filePath: "/dev/null")] : Set(shown.compactMap { $0 })
        if value != shownWallpapers { shownWallpapers = value }  // no redraw when nothing changed
    }

    /// Counts how often the menu was opened, so previews released on closing are loaded again.
    private(set) var menuOpenCount = 0

    func menuOpened() {
        menuOpenCount += 1
        loginItemCheck += 1
        updateShownWallpapers()
    }

    /// Called when the menu closes: decoded previews are the app's biggest memory use.
    /// Keeps the current image's preview (re-creating it on every open costs more than its ~1.4 MB).
    func releasePreviews() {
        let keep = current?.id
        previews = previews.filter { $0.key == keep }
    }

    func saveCopy() async {
        guard let current, let file = await ensureDownloaded(current) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(current.day) \(current.title).jpg"
        panel.allowedContentTypes = [.jpeg]
        NSApp.activate()
        guard panel.runModal() == .OK, let target = panel.url else { return }
        guard target.resolvingSymlinksInPath().standardizedFileURL != file.resolvingSymlinksInPath().standardizedFileURL else {
            errorMessage = "The image is already saved at this location."
            return
        }
        do {
            // Only an atomic write: an existing file is replaced by the complete copy or left untouched
            try await Desktop.copy(file, to: target)
            // A copy the user saved is theirs – never clean it up, even if it has one of our names
            var owned = Pref.ownedFileIdentities
            owned[target.standardizedFileURL.path(percentEncoded: false)] = nil
            Pref.setOwnedFiles(owned)
        } catch { report(error, "Save") }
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

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.prompt = "Choose"
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let bookmark = try url.bookmarkData(options: .withSecurityScope)
            // Only switch when the new folder is actually usable
            var stale = false
            let resolved = try URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, bookmarkDataIsStale: &stale)
            guard resolved.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
            resolved.stopAccessingSecurityScopedResource()
            Pref.set(bookmark, .folderBookmark)
            folderChanged()
        } catch { report(error, "Choose folder") }
    }

    func resetFolder() {
        Pref.remove(.folderBookmark)
        folderChanged()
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
                data = try? await client.getImage(thumbnail)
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
        guard let position = history.firstIndex(where: { $0.id == wallpaper.id }) else { return }
        previews[wallpaper.id] = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        // Keep only the current image and its neighbours
        let nearby = Set(history[max(0, position - 1)...min(history.count - 1, position + 1)].map(\.id))
        previews = previews.filter { nearby.contains($0.key) }
    }

    // MARK: Applying

    enum ApplyResult {
        case applied
        /// The user chose another image while this one was loading.
        case replacedByUserChoice
        /// The feed changed or auto-change was switched off meanwhile.
        case invalidated
        case failed
    }

    /// Downloads (if needed) and sets the image. Skipped when a newer choice or a feed change came in meanwhile.
    @discardableResult
    private func apply(_ wallpaper: Wallpaper, automatic: Bool, generation: Int) async -> ApplyResult {
        applySequence += 1
        let sequence = applySequence
        applying += 1
        defer { applying -= 1 }
        #if DEBUG
            if dryRun { return .applied }  // snapshot mode: no download, no desktop change
        #endif
        let file = await ensureDownloaded(wallpaper, automatic: automatic)
        guard !automatic || (generation == self.generation && autoChange) else { return .invalidated }
        guard sequence == applySequence else { return .replacedByUserChoice }
        guard let file else { return .failed }
        do {
            try Desktop.apply(file)
            appliedID = wallpaper.id
            Pref.set(wallpaper.id, .appliedID)
            Pref.set(file.path, .appliedPath)
            // Inactive Spaces may still show earlier images; keep the recent ones from being cleaned up
            Pref.set(Array(([file.path] + Pref.strings(.appliedFiles).filter { $0 != file.path }).prefix(16)), .appliedFiles)
            errorMessage = nil
            updateShownWallpapers()
            log.notice("Applied \(wallpaper.source.rawValue, privacy: .public) image of \(wallpaper.day, privacy: .public)")
            cleanUp()
            return .applied
        } catch {
            report(error, "Set wallpaper")
            return .failed
        }
    }

    /// New Spaces and newly connected displays get the current image – but only while Wallglobe manages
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
        guard autoChange, sessionActive, let path = Pref.string(.appliedPath), FileManager.default.fileExists(atPath: path) else {
            return
        }
        let ownFolders =
            [folder, Desktop.defaultFolder] + Pref.strings(.appliedFiles).map { URL(filePath: $0).deletingLastPathComponent() }
        try? Desktop.apply(URL(filePath: path)) { Desktop.isReplaceable($0, ownFolders: ownFolders) }
    }

    private func cachedFile(for wallpaper: Wallpaper, uhd: Bool) -> URL? {
        // UHD satisfies an HD request, not the other way round
        let names = uhd ? [wallpaper.fileName(uhd: true)] : wallpaper.fileNames.reversed()
        return names.map { folder.appending(path: $0) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func ensureDownloaded(_ wallpaper: Wallpaper, automatic: Bool = false) async -> URL? {
        let uhd = uhd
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
                if FileManager.default.fileExists(atPath: file.path) { return file }
                try await Desktop.write(data, to: file)
                var owned = Pref.ownedFileIdentities
                owned[file.standardizedFileURL.path(percentEncoded: false)] = Desktop.fileIdentity(file)
                Pref.setOwnedFiles(owned)
                log.notice("Downloaded \(wallpaper.source.rawValue, privacy: .public) image (\(data.count) bytes)")
                return file
            } catch {
                if !Task.isCancelled, generation == self.generation { report(error, "Download") }
                return nil
            }
        }
        downloads[key] = task
        return await task.value
    }

    /// Without archive mode, deletes images Wallglobe downloaded itself – recorded with their file identity
    /// when written – that are in no history any more and not (possibly) on the desktop. Never touches
    /// other files, folders or links, or a file someone put at the same path later.
    private func cleanUp() {
        var owned = Pref.ownedFileIdentities
        defer { Pref.setOwnedFiles(owned) }
        for (path, identity) in owned {
            let url = URL(filePath: path)
            let parentExists = FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path(percentEncoded: false))
            // Forget entries whose file is gone or was replaced by another file; keep them while the
            // folder itself is unavailable (unmounted, access lost)
            if parentExists, Desktop.fileIdentity(url) != identity { owned[path] = nil }
        }
        guard !keepArchive else { return }
        let keepNames = Set(Self.allHistories().flatMap(\.fileNames) + history.flatMap(\.fileNames))
        let keepPaths = Set(Desktop.currentWallpapers.map { $0.path(percentEncoded: false) } + Pref.strings(.appliedFiles))
        for (path, identity) in owned {
            let url = URL(filePath: path)
            guard !keepPaths.contains(path), !keepNames.contains(url.lastPathComponent), Desktop.isOwnFile(url),
                Desktop.fileIdentity(url) == identity
            else { continue }
            if (try? FileManager.default.removeItem(at: url)) != nil { owned[path] = nil }
        }
    }

    private func prunePreviews() {
        let ids = Set(history.map(\.id))
        previews = previews.filter { ids.contains($0.key) }
        failedPreviews.formIntersection(ids)
    }

    // MARK: Folder

    private func folderChanged() {
        let applied = appliedID.flatMap { id in history.first { $0.id == id } }
        let wasOnDesktop = applied.map(isOnDesktop) ?? false
        resolveFolder()
        // Move the current wallpaper along – only if it really is still on the desktop
        if let applied, wasOnDesktop {
            Task { await apply(applied, automatic: false, generation: generation) }
        }
    }

    private func resolveFolder() {
        let previous = scopedFolder
        scopedFolder = nil
        folder = Desktop.defaultFolder
        folderWarning = nil
        defer { if previous != scopedFolder { previous?.stopAccessingSecurityScopedResource() } }
        guard let data = Pref.data(.folderBookmark) else { return }
        var stale = false
        if let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &stale),
            url == previous || url.startAccessingSecurityScopedResource()
        {
            scopedFolder = url
            folder = url
            if stale, let fresh = try? url.bookmarkData(options: .withSecurityScope) { Pref.set(fresh, .folderBookmark) }
        } else {
            folderWarning = "The chosen folder is not accessible – using ~/Pictures/Wallglobe. Choose it again or reset it."
        }
    }

    private func applyDockPolicy() {
        NSApp.setActivationPolicy(showDockIcon ? .regular : .accessory)
    }

    private func report(_ error: Error, _ context: String) {
        errorMessage = "\(context): \(error.localizedDescription)"
        let code = (error as NSError).code, domain = (error as NSError).domain
        log.error(
            "\(context, privacy: .public) failed: \(domain, privacy: .public) \(code, privacy: .public) – \(String(describing: error))")
    }

    // MARK: History persistence (in the app's container, one file per source and region)

    private static var supportDir: URL {
        URL.applicationSupportDirectory.appending(path: "Wallglobe", directoryHint: .isDirectory)
    }

    private var historyFile: URL { Self.supportDir.appending(path: "\(source.rawValue)-\(market).json") }

    /// Stored histories are validated like feed data – the file could have been edited.
    private static func decodeHistory(_ url: URL) -> [Wallpaper] {
        guard let data = try? Data(contentsOf: url), let items = try? JSONDecoder().decode([Wallpaper].self, from: data) else {
            return []
        }
        return items.filter(\.isValid)
    }

    private func loadHistory() -> [Wallpaper] { Self.decodeHistory(historyFile) }

    private static func allHistories() -> [Wallpaper] {
        let files = (try? FileManager.default.contentsOfDirectory(at: supportDir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.flatMap(decodeHistory)
    }

    private func saveHistory() {
        do {
            try FileManager.default.createDirectory(at: Self.supportDir, withIntermediateDirectories: true)
            try JSONEncoder().encode(history).write(to: historyFile, options: .atomic)
        } catch { log.error("Saving history failed: \((error as NSError).code, privacy: .public)") }
    }
}

/// SF Symbols offered for the menu bar, in the style of the system's own menu bar items.
struct MenuBarSymbol: Identifiable {
    let name: String
    let label: String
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

// MARK: - UserDefaults helpers

enum Pref: String {
    case source, market, uhd, autoChange, keepArchive, showDockIcon, menuBarSymbol, folderBookmark
    case appliedID, appliedPath, appliedFiles, autoAppliedID, lastCheck, lastAttempt, ownedFiles

    static func string(_ key: Pref) -> String? { UserDefaults.standard.string(forKey: key.rawValue) }
    static func strings(_ key: Pref) -> [String] { UserDefaults.standard.stringArray(forKey: key.rawValue) ?? [] }
    static func data(_ key: Pref) -> Data? { UserDefaults.standard.data(forKey: key.rawValue) }
    static func date(_ key: Pref) -> Date? {
        (UserDefaults.standard.object(forKey: key.rawValue) as? Double).map(Date.init(timeIntervalSince1970:))
    }
    static func bool(_ key: Pref, default value: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key.rawValue) as? Bool ?? value
    }
    static func set(_ value: Any, _ key: Pref) { UserDefaults.standard.set(value, forKey: key.rawValue) }
    static func remove(_ key: Pref) { UserDefaults.standard.removeObject(forKey: key.rawValue) }

    /// Downloaded files: path → file identity (see `Desktop.fileIdentity`).
    static var ownedFileIdentities: [String: String] {
        UserDefaults.standard.dictionary(forKey: Pref.ownedFiles.rawValue) as? [String: String] ?? [:]
    }
    static func setOwnedFiles(_ files: [String: String]) { set(files, .ownedFiles) }
}
