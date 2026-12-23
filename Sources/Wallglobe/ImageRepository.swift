import Foundation
import Observation

/// How access to a security-scoped folder is started and stopped (counted in tests).
struct SecurityScope {
    var start: (URL) -> Bool = { $0.startAccessingSecurityScopedResource() }
    var stop: (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }
}

/// The access to a folder the user chose: started once, and stopped once when nothing uses it anymore.
final class FolderAccess {
    private let url: URL
    private let scope: SecurityScope

    init?(_ url: URL, _ scope: SecurityScope) {
        guard scope.start(url) else { return nil }
        self.url = url
        self.scope = scope
    }

    isolated deinit { scope.stop(url) }
}

/// The image folder from one change to the next. Whoever keeps it can still read the folder after a
/// change; whether it is still the one in use is decided by `ImageRepository.isCurrent`.
final class ImageFolder {
    let url: URL
    fileprivate let access: FolderAccess?

    fileprivate init(_ url: URL, access: FolderAccess? = nil) {
        self.url = url
        self.access = access
    }
}

/// A file handed out by `ImageRepository`. While it is kept, cleanup leaves the file alone and its folder
/// stays readable. After a folder change it is outdated and must not be put on the desktop.
final class ImageLease {
    let url: URL
    fileprivate let folder: ImageFolder
    private let path: String
    private let activity: FileActivity

    fileprivate init(_ url: URL, in folder: ImageFolder, activity: FileActivity) {
        self.url = url
        self.folder = folder
        self.activity = activity
        path = Desktop.canonicalPath(url)
        activity.reserve(path)
    }

    isolated deinit { activity.release(path) }
}

/// What the repository needs to know from the store, always read at the moment it matters.
protocol ImageRepositoryHost: AnyObject {
    var history: [Wallpaper] { get }
    var favorites: [Wallpaper] { get }
    var uhd: Bool { get }
    var retention: Retention { get }
    /// Background work is allowed: the Mac is awake and the user's session is active.
    var sessionActive: Bool { get }
    var isApplying: Bool { get }
    /// Changes with the feed; errors of downloads for an earlier one aren't shown.
    var feedGeneration: Int { get }
    /// The files the screens show now.
    var shownPaths: [String] { get }

    func trackDownload(of wallpaper: Wallpaper, using fetch: () async -> ImageLease?) async -> ImageLease?
    func downloadFailed(_ error: Error)
    func imageBlocked(by file: URL)
}

/// Owns the image folder and everything in it: downloads, dimmed variants, the record of Wallglobe's
/// files and their cleanup. Runs on the main actor, so that its checks and the steps they protect can't be
/// interrupted; file access happens off it.
@Observable
final class ImageRepository {
    /// Problems with the image folder; kept until resolved.
    private(set) var folderWarning: String?
    /// Changes whenever the result of a storage scan may have changed.
    private(set) var storageRevision = 0
    /// Replaced on every change, also when the same folder is chosen again.
    private(set) var current: ImageFolder
    var folder: URL { current.url }
    /// A custom folder is configured (even if it is currently unavailable).
    var hasCustomFolder: Bool { prefs.data(.folderBookmark) != nil }

    @ObservationIgnored weak var host: (any ImageRepositoryHost)?
    /// The files Wallglobe wrote – the only ones cleanup may delete.
    @ObservationIgnored let ownedFiles: OwnedFiles
    @ObservationIgnored private let prefs: Preferences
    @ObservationIgnored private let library: Library
    @ObservationIgnored private let client: any WallpaperService
    @ObservationIgnored private let scope: SecurityScope
    /// `~/Pictures/Wallglobe`, unless the user chose another folder.
    @ObservationIgnored private let defaultFolder: ImageFolder

    @ObservationIgnored private let downloads = DownloadPool<ImageLease>()
    @ObservationIgnored private let activity = FileActivity()
    @ObservationIgnored private var stopped = false
    /// Folders used before that may still have images missing in the current one.
    @ObservationIgnored private var sources: [ImageFolder] = []
    @ObservationIgnored private var favoriteRecovery: Task<Void, Never>?
    @ObservationIgnored private var cleanupTask: Task<Void, Never>?
    @ObservationIgnored private var cleanupAgain = false
    @ObservationIgnored private var confirmedRemovals: [String: String]?
    /// Files that block an image (see `reportBlocked`), logged and reported already.
    @ObservationIgnored private var blockedFiles: Set<String> = []

    init(preferences: Preferences, library: Library, client: any WallpaperService, folder: URL, scope: SecurityScope) {
        prefs = preferences
        self.library = library
        self.client = client
        self.scope = scope
        ownedFiles = OwnedFiles(directory: library.directory, migrating: preferences)
        defaultFolder = ImageFolder(folder)
        current = defaultFolder
    }

    // MARK: Lifecycle

    func start() {
        resolveFolder()
        recoverFavorites()
        tidyFolder()
    }

    /// Puts back or removes what an interrupted deletion or download left. Not while files are being deleted there.
    private func tidyFolder() {
        let folder = folder
        Task {
            _ = await activity.withDeletion(of: []) {
                await Desktop.recoverTrash(in: folder)
                await Desktop.removeStalePartials(in: folder)
                return []
            }
        }
    }

    var hasPendingWrites: Bool { activity.hasPendingWrites }

    var isIdle: Bool { activity.isIdle }

    func finishWrites() async { await activity.finishWrites() }

    func stop() {
        stopped = true
        current = ImageFolder(folder, access: current.access)
        favoriteRecovery?.cancel()
        cleanupTask?.cancel()
        activity.close()
        downloads.cancel()
    }

    func cancelAutomaticDownloads() { downloads.cancel(automaticOnly: true) }

    func storageChanged() { storageRevision += 1 }

    // MARK: Folder

    /// The one place that tells whether something looked up earlier still belongs to the folder in use.
    func isCurrent(_ folder: ImageFolder) -> Bool { folder === current }
    func isCurrent(_ lease: ImageLease) -> Bool { isCurrent(lease.folder) }

    /// A bookmark for a folder the user picked – only if the folder is actually usable.
    func bookmark(for url: URL) throws -> Data {
        let bookmark = try url.bookmarkData(options: .withSecurityScope)
        var stale = false
        let resolved = try URL(resolvingBookmarkData: bookmark, options: Self.bookmarkResolution, bookmarkDataIsStale: &stale)
        guard FolderAccess(resolved, scope) != nil else { throw CocoaError(.fileReadNoPermission) }
        return bookmark
    }

    /// Switches to the folder of the bookmark, or to the default one. The previous one stays readable until its
    /// images have been copied (`copyFromEarlierFolders`).
    func useFolder(_ bookmark: Data?) {
        favoriteRecovery?.cancel()
        if let bookmark { prefs.set(bookmark, .folderBookmark) } else { prefs.remove(.folderBookmark) }
        let previous = current
        resolveFolder()
        // Also the same folder chosen again is a change: moving images to an earlier choice stops
        if isCurrent(previous) { current = ImageFolder(folder, access: current.access) }
        addSource(previous)
    }

    /// A change to this folder, or from it back, ended before all images were copied from another chosen one.
    var hasUnfinishedChange: Bool {
        folderWarning == nil && sources.contains { !Self.isSameFolder($0.url, defaultFolder.url) && !Self.isSameFolder($0.url, folder) }
    }

    private func addSource(_ folder: ImageFolder) {
        sources.removeAll { Self.isSameFolder($0.url, folder.url) }
        sources.append(folder)
    }

    /// Copies these images from every folder used before that may still have some of them. A change may have been
    /// interrupted (another folder chosen, the drive pulled or full): the folders are only let go once all the
    /// images are there – if these are `all` that have to move.
    func copyFromEarlierFolders(_ wallpapers: [Wallpaper], all: Bool) async -> [ImageLease] {
        let folder = current, sources = sources
        var copies: [ImageLease] = []
        for source in sources.reversed() { copies += await copyImages(of: wallpapers, from: source) }
        if all, isCurrent(folder), !Task.isCancelled, await missingImages(of: wallpapers).isEmpty, isCurrent(folder) {
            self.sources.removeAll { source in sources.contains { $0 === source } }
        }
        return copies
    }

    /// The custom folder couldn't be opened earlier: tries again (a volume was mounted, the Mac woke up).
    func retryFolder() {
        guard folderWarning != nil, hasCustomFolder else { return }
        let previous = current
        resolveFolder()
        recoverFavorites(from: previous)
        if folderWarning == nil { tidyFolder() }
    }

    func volumeUnmounted(_ volume: URL?) {
        storageChanged()
        guard let volume, current.access != nil else { return }
        let root = Desktop.canonicalPath(volume), path = Desktop.canonicalPath(folder)
        guard path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/") else { return }
        favoriteRecovery?.cancel()
        current = ImageFolder(defaultFolder.url)
        folderWarning = Self.unavailableFolder
    }

    private func resolveFolder() {
        let previous = current
        var access: FolderAccess?
        var url = defaultFolder.url
        folderWarning = nil
        if let data = prefs.data(.folderBookmark) {
            var stale = false
            if let chosen = try? URL(resolvingBookmarkData: data, options: Self.bookmarkResolution, bookmarkDataIsStale: &stale) {
                if previous.access != nil, Self.isSameFolder(chosen, previous.url) {
                    (url, access) = (previous.url, previous.access)
                } else if let opened = FolderAccess(chosen, scope), Self.isOnVolume(of: data, chosen) {
                    (url, access) = (chosen, opened)
                }
            }
            if access == nil {
                folderWarning = Self.unavailableFolder
            } else if stale, let fresh = try? url.bookmarkData(options: .withSecurityScope) {
                prefs.set(fresh, .folderBookmark)
            }
        }
        // Every effective change counts (a chosen folder, reset, recovered or lost again)
        guard !Self.isSameFolder(previous.url, url) || previous.access !== access else { return }
        current = ImageFolder(url, access: access)
        storageChanged()
    }

    private static var unavailableFolder: String {
        String(localized: "The chosen folder is not accessible – using ~/Pictures/Wallglobe. Choose it again or reset it.")
    }

    /// No dialogs, and a volume that isn't mounted stays unmounted (the folder is tried again on mount).
    private static let bookmarkResolution: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI, .withoutMounting]

    nonisolated static func isSameFolder(_ a: URL?, _ b: URL?) -> Bool {
        guard let a, let b else { return false }
        func path(_ url: URL) -> String {
            let path = url.standardizedFileURL.path(percentEncoded: false)
            return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        }
        return path(a) == path(b)
    }

    /// A bookmark also resolves to the same path on another drive of the same name. It remembers the UUID of
    /// its volume; one without a UUID (some network shares) can't be told apart and is accepted.
    static func isOnVolume(of bookmark: Data, _ url: URL) -> Bool {
        guard let chosen = URL.resourceValues(forKeys: [.volumeUUIDStringKey], fromBookmarkData: bookmark)?.volumeUUIDString,
            let found = Desktop.volumeUUID(of: url)
        else { return true }
        return chosen.caseInsensitiveCompare(found) == .orderedSame
    }

    /// Every folder that may hold images Wallglobe set.
    var ownFolders: [URL] {
        [folder, defaultFolder.url] + prefs.strings(.appliedFiles).map { URL(filePath: $0).deletingLastPathComponent() }
    }

    func recoverFavorites() { recoverFavorites(from: defaultFolder) }

    private func recoverFavorites(from previous: ImageFolder) {
        if !Self.isSameFolder(previous.url, folder) { addSource(previous) }
        guard folderWarning == nil, !sources.isEmpty, let favorites = host?.favorites, !favorites.isEmpty else { return }
        favoriteRecovery?.cancel()
        let folder = current
        favoriteRecovery = Task {
            guard isCurrent(folder) else { return }
            _ = await copyFromEarlierFolders(favorites, all: false)
        }
    }

    /// Copies Wallglobe's files of these images (both sizes) from a folder into the current one. The cleanup
    /// leaves the copies alone while the caller keeps what is returned.
    @discardableResult
    func copyImages(of wallpapers: [Wallpaper], from old: ImageFolder) async -> [ImageLease] {
        let folder = current
        guard old.url.standardizedFileURL != folder.url.standardizedFileURL else { return [] }
        var copies: [ImageLease] = []
        defer { withExtendedLifetime((old, folder)) {} }
        for name in Set(wallpapers.flatMap(\.fileNames)) {
            guard !Task.isCancelled, !stopped, Self.isSameFolder(folder.url, self.folder) else { break }
            let source = old.url.appending(path: name), target = folder.url.appending(path: name)
            copies.append(lease(target, in: folder))
            // Checked and read off the main actor (either folder may be on a network drive), reserved meanwhile
            let data = await activity.withReservation([source, target]) {
                await ImageFileChecks.fileStates([source, target], owned: ownedFiles.files) == [.usable, .missing]
                    ? try? await Desktop.read(source) : nil
            }
            guard !Task.isCancelled, let data, Self.isSameFolder(folder.url, self.folder) else { continue }
            do {
                _ = try await writeOwned(target) { try await Desktop.writePartial(data, for: target) }
            } catch { log.error("Copying to the new folder failed: \((error as NSError).code, privacy: .public)") }
        }
        return copies
    }

    // MARK: Images for the desktop

    struct DesktopImage {
        let original: ImageLease
        /// The original or its variant for Dark Mode.
        let shown: ImageLease
    }

    /// Downloads the images (if needed) and makes their variants. If the folder changes meanwhile they are
    /// found again in the new one, so that a choice isn't lost; what is downloaded already comes along (also
    /// offline). One entry per image (`nil`: it couldn't be loaded), all from the folder in use now; or `nil` if
    /// they aren't wanted anymore.
    func prepare(
        _ wallpapers: [Wallpaper], for request: ApplyArbiter.Request, anySize: Bool, dimmed: @MainActor () -> Bool,
        wanted: @MainActor () -> Bool
    ) async -> [DesktopImage?]? {
        var previous: ImageFolder?
        // Kept from the cleanup until the images found in the new folder have leases of their own
        var copies: [ImageLease] = []
        defer { withExtendedLifetime(copies) {} }
        while true {
            let folder = current
            if let previous {
                copies = await copyImages(of: wallpapers, from: previous)
                guard wanted() else { return nil }
            }
            previous = folder
            var originals: [ImageLease?] = []
            for wallpaper in wallpapers {
                originals.append(
                    await request.waitForFile {
                        await self.image(wallpaper, for: request.reason.automatic ? .automatic : .user, anySize: anySize)
                    })
                guard wanted() else { return nil }
            }
            // Nothing to find again in another folder
            if originals.allSatisfy({ $0 == nil }) { return originals.map { _ in nil } }
            var images: [DesktopImage?] = []
            for original in originals {
                guard let original else {
                    images.append(nil)
                    continue
                }
                images.append(DesktopImage(original: original, shown: dimmed() ? await self.dimmed(original) : original))
            }
            guard wanted() else { return nil }
            if isCurrent(folder), images.allSatisfy({ $0.map { isCurrent($0.shown) } ?? true }) { return images }
        }
    }

    /// The file for an image that moves to the folder in use, in the variant for the current dimming. Only
    /// downloaded if that is possible right away: the picture is on the desktop already.
    func imageToMove(_ wallpaper: Wallpaper, quiet: Bool, dimmed: @MainActor () -> Bool) async -> ImageLease? {
        guard let original = await image(wallpaper, for: .automatic, anySize: true, quiet: quiet) else { return nil }
        let variant = dimmed() ? await self.dimmed(original) : original
        return dimmed() ? variant : original
    }

    /// The light/dark variant of an image, or the image itself if it can't be made.
    private func dimmed(_ original: ImageLease) async -> ImageLease {
        let file = original.url
        let target = file.deletingLastPathComponent().appending(path: Desktop.dimmedName(file.lastPathComponent))
        let variant = lease(target, in: original.folder)
        do {
            // Something there already is used only if Wallglobe made it, never someone else's file
            let ours = try await writeOwned(target) { try await Dimming.makeAppearancePartial(from: file, for: target) }
            return ours ? variant : original
        } catch {
            log.error("Dimming failed: \((error as NSError).code, privacy: .public)")
            return original
        }
    }

    /// The (un)dimmed counterpart of one of Wallglobe's images in its current or default folder.
    func counterpart(of url: URL, dimmed: Bool) async -> ImageLease? {
        guard ImageFileChecks.isManaged(url, folders: [folder, defaultFolder.url]) else { return nil }
        let jpeg = url.deletingLastPathComponent().appending(path: Desktop.undimmedName(url.lastPathComponent))
        guard !Desktop.isMissing(jpeg) else { return nil }
        let original = lease(jpeg, in: current)
        return dimmed ? await self.dimmed(original) : original
    }

    /// Which wanted files are Wallglobe's and whose the shown pictures are – for the folder in use
    /// when this returns. Checked off the main thread: a folder or a picture may be on a network drive.
    func reapplyChecks(wanted: Set<URL>, shown: Set<URL>) async -> (managed: Set<URL>, shown: [URL: ShownPicture]) {
        while true {
            let folder = current
            let checks = await ImageFileChecks.reapplyChecks(
                wanted: wanted, shown: shown, folders: [folder.url, defaultFolder.url], ownFolders: ownFolders)
            if isCurrent(folder) { return checks }
        }
    }

    // MARK: Lookups

    /// The names in the folder, from one listing off the main thread instead of a check per image.
    struct Listing {
        let names: Set<String>
        let folder: ImageFolder

        func contains(_ wallpaper: Wallpaper) -> Bool { wallpaper.fileNames.contains(where: names.contains) }
    }

    func listing() async -> Listing {
        let folder = current
        let names = await Desktop.fileNames(in: folder.url)
        await FileTestSeams.afterFolderListing?()
        return Listing(names: names, folder: folder)
    }

    /// Every file an image may have in the folder, also its variants (whether they exist or not).
    func possibleFiles(of wallpaper: Wallpaper) -> Set<URL> {
        Set(wallpaper.allFileNames.map { folder.appending(path: $0).standardizedFileURL })
    }

    /// The full-size file, never just the gallery thumbnail. This does not start a download.
    func cachedSize(of wallpaper: Wallpaper) async -> ImageDimensions? {
        let folder = current
        let candidates = wallpaper.fileNames.map { folder.url.appending(path: $0) } + fallbackFiles(for: wallpaper)
        return await activity.withReservation(candidates) {
            guard isCurrent(folder), !Task.isCancelled else { return nil }
            let size = await ImageFileChecks.cachedSize(candidates, owned: ownedFiles.files)
            return isCurrent(folder) ? size : nil
        }
    }

    /// Any downloaded size, for a preview. Doesn't wait for a cleanup that is deleting files right now.
    func cachedImage(for wallpaper: Wallpaper) async -> ImageLease? {
        let folder = current
        let candidates = cachedFileCandidates(for: wallpaper, uhd: false) + fallbackFiles(for: wallpaper)
        return await ImageFileChecks.firstCachedImage(candidates, owned: ownedFiles.files).map { lease($0, in: folder) }
    }

    func missingImages(of wallpapers: [Wallpaper]) async -> Set<String> {
        await ImageFileChecks.missingFiles(
            Dictionary(wallpapers.map { ($0.id, cachedFileCandidates(for: $0, uhd: false)) }, uniquingKeysWith: { first, _ in first }),
            owned: ownedFiles.files)
    }

    private func lease(_ url: URL, in folder: ImageFolder) -> ImageLease { ImageLease(url, in: folder, activity: activity) }

    /// Where a downloaded image may be. `uhd: false`: an HD copy is good enough (offline features), and UHD
    /// satisfies an HD request, not the other way round.
    private func cachedFileCandidates(for wallpaper: Wallpaper, uhd: Bool) -> [URL] {
        if !uhd { return wallpaper.fileNames.reversed().map { folder.appending(path: $0) } }
        let regular = folder.appending(path: wallpaper.fileName(uhd: true))
        guard wallpaper.hasSizes else { return [regular] }
        let upgrade = folder.appending(path: wallpaper.fileName(uhd: true, upgrade: true))
        return ownedFiles.files[Desktop.canonicalPath(upgrade)] == nil ? [regular] : [upgrade, regular]
    }

    private func fallbackFiles(for wallpaper: Wallpaper) -> [URL] {
        guard !Self.isSameFolder(folder, defaultFolder.url), host?.favorites.contains(where: { $0.id == wallpaper.id }) == true else {
            return []
        }
        return wallpaper.fileNames.map { defaultFolder.url.appending(path: $0) }
    }

    /// A file lookup that outlives a folder change describes the old folder, not the new one.
    private func reservedFileStates(_ urls: [URL], beforeCheck: (@Sendable () async -> Void)? = nil) async -> [ImageFileChecks.FileState] {
        let folder = current
        return await activity.withReservation(urls) {
            guard isCurrent(folder) else { return urls.map { _ in .stale } }
            if let beforeCheck { await beforeCheck() }
            let states = await ImageFileChecks.fileStates(urls, owned: ownedFiles.files)
            return isCurrent(folder) ? states : urls.map { _ in .stale }
        }
    }

    /// The downloaded image – only a complete regular file, never a link or folder someone put there under
    /// that name. Reserved through the header check: a legacy HD copy may occupy the UHD slot (`upgrade`).
    private func reservedImage(for wallpaper: Wallpaper, uhd: Bool, anySize: Bool = false) async -> (file: ImageLease, upgrade: Bool)? {
        let folder = current
        let candidates =
            uhd && anySize
            ? wallpaper.fileNames.map { folder.url.appending(path: $0) }
            : cachedFileCandidates(for: wallpaper, uhd: uhd)
        return await activity.withReservation(candidates) {
            guard isCurrent(folder),
                let file = await ImageFileChecks.firstCachedImage(candidates, owned: ownedFiles.files),
                isCurrent(folder)
            else { return nil }
            guard uhd, !anySize, wallpaper.hasSizes, file.lastPathComponent == wallpaper.fileName(uhd: true),
                let identity = ownedFiles.files[Desktop.canonicalPath(file)]
            else { return (lease(file, in: folder), false) }
            let upgrade = await ImageFileChecks.isSmallerCopy(file, identity: identity)
            return isCurrent(folder) ? (lease(file, in: folder), upgrade) : nil
        }
    }

    // MARK: Downloads

    /// The full-size image, downloaded if it isn't there yet.
    func image(
        _ wallpaper: Wallpaper, for use: DownloadUse = .user, anySize: Bool = false, quiet: Bool = false
    ) async -> ImageLease? {
        guard let host else { return nil }
        let uhd = host.uhd
        var cached = await reservedImage(for: wallpaper, uhd: uhd, anySize: anySize)
        // Never wait for a whole drive to finish recovering just to open one favorite.
        if cached == nil, !Task.isCancelled, !stopped, !fallbackFiles(for: wallpaper).isEmpty {
            await copyImages(of: [wallpaper], from: defaultFolder)
            cached = await reservedImage(for: wallpaper, uhd: uhd, anySize: anySize)
        }
        if let cached, !cached.upgrade { return cached.file }
        let upgrade = cached?.upgrade == true
        cached = nil
        // A cache lookup may have outlived the active session, before a download existed to cancel.
        guard !stopped, !Task.isCancelled, use != .automatic || host.sessionActive else { return nil }
        let generation = host.feedGeneration
        let file = await downloads.file(for: wallpaper.id, uhd: uhd, use: use) {
            await host.trackDownload(of: wallpaper) {
                await self.download(
                    wallpaper, uhd: uhd, upgrade: upgrade, automatic: use == .automatic, quiet: quiet, generation: generation)
            }
        }
        if let file { return file }
        // 4K wanted but not available (offline): an HD copy on disk is better than nothing
        guard !Task.isCancelled else { return nil }
        return await reservedImage(for: wallpaper, uhd: false)?.file
    }

    /// Something at an image's name that isn't a usable image – a file left half-written (e.g. by a drive
    /// pulled while copying), someone else's file, a folder – blocks the image: it is never replaced or
    /// deleted, and the user is told to remove it – on each of their own requests, for background work once
    /// per run.
    private func reportBlocked(_ file: URL, user: Bool) {
        let first = blockedFiles.insert(Desktop.canonicalPath(file)).inserted
        if first { log.error("Something at an image's name blocks it") }
        if user || first { host?.imageBlocked(by: file) }
    }

    private func download(
        _ wallpaper: Wallpaper, uhd: Bool, upgrade: Bool, automatic: Bool, quiet: Bool, generation: Int
    ) async -> ImageLease? {
        func mayContinue() -> Bool { !Task.isCancelled && (!automatic || host?.sessionActive == true) }
        do {
            // Already there (another request published it meanwhile): no network. Not downloaded again
            // and again only to find the name taken.
            let planned = lease(folder.appending(path: wallpaper.fileName(uhd: uhd, upgrade: upgrade)), in: current)
            // An upgrade has its fallback in the original UHD slot, otherwise in the HD slot.
            let fallback = folder.appending(path: wallpaper.fileName(uhd: upgrade))
            let candidates = uhd && wallpaper.hasSizes ? [planned.url, fallback] : [planned.url]
            let before = await reservedFileStates(candidates)
            // Given up meanwhile (sleep, a preview whose menu closed): nothing is reported or written
            guard mayContinue() else { return nil }
            switch before[0] {
            case .usable: return planned
            case .blocked:
                reportBlocked(planned.url, user: !automatic)
                return nil
            case .missing, .stale: break  // stale: looked at again once downloaded
            }
            let data: Data, gotUHD: Bool
            let hasHD = before.dropFirst().first == .usable
            do {
                (data, gotUHD) = try await client.download(wallpaper, uhd: uhd, automatic: automatic, allowHDFallback: !hasHD)
            } catch {
                if hasHD, !Task.isCancelled, let hd = await reservedImage(for: wallpaper, uhd: false) { return hd.file }
                throw error
            }
            if upgrade, !gotUHD, let copy = await reservedImage(for: wallpaper, uhd: false) { return copy.file }
            // Written to the current folder – it may change while downloading, or while it is looked at.
            // Someone else's file, folder or link under that name is neither used nor overwritten.
            var file: ImageLease
            var state: ImageFileChecks.FileState
            repeat {
                file = lease(folder.appending(path: wallpaper.fileName(uhd: gotUHD, upgrade: upgrade)), in: current)
                state = await reservedFileStates([file.url], beforeCheck: FileTestSeams.beforePublicationCheck)[0]
                if Task.isCancelled { return nil }
            } while state == .stale
            switch state {
            case .usable: return file
            case .blocked:
                reportBlocked(file.url, user: !automatic)
                return nil
            case .missing, .stale: break
            }
            guard try await writeOwned(file.url, { [url = file.url] in try await Desktop.writePartial(data, for: url) }) else { return nil }
            log.notice("Downloaded \(wallpaper.source.rawValue, privacy: .public) image (\(data.count) bytes)")
            return file
        } catch {
            // Background work stays quiet when the network is away (wake, Low Data Mode); it tries again later
            if !quiet, !Task.isCancelled, generation == host?.feedGeneration, !(automatic && WallpaperClient.isTransient(error)) {
                host?.downloadFailed(error)
            }
            return nil
        }
    }

    // MARK: Record of Wallglobe's files

    /// Writes a file and records it as Wallglobe's – before it appears under its name, so a crash in
    /// between leaves no file of ours unrecorded: the record is on disk first (see `OwnedFiles.update`); if
    /// it can't be saved, the file doesn't get its name. `make` writes the temporary file (`nil`: something
    /// is at `file` already). Returns whether the file at `file` is Wallglobe's now: written here, or by
    /// another of its writers that finished first. Writes of the same file at once share the first one.
    func writeOwned(_ file: URL, _ make: @escaping () async throws -> (partial: URL, identity: String)?) async throws -> Bool {
        try await activity.write(file) { path in
            try await self.publishOwned(file, path: path, make)
        }
    }

    private func publishOwned(_ file: URL, path: String, _ make: () async throws -> (partial: URL, identity: String)?) async throws
        -> Bool
    {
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
            activity.published(path)
            storageChanged()
            return true
        } catch {
            Desktop.unlinkFile(partial)  // gone already if publishing failed
            if ownedFiles.files[path] == identity { try? await ownedFiles.update { $0[path] = previous } }
            // Put there by an earlier writer of Wallglobe's
            if (error as? CocoaError)?.code == .fileWriteFileExists, isRecordedOwnFile(file) { return true }
            throw error
        }
    }

    /// A regular file with our naming scheme that is still the file Wallglobe recorded at that path (as far
    /// as an identity recorded by an earlier version can tell – enough to use the file, never to delete it).
    private func isRecordedOwnFile(_ file: URL) -> Bool {
        guard Desktop.isOwnFileName(file.lastPathComponent), let recorded = ownedFiles.files[Desktop.canonicalPath(file)],
            let ids = Desktop.identities(file)
        else { return false }
        return Desktop.isLegacyIdentity(recorded) ? ids.legacy == recorded : ids.current == recorded
    }

    /// A copy the user saved is theirs – never clean it up, even if it has one of our names.
    func disown(_ file: URL) async { try? await ownedFiles.update { $0[Desktop.canonicalPath(file)] = nil } }

    func saveRecordAgain() {
        if ownedFiles.needsRetry { Task { try? await ownedFiles.update { _ in } } }
    }

    func readRecordAgain() async {
        guard ownedFiles.isUnreadable else { return }
        await ownedFiles.retryReading(preview: true)
        if !ownedFiles.isUnreadable { storageChanged() }
    }

    // MARK: Cleanup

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

    /// Limits the next cleanup to the files (path → identity) the user confirmed.
    func approveRemovals(_ files: [String: String]) { confirmedRemovals = files }

    /// `cleanUp`, waiting until it is done.
    func cleanUpAndWait() async {
        cleanUp()
        while let task = cleanupTask { await task.value }
    }

    /// A read-only estimate. Applying a setting requires a second, matching scan.
    func storagePreview(for policy: Retention) async -> StoragePreview {
        let revision = storageRevision
        let owned = ownedFiles.files
        let scan = await ImageFileChecks.scan(owned: owned, historiesIn: library.directory, dataIn: library.directory, preview: true)
        let sizes = scan.sizes.filter { ownedFiles.files[$0.key] == owned[$0.key] }
        let eligible = removableFiles(after: scan, policy: policy, preview: true).filter { sizes[$0.key] != nil }
        return StoragePreview(
            policy: policy, count: sizes.count, bytes: sizes.values.reduce(0, +), candidates: eligible,
            removableBytes: eligible.keys.reduce(Int64(0)) { $0 + (sizes[$1] ?? 0) },
            canEvaluate: revision == storageRevision && scan.protection != nil && !library.hasUnreadableLists && !ownedFiles.isUnreadable
                && host?.isApplying == false && !activity.isDeleting
        )
    }

    private func runCleanUp() async {
        guard let policy = host?.retention else { return }
        let approved = confirmedRemovals, revision = storageRevision
        confirmedRemovals = nil
        activity.beginScan()
        func currentScan() -> Bool {
            guard !Task.isCancelled, !stopped, policy == host?.retention else { return false }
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
            removed = await activity.withDeletion(of: Set(removable.keys)) { [self] in
                await Desktop.removeOwnFiles(removable) { [self] path in
                    guard !stopped, let host, !host.isApplying, storageRevision == revision, !library.hasUnreadableLists,
                        activity.canRemove(path), ownedFiles.files[path] == removable[path]
                    else { return false }
                    return !Plan.protectedPaths(host.shownPaths).contains(Desktop.canonicalPath(URL(filePath: path)))
                }
            }
        }
        guard currentScan() else { return }
        await updateOwnedFiles(after: scan, removable: removable, removed: removed)
        if !removed.isEmpty || !scan.gone.isEmpty { storageChanged() }
    }

    /// The recorded files to delete, rechecked after the scan: files may have been written, applied or
    /// recorded meanwhile.
    private func removableFiles(after scan: ImageFileChecks.OwnedFilesScan, policy: Retention, preview: Bool = false) -> [String: String] {
        // Nothing is deleted on an incomplete picture: a history or the favorites that can't be read might
        // name the file, an image being set might be one of them, and the record of what is Wallglobe's may
        // be incomplete. Images that lists only partly read or set aside may name are kept (`protection`)
        guard policy != .always, let host, let protection = scan.protection, !library.hasUnreadableLists, !host.isApplying,
            !ownedFiles.isUnreadable
        else { return [:] }
        let keepNames = Set((protection.images + host.history + host.favorites).flatMap(\.allFileNames)).union(library.retainedFileNames)
        let keepPaths = Plan.protectedPaths(host.shownPaths + prefs.strings(.appliedFiles) + prefs.desktopIntent.files)
        let candidates = ownedFiles.files.filter { activity.canRemove($0.key, preview: preview) }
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
            for (path, identity) in scan.gone where owned[path] == identity && activity.canDropRecord(path) {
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
}
