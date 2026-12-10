import AppKit
import Observation
import ServiceManagement

@Observable
final class WallpaperStore {
    // MARK: Preferences (persisted in UserDefaults)

    var source: Source = Source(rawValue: Pref.string(.source) ?? "") ?? .bing {
        didSet { Pref.set(source.rawValue, .source); feedChanged() }
    }
    var market: String = Pref.string(.market) ?? WallpaperClient.defaultMarket {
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
    var launchAtLogin: Bool {
        get { access(keyPath: \.launchAtLogin); return SMAppService.mainApp.status == .enabled }
        set {
            withMutation(keyPath: \.launchAtLogin) {
                do {
                    if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                    if newValue, SMAppService.mainApp.status == .requiresApproval {
                        errorMessage = "Allow Wallglobe under Login Items in System Settings."
                        SMAppService.openSystemSettingsLoginItems()
                    }
                } catch {
                    report(error, "Launch at login")
                }
            }
        }
    }
    private(set) var folder: URL = Desktop.defaultFolder

    // MARK: State

    private(set) var history: [Wallpaper] = []
    private(set) var index = 0
    /// The image Wallglobe set last (it may have been changed in System Settings since).
    private(set) var appliedID: String? = Pref.string(.appliedID)
    private(set) var errorMessage: String?
    private(set) var previews: [String: NSImage] = [:]
    private(set) var failedPreviews: Set<String> = []
    private var activity = 0
    var busy: Bool { activity > 0 }

    var current: Wallpaper? { history.indices.contains(index) ? history[index] : nil }

    private let client = WallpaperClient()
    /// Bumped when source or region change, so that work for the old feed is dropped.
    private var generation = 0
    /// Bumped for every apply, so that a slow download can't override a newer choice.
    private var applySequence = 0
    private var refreshTask: Task<Void, Never>?
    private var pendingRefresh: (force: Bool, applyNewest: Bool)?
    private var downloads: [String: Task<URL?, Never>] = [:]
    private var scopedFolder: URL?
    private var scheduler: NSBackgroundActivityScheduler?
    private var observers: [NSObjectProtocol] = []

    // MARK: Lifecycle

    func start() {
        applyDockPolicy()
        resolveFolder()
        history = loadHistory()
        if let applied = appliedID, let i = history.firstIndex(where: { $0.id == applied }) { index = i }
        observeSystem()
        scheduleChecks()
        refresh(force: true)
    }

    /// Hourly, energy-efficient check scheduled by the OS. Network is only used when something is due.
    private func scheduleChecks() {
        let s = NSBackgroundActivityScheduler(identifier: "io.github.spielkind.wallglobe.check")
        s.repeats = true
        s.interval = 60 * 60
        s.tolerance = 10 * 60
        s.qualityOfService = .utility
        s.schedule { [weak self] done in
            Task { @MainActor in
                await self?.refreshAndWait()
                done(.finished)
            }
        }
        scheduler = s
    }

    private func observeSystem() {
        let ws = NSWorkspace.shared.notificationCenter
        let refreshNow: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        let reapply: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor in self?.reapply() }
        }
        observers = [
            ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: refreshNow),
            DistributedNotificationCenter.default().addObserver(
                forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main, using: refreshNow),
            ws.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main, using: reapply),
            NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main, using: reapply),
        ]
    }

    // MARK: Refresh

    /// Fetches the feed if due (or forced). With auto-change on, a newly published image is applied once;
    /// `applyNewest` applies the newest image even if it was applied before (after switching feeds).
    func refresh(force: Bool = false, applyNewest: Bool = false) {
        if refreshTask != nil {
            // One refresh at a time; remember the request and run it afterwards
            let pending = pendingRefresh
            pendingRefresh = (force || pending?.force == true, applyNewest || pending?.applyNewest == true)
            return
        }
        let generation = generation
        refreshTask = Task {
            await runRefresh(force: force, applyNewest: applyNewest, generation: generation)
            guard generation == self.generation else { return }
            refreshTask = nil
            if let next = pendingRefresh {
                pendingRefresh = nil
                refresh(force: next.force, applyNewest: next.applyNewest)
            }
        }
    }

    func refreshAndWait(force: Bool = false) async {
        refresh(force: force)
        while let task = refreshTask { await task.value; if refreshTask == task { break } }
    }

    private func runRefresh(force: Bool, applyNewest: Bool, generation: Int) async {
        if !force {
            if let last = Pref.date(.lastCheck), !isDue(since: last) { return }
            // Back off after a failed attempt instead of retrying on every wake and unlock
            if let attempt = Pref.date(.lastAttempt), Date.now.timeIntervalSince(attempt) < 10 * 60 { return }
        }
        Pref.set(Date.now.timeIntervalSince1970, .lastAttempt)
        activity += 1
        defer { activity -= 1 }
        let source = source, market = market
        do {
            let fetched = try await client.fetch(source, market: market)
            guard generation == self.generation, !Task.isCancelled else { return }
            Pref.set(Date.now.timeIntervalSince1970, .lastCheck)
            let selectedID = current?.id
            history = merge(fetched, into: history, source: source)
            saveHistory()
            prunePreviews()
            errorMessage = nil
            log.notice("Fetched \(fetched.count) \(source.rawValue, privacy: .public) images for \(market, privacy: .public)")
            index = selectedID.flatMap { id in history.firstIndex { $0.id == id } } ?? 0
            if autoChange, let newest = history.first, applyNewest || newest.id != Pref.string(.autoAppliedID) {
                if await apply(newest, automatic: true, generation: generation) {
                    Pref.set(newest.id, .autoAppliedID)
                    index = history.firstIndex { $0.id == newest.id } ?? 0
                }
            }
        } catch {
            guard !Task.isCancelled, (error as? URLError)?.code != .cancelled else { return }
            report(error, "Refresh")
        }
    }

    private func isDue(since last: Date) -> Bool {
        switch source {
        // A little under an hour, so a slightly early scheduler run still counts
        case .bing: Date.now.timeIntervalSince(last) > 50 * 60 || !Calendar.current.isDateInToday(last)
        case .spotlight: !Calendar.current.isDateInToday(last)
        }
    }

    private func feedChanged() {
        generation += 1
        refreshTask?.cancel()
        refreshTask = nil
        pendingRefresh = nil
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
        let files = Set(wallpaper.fileNames.map { folder.appending(path: $0) })
        return NSScreen.screens.allSatisfy { NSWorkspace.shared.desktopImageURL(for: $0).map(files.contains) ?? false }
    }

    func saveCopy() async {
        guard let current, let file = await ensureDownloaded(current) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = file.lastPathComponent
        panel.allowedContentTypes = [.jpeg]
        NSApp.activate()
        guard panel.runModal() == .OK, let target = panel.url else { return }
        // Saving onto the cached file itself would destroy it
        guard target.resolvingSymlinksInPath().standardizedFileURL != file.resolvingSymlinksInPath().standardizedFileURL else { return }
        do {
            // Read first, so an existing file is only replaced when the copy is complete
            let data = try Data(contentsOf: file)
            do { try data.write(to: target, options: .atomic) } catch { try data.write(to: target) }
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
        // Only https links are accepted when parsing, so this always opens the browser
        if let url = current?.infoURL { NSWorkspace.shared.open(url) }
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
            Pref.set(bookmark, .folderBookmark)
            folderChanged()
        } catch { report(error, "Choose folder") }
    }

    func resetFolder() {
        Pref.remove(.folderBookmark)
        folderChanged()
    }

    func preview(for wallpaper: Wallpaper) async {
        guard previews[wallpaper.id] == nil else { return }
        failedPreviews.remove(wallpaper.id)
        var file = cachedFile(for: wallpaper, uhd: false)
        var data: Data?
        if file == nil {
            if let thumbnail = wallpaper.thumbnailURL {
                data = try? await client.getImage(thumbnail)
            } else {
                // No thumbnails (Spotlight): the full image is cached, so applying it later needs no second download
                file = await ensureDownloaded(wallpaper)
            }
        }
        guard let image = await Desktop.thumbnail(of: file, data: data) else {
            failedPreviews.insert(wallpaper.id)
            return
        }
        if history.contains(where: { $0.id == wallpaper.id }) {
            previews[wallpaper.id] = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        }
    }

    // MARK: Applying

    /// Downloads (if needed) and sets the image. Skipped when a newer choice or a feed change came in meanwhile.
    @discardableResult
    private func apply(_ wallpaper: Wallpaper, automatic: Bool, generation: Int) async -> Bool {
        applySequence += 1
        let sequence = applySequence
        activity += 1
        defer { activity -= 1 }
        guard let file = await ensureDownloaded(wallpaper) else { return false }
        guard sequence == applySequence, !automatic || (generation == self.generation && autoChange) else { return false }
        do {
            try Desktop.apply(file)
            appliedID = wallpaper.id
            Pref.set(wallpaper.id, .appliedID)
            Pref.set(file.path, .appliedPath)
            errorMessage = nil
            log.notice("Applied \(file.lastPathComponent, privacy: .public)")
            cleanUp()
            return true
        } catch {
            report(error, "Set wallpaper")
            return false
        }
    }

    /// New Spaces and newly connected displays get the current image – but only while Wallglobe manages
    /// the wallpaper, and never over a picture the user chose elsewhere.
    private func reapply() {
        guard autoChange, let path = Pref.string(.appliedPath), FileManager.default.fileExists(atPath: path) else { return }
        try? Desktop.apply(URL(filePath: path), onlyReplacing: Desktop.isReplaceable)
    }

    private func cachedFile(for wallpaper: Wallpaper, uhd: Bool) -> URL? {
        // UHD satisfies an HD request, not the other way round
        let names = uhd ? [wallpaper.fileName(uhd: true)] : wallpaper.fileNames.reversed()
        return names.map { folder.appending(path: $0) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func ensureDownloaded(_ wallpaper: Wallpaper) async -> URL? {
        let uhd = uhd
        if let file = cachedFile(for: wallpaper, uhd: uhd) { return file }
        let key = "\(wallpaper.id)-\(uhd)"
        if let running = downloads[key] { return await running.value }
        let task = Task<URL?, Never> {
            defer { downloads[key] = nil }
            do {
                let (data, gotUHD) = try await client.download(wallpaper, uhd: uhd)
                // The folder may have changed while downloading; write to the current one
                let file = folder.appending(path: wallpaper.fileName(uhd: gotUHD))
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
                var owned = Pref.strings(.ownedFiles)
                owned.append(file.path)
                Pref.set(Array(Set(owned)), .ownedFiles)
                log.notice("Downloaded \(file.lastPathComponent, privacy: .public) (\(data.count) bytes)")
                return file
            } catch {
                if !Task.isCancelled { report(error, "Download") }
                return nil
            }
        }
        downloads[key] = task
        return await task.value
    }

    /// Without archive mode, deletes images Wallglobe downloaded itself (recorded when downloading)
    /// that are in no history any more and not on the desktop. Never touches other files.
    private func cleanUp() {
        var owned = Pref.strings(.ownedFiles).filter { FileManager.default.fileExists(atPath: $0) }
        defer { Pref.set(owned, .ownedFiles) }
        guard !keepArchive else { return }
        let keep = Set(Self.allHistories().flatMap(\.fileNames) + history.flatMap(\.fileNames))
        let applied = Pref.string(.appliedPath)
        owned.removeAll { path in
            let url = URL(filePath: path)
            guard path != applied, !keep.contains(url.lastPathComponent), Desktop.isOwnFile(url) else { return false }
            return (try? FileManager.default.removeItem(at: url)) != nil
        }
    }

    private func prunePreviews() {
        let ids = Set(history.map(\.id))
        previews = previews.filter { ids.contains($0.key) }
        failedPreviews.formIntersection(ids)
    }

    // MARK: Folder

    private func folderChanged() {
        resolveFolder()
        // Keep the current wallpaper working: it now lives in (and is re-applied from) the new folder
        if let applied = appliedID, let wallpaper = history.first(where: { $0.id == applied }) {
            Task { await apply(wallpaper, automatic: false, generation: generation) }
        }
    }

    private func resolveFolder() {
        scopedFolder?.stopAccessingSecurityScopedResource()
        scopedFolder = nil
        folder = Desktop.defaultFolder
        guard let data = Pref.data(.folderBookmark) else { return }
        var stale = false
        if let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &stale),
            url.startAccessingSecurityScopedResource()
        {
            scopedFolder = url
            folder = url
            if stale, let fresh = try? url.bookmarkData(options: .withSecurityScope) { Pref.set(fresh, .folderBookmark) }
        } else {
            errorMessage = "The chosen folder is no longer accessible – using ~/Pictures/Wallglobe. Choose it again in Settings."
        }
    }

    private func applyDockPolicy() {
        NSApp.setActivationPolicy(showDockIcon ? .regular : .accessory)
    }

    private func report(_ error: Error, _ context: String) {
        errorMessage = "\(context): \(error.localizedDescription)"
        log.error("\(context, privacy: .public): \(String(describing: error), privacy: .public)")
    }

    // MARK: History persistence (in the app's container, one file per source and region)

    private static var supportDir: URL {
        URL.applicationSupportDirectory.appending(path: "Wallglobe", directoryHint: .isDirectory)
    }

    private var historyFile: URL { Self.supportDir.appending(path: "\(source.rawValue)-\(market).json") }

    private func loadHistory() -> [Wallpaper] {
        guard let data = try? Data(contentsOf: historyFile) else { return [] }
        return (try? JSONDecoder().decode([Wallpaper].self, from: data)) ?? []
    }

    private static func allHistories() -> [Wallpaper] {
        let files = (try? FileManager.default.contentsOfDirectory(at: supportDir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.flatMap { file in
            (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Wallpaper].self, from: $0) } ?? []
        }
    }

    private func saveHistory() {
        do {
            try FileManager.default.createDirectory(at: Self.supportDir, withIntermediateDirectories: true)
            try JSONEncoder().encode(history).write(to: historyFile, options: .atomic)
        } catch { log.error("Saving history failed: \(String(describing: error), privacy: .public)") }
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
    case appliedID, appliedPath, autoAppliedID, lastCheck, lastAttempt, ownedFiles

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
}
