import Foundation

/// What Wallglobe remembers about images, as JSON files in the app's container:
/// one history per source and region (the feed as last fetched), the favorites, and the archive –
/// every image seen, so downloaded images keep their title after they've left the feed.
///
/// A file that exists but can't be read right now (permissions, I/O) is never overwritten: saving it
/// is refused until a later read succeeds, so a passing problem can't turn into lost favorites.
final class Library {
    let directory: URL

    static var defaultDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "Wallglobe", directoryHint: .isDirectory)
    }

    nonisolated static let archiveLimit = 2000
    /// Larger files are not read at all (a full archive is about 1.5 MB).
    nonisolated static let maxFileBytes = 8_000_000

    /// Files are written here, off the main thread and in order; reads wait for pending writes, so they
    /// always see the latest save (also of another `Library` on the same folder).
    nonisolated private static let io = DispatchQueue(label: "io.github.spielkind.wallglobe.library", qos: .utility)

    /// Waits until every write queued so far is on disk – before quitting (queued work isn't waited for
    /// when the process exits) and in tests that look at the files themselves.
    nonisolated static func waitForPendingWrites() { io.sync {} }

    /// The archive is read once and then kept in memory (it is consulted on every random pick and lookup).
    private var archiveCache: [Wallpaper]?
    /// Names of the files whose last read failed although they exist.
    private var unreadable: Set<String> = []

    init(directory: URL = Library.defaultDirectory) { self.directory = directory }

    /// The favorites or a history could not be read: what is in memory may be incomplete, so nothing
    /// may be deleted because it seems to be in none of them.
    var hasUnreadableLists: Bool { unreadable.contains { $0 != Self.archiveName } }

    func history(source: Source, market: String) -> [Wallpaper] { read(historyFile(source, market)) ?? [] }

    func saveHistory(_ history: [Wallpaper], source: Source, market: String) {
        write(history, to: historyFile(source, market))
    }

    /// Every stored history (all sources and regions) – their images are kept when cleaning up.
    /// `nil` if the folder or one of them can't be read.
    func allHistories() -> [Wallpaper]? { Self.readHistories(in: directory) }

    /// `allHistories` for any thread.
    nonisolated static func readHistories(in directory: URL) -> [Wallpaper]? {
        io.sync {
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)) } catch {
                return Desktop.isMissing(directory) ? [] : nil
            }
            var all: [Wallpaper] = []
            for name in names.sorted() where isHistoryFile(name) {
                guard let items = load(directory.appending(path: name)) else { return nil }
                all += items
            }
            return all
        }
    }

    var favorites: [Wallpaper] {
        get { read(directory.appending(path: Self.favoritesName)) ?? [] }
        set { write(newValue, to: directory.appending(path: Self.favoritesName)) }
    }

    /// The favorites file exists but its last read failed: changes can't be saved until it is read again.
    var favoritesUnreadable: Bool { unreadable.contains(Self.favoritesName) }

    /// Tests hold the read after a failed read here.
    var beforeReload: (() async -> Void)?

    /// Reads the favorites again, off the main thread (after a failed read). `nil`: still unreadable.
    func reloadFavorites() async -> [Wallpaper]? {
        await beforeReload?()
        let items = await Self.loadInBackground(directory.appending(path: Self.favoritesName))
        if items == nil {
            unreadable.insert(Self.favoritesName)
        } else {
            unreadable.remove(Self.favoritesName)
        }
        return items
    }

    @concurrent
    nonisolated private static func loadInBackground(_ url: URL) async -> [Wallpaper]? { io.sync { load(url) } }

    var archive: [Wallpaper] {
        get {
            if let archiveCache { return archiveCache }
            guard let archive = read(directory.appending(path: Self.archiveName)) else { return [] }  // try again later
            let limited = Array(archive.prefix(Self.archiveLimit))
            archiveCache = limited
            return limited
        }
        set {
            if write(newValue, to: directory.appending(path: Self.archiveName)) { archiveCache = newValue }
        }
    }

    /// Adds images to the archive (newest day first, one entry per image, limited in size). An image
    /// already archived keeps its entry – Spotlight repeats images on later days, but the downloaded
    /// file is named after the day it was first seen.
    func addToArchive(_ wallpapers: [Wallpaper]) {
        let old = archive
        let merged = Self.merged(wallpapers, into: old)
        if merged != old { archive = merged }
    }

    nonisolated static func merged(_ new: [Wallpaper], into old: [Wallpaper], limit: Int = archiveLimit) -> [Wallpaper] {
        var seen = Set<String>()
        let all = (old + new).filter { seen.insert($0.id).inserted }
        return Array(all.sorted { $0.day > $1.day }.prefix(limit))
    }

    /// `bing-de-DE.json`, `spotlight-en-US.json`
    nonisolated static func isHistoryFile(_ name: String) -> Bool {
        name.wholeMatch(of: /(bing|spotlight)-[A-Za-z]{2}-[A-Za-z]{2}\.json/) != nil
    }

    nonisolated private static let archiveName = "archive.json"
    nonisolated private static let favoritesName = "favorites.json"

    private func historyFile(_ source: Source, _ market: String) -> URL {
        directory.appending(path: "\(source.rawValue)-\(market).json")
    }

    /// `nil` if the file exists but couldn't be read right now; remembered, so it isn't overwritten.
    private func read(_ url: URL) -> [Wallpaper]? {
        let items = Self.io.sync { Self.load(url) }
        if items == nil {
            unreadable.insert(url.lastPathComponent)
        } else {
            unreadable.remove(url.lastPathComponent)
        }
        return items
    }

    /// Stored lists are validated like feed data – the files could have been edited. A broken entry is
    /// skipped, not the whole list; a file that isn't a list at all is set aside (`.broken`) instead of
    /// being overwritten by the next save. No file: an empty list. `nil`: the file couldn't be read.
    nonisolated private static func load(_ url: URL) -> [Wallpaper]? {
        var info = stat()
        guard stat(url.path(percentEncoded: false), &info) == 0 else { return errno == ENOENT ? [] : nil }
        if info.st_size <= maxFileBytes {
            guard let data = try? Data(contentsOf: url) else { return nil }
            if let items = try? JSONDecoder().decode([Lossy<Wallpaper>].self, from: data) {
                return items.compactMap(\.value).filter(\.isValid)
            }
        }
        return setAside(url) ? [] : nil  // still there: not overwritten either
    }

    /// Read, but not what it should be (or far too large): kept for inspection under a unique name.
    nonisolated static func setAside(_ url: URL) -> Bool {
        log.error("Unusable \(url.lastPathComponent, privacy: .public), set aside")
        let stamp = Int(Date.now.timeIntervalSince1970)
        return (try? FileManager.default.moveItem(at: url, to: url.appendingPathExtension("broken-\(stamp)"))) != nil
    }

    /// Encoded here, written in the background. Refused while the file's last read failed.
    @discardableResult
    private func write(_ items: [Wallpaper], to url: URL) -> Bool {
        guard !unreadable.contains(url.lastPathComponent) else {
            log.error("Not saving \(url.lastPathComponent, privacy: .public): it could not be read")
            return false
        }
        let data: Data
        do { data = try JSONEncoder().encode(items) } catch {
            log.error("Encoding \(url.lastPathComponent, privacy: .public) failed")
            return false
        }
        let directory = directory
        Self.io.async {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } catch {
                log.error("Saving \(url.lastPathComponent, privacy: .public) failed: \((error as NSError).code, privacy: .public)")
            }
        }
        return true
    }
}

/// The files Wallglobe wrote (path → identity, see `Desktop.fileIdentity`) – the only files cleanup may
/// delete. Kept as JSON in the app's container and flushed to the disk before a file gets its name (see
/// `WallpaperStore.writeOwned`), on a queue of its own, so reading the library never waits for a flush.
/// A file that exists but can't be read is never overwritten: changes are refused, and nothing is deleted,
/// until it can be read again. One that isn't valid JSON is set aside (`.broken-<time>`).
final class OwnedFiles {
    nonisolated static let fileName = "owned-files.json"
    nonisolated private static let queue = DispatchQueue(label: "io.github.spielkind.wallglobe.owned-files", qos: .utility)

    /// Waits until every change queued so far is on disk (before quitting).
    nonisolated static func waitForPendingWrites() { queue.sync {} }

    let url: URL
    private(set) var files: [String: String] = [:]
    /// The file exists but couldn't be read: what is in memory may be incomplete.
    private(set) var isUnreadable = false

    /// Reads the file. Entries earlier versions kept in UserDefaults are taken over once, then removed there.
    init(directory: URL, migrating prefs: Preferences) {
        url = directory.appending(path: Self.fileName)
        guard let stored = Self.queue.sync(execute: { [url] in Self.load(url) }) else {
            isUnreadable = true
            return
        }
        files = stored
        guard prefs.has(.ownedFiles) else { return }
        files = prefs.dictionary(.ownedFiles).merging(stored) { $1 }
        do {
            if files != stored { try Self.queue.sync { [url, files] in try Self.writeDurably(JSONEncoder().encode(files), to: url) } }
            prefs.remove(.ownedFiles)
        } catch {
            log.error("Saving \(Self.fileName, privacy: .public) failed: \((error as NSError).code, privacy: .public)")
        }
    }

    /// Changes the entries and waits until they are on disk – written in the order of the changes. Throws
    /// if the file can't be read (it is tried again first) or written; a file must then not get its name.
    /// A change that couldn't be written stays in memory and is written with the next one.
    func update(_ change: (inout [String: String]) -> Void) async throws {
        if isUnreadable {
            let stored = await withCheckedContinuation { continuation in
                Self.queue.async { [url] in continuation.resume(returning: Self.load(url)) }
            }
            // Only the first of overlapping reads installs its result; the others change what it installed
            if isUnreadable, let stored {
                files = stored
                isUnreadable = false
            }
            guard !isUnreadable else { throw CocoaError(.fileReadNoPermission) }
        }
        var changed = files
        change(&changed)
        guard changed != files else { return }
        files = changed
        let data = try JSONEncoder().encode(changed)
        // Queued right here, on the main actor: the files are written in the order of the changes
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Self.queue.async { [url] in
                do {
                    try Self.writeDurably(data, to: url)
                    continuation.resume()
                } catch {
                    log.error("Saving \(Self.fileName, privacy: .public) failed: \((error as NSError).code, privacy: .public)")
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// No file: empty. `nil`: the file exists but couldn't be read.
    nonisolated private static func load(_ url: URL) -> [String: String]? {
        var info = stat()
        guard stat(url.path(percentEncoded: false), &info) == 0 else { return errno == ENOENT ? [:] : nil }
        if info.st_size <= Library.maxFileBytes {
            guard let data = try? Data(contentsOf: url) else { return nil }
            if let files = try? JSONDecoder().decode([String: String].self, from: data) { return files }
        }
        return Library.setAside(url) ? [:] : nil
    }

    /// Writes a temporary file, flushes it to the disk itself and renames it over `url`; then flushes the
    /// folder, so the rename is on disk, too.
    nonisolated private static func writeDurably(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appending(path: ".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let file = open(temporary.path(percentEncoded: false), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw CocoaError(.fileWriteUnknown) }
        do {
            defer { close(file) }
            try FileHandle(fileDescriptor: file, closeOnDealloc: false).write(contentsOf: data)
            guard flush(file) else { throw CocoaError(.fileWriteUnknown) }
            guard rename(temporary.path(percentEncoded: false), url.path(percentEncoded: false)) == 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
        } catch {
            _ = unlink(temporary.path(percentEncoded: false))
            throw error
        }
        let folder = open(directory.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(folder) }
        guard flush(folder) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// `fsync` only hands the data to the drive, which may keep it in its cache; `F_FULLFSYNC` asks the drive
    /// to write it, too. Not every file system supports it – then `fsync`.
    nonisolated private static func flush(_ descriptor: Int32) -> Bool {
        fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0
    }
}

/// Decodes an element if it can, `nil` otherwise – one bad entry doesn't spoil a list.
nonisolated private struct Lossy<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

/// Decisions without side effects – kept apart so they can be tested.
nonisolated enum Plan {
    /// Files to delete when the archive is off: recorded downloads (path → identity) that are still the
    /// same file, not in any history or the favorites, and not (possibly) on a desktop.
    static func removableFiles(
        owned: [String: String], keepNames: Set<String>, keepPaths: Set<String>, identity: (URL) -> String?, isOwnFile: (URL) -> Bool
    ) -> [String] {
        owned.compactMap { path, recorded in
            let url = URL(filePath: path)
            guard !keepPaths.contains(path), !keepNames.contains(url.lastPathComponent), isOwnFile(url), identity(url) == recorded
            else { return nil }
            return path
        }
        .sorted()
    }

    /// Images for the given number of displays, picked at random from the pool: images not on screen
    /// first, then the ones on screen (on another display), repeating only when the pool is too small.
    /// `preferring`: among the images not on screen, these come first (e.g. the ones already downloaded).
    static func randomPick(
        from pool: [Wallpaper], count: Int, avoiding current: Set<String>, preferring preferred: Set<String> = [],
        using generator: inout some RandomNumberGenerator
    ) -> [Wallpaper] {
        guard !pool.isEmpty, count > 0 else { return [] }
        var seen = Set<String>()
        let distinct = pool.filter { seen.insert($0.id).inserted }
        let fresh = distinct.filter { !current.contains($0.id) }
        let order =
            fresh.filter { preferred.contains($0.id) }.shuffled(using: &generator)
            + fresh.filter { !preferred.contains($0.id) }.shuffled(using: &generator)
            + distinct.filter { current.contains($0.id) }.shuffled(using: &generator)
        return (0..<count).map { order[$0 % order.count] }
    }

    /// What Random wallpaper picks from: every downloaded image plus every known image of the current
    /// source from the last 30 days (only the one picked is downloaded).
    static func randomPool(downloaded: [Wallpaper], archive: [Wallpaper], source: Source, since day: String) -> [Wallpaper] {
        let known = Set(downloaded.map(\.id))
        return downloaded + archive.filter { $0.source == source && $0.day >= day && !known.contains($0.id) }
    }

    /// The daily image on the main display, the days before on the others.
    static func daily(_ history: [Wallpaper], count: Int) -> [Wallpaper] {
        guard !history.isEmpty else { return [] }
        return (0..<max(count, 1)).map { history[$0 % history.count] }
    }

    /// Rotation runs at most once per interval; the OS scheduler may call up to its tolerance (10 %) early.
    static func isRotationDue(last: Date?, interval: TimeInterval, now: Date) -> Bool {
        guard interval > 0 else { return false }
        guard let last, last <= now else { return true }
        return now.timeIntervalSince(last) >= interval * 0.85
    }
}
