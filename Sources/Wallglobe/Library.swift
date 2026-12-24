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

    /// `tell` posts results on the main queue in write order. Await those reports without blocking it.
    nonisolated static func waitForSaveReports() async {
        await withCheckedContinuation { done in
            io.async { DispatchQueue.main.async { done.resume() } }
        }
    }

    /// The archive is read once and then kept in memory (it is consulted on every random pick and lookup).
    private var archiveCache: [Wallpaper]?
    /// Additions refused before a write could even be queued, including images of a previous feed.
    private var pendingArchive: [Wallpaper] = []
    /// Names of the files whose last read failed although they exist.
    private var unreadable: Set<String> = []
    /// Entries of the favorites and histories this version doesn't accept, per file: kept in it, never shown
    /// (see `StoredList.retained`).
    private var retained: [String: [Wallpaper]] = [:]

    init(directory: URL = Library.defaultDirectory) { self.directory = directory }

    /// The favorites or a history could not be read: what is in memory may be incomplete, so nothing may be
    /// deleted because it seems to be in none of them.
    var hasUnreadableLists: Bool { unreadable.contains { $0 != Self.archiveName } }

    /// The files of favorites this version doesn't accept – kept, like those of any favorite.
    var retainedFileNames: Set<String> { Set(retained.values.joined().flatMap(\.allFileNames)) }

    func history(source: Source, market: String) async -> [Wallpaper] {
        let file = historyFile(source, market)
        let list = await Self.loadInBackground(file)
        guard !Task.isCancelled else { return [] }
        return took(list, from: file.lastPathComponent) ?? []
    }

    func saveHistory(_ history: [Wallpaper], source: Source, market: String) {
        write(history, to: historyFile(source, market))
    }

    /// Every stored history (all sources and regions) – their images are kept when cleaning up.
    /// `nil` if the folder or one of them can't be read.
    @concurrent
    nonisolated func allHistories() async -> [Wallpaper]? {
        Self.io.sync {
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)) } catch {
                return Desktop.isMissing(directory) ? [] : nil
            }
            var all: [Wallpaper] = []
            for name in names.sorted() where Self.isHistoryFile(name) {
                guard !Task.isCancelled, let list = Self.load(directory.appending(path: name)) else { return nil }
                all += list.items
            }
            return all
        }
    }

    /// What the stored lists protect from cleanup.
    struct Protection: Sendable {
        /// Every image of every history and of the favorites – also those this version doesn't accept.
        var images: [Wallpaper] = []
        /// Hashes of image ids (the `-<hash>_` in file names) found in lists that couldn't be read completely
        /// and in their set-aside copies (`.broken-*`): the images they name are kept, too.
        var hashes: Set<String> = []
    }

    /// For the cleanup, off the main thread. `nil` if the folder, one of the lists or one of their set-aside
    /// copies can't be read, or a list had to be set aside right now.
    nonisolated static func protection(in directory: URL, preview: Bool = false) -> Protection? {
        io.sync {
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)) } catch {
                return Desktop.isMissing(directory) ? Protection() : nil
            }
            var protection = Protection()
            for name in names.sorted() {
                let url = directory.appending(path: name)
                if isHistoryFile(name) || name == favoritesName {
                    // Set aside only now: its copy wasn't listed – nothing is deleted this time, the next
                    // cleanup reads the copy
                    guard let list = load(url, preview: preview), !list.setAside else { return nil }
                    protection.images += list.items + list.retained
                    protection.hashes.formUnion(list.protectedHashes)
                } else if isSetAsideList(name) {
                    // A copy that can't be read might name anything: nothing is deleted this time
                    var info = stat()
                    guard lstat(url.path(percentEncoded: false), &info) == 0 else { return nil }
                    guard (info.st_mode & S_IFMT) == S_IFREG else { continue }  // not one of ours
                    // Too large to scan: nothing is deleted while it is there (rather than trusting part of it)
                    guard let data = readBounded(url) else {
                        log.error("\(name, privacy: .public) can't be read or is too large to scan: no cleanup")
                        return nil
                    }
                    protection.hashes.formUnion(protectedHashes(in: data))
                }
            }
            return protection
        }
    }

    /// How much of a set-aside copy is scanned for the images it names (a copy may be a list set aside for
    /// being larger than `maxFileBytes`).
    nonisolated static let maxScanBytes = 4 * maxFileBytes

    /// The whole file, if it is a regular file of at most `limit` bytes; `nil` otherwise. Never reads more.
    nonisolated static func readBounded(_ url: URL, limit: Int = maxScanBytes) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= limit,
            let data = try? handle.read(upToCount: limit + 1) ?? Data(), data.count <= limit
        else { return nil }
        return data
    }

    /// `favorites.json.broken-<time>`, `bing-de-DE.json.broken-<time>`
    nonisolated static func isSetAsideList(_ name: String) -> Bool {
        guard let mark = name.range(of: brokenMark) else { return false }
        let list = String(name[..<mark.lowerBound])
        return list == favoritesName || isHistoryFile(list)
    }

    /// The hashes of all image ids (`"id":"…"`) and of all file names of ours in a list's text, however
    /// damaged it is.
    nonisolated static func protectedHashes(in data: Data) -> Set<String> {
        let text = String(decoding: data, as: UTF8.self)
        var hashes = Set<String>()
        for match in text.matches(of: /"id"\s*:\s*"((?:[^"\\]|\\.)*)"/) {
            let quoted = Data("\"\(match.output.1)\"".utf8)
            if let id = try? JSONDecoder().decode(String.self, from: quoted) { hashes.insert(Wallpaper.shortHash(id)) }
        }
        for match in text.matches(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}_[a-z]+_[A-Za-z0-9]+-([0-9a-f]{8})_(?:uhd|hd)/) {
            hashes.insert(String(match.output.1))
        }
        return hashes
    }

    var favorites: [Wallpaper] {
        get { read(directory.appending(path: Self.favoritesName)) ?? [] }
        set { saveFavorites(newValue) }
    }

    @discardableResult
    func saveFavorites(_ items: [Wallpaper]) -> Bool {
        write(items, to: directory.appending(path: Self.favoritesName))
    }

    /// The favorites file exists but its last read failed: changes can't be saved until it is read again.
    var favoritesUnreadable: Bool { unreadable.contains(Self.favoritesName) }

    /// Tests hold the read after a failed read here.
    var beforeReload: (() async -> Void)?

    /// Reads the favorites again, off the main thread (after a failed read). `nil`: still unreadable.
    func reloadFavorites() async -> [Wallpaper]? {
        await beforeReload?()
        let list = await Self.loadInBackground(directory.appending(path: Self.favoritesName))
        return took(list, from: Self.favoritesName)
    }

    /// A storage retry can recover a temporarily unavailable list, never create a backup or repair it.
    func retryUnreadableLists(_ install: (String, [Wallpaper]) -> Void) async {
        for name in unreadable where name != Self.archiveName {
            let list = await Self.loadInBackground(directory.appending(path: name), preview: true)
            guard !Task.isCancelled, unreadable.contains(name), let list, !list.copyFailed,
                let items = took(list, from: name)
            else { continue }
            install(name, items)
        }
    }

    @concurrent
    nonisolated private static func loadInBackground(_ url: URL, preview: Bool = false) async -> StoredList? {
        io.sync { load(url, preview: preview) }
    }

    var archive: [Wallpaper] {
        get {
            if let archiveCache { return archiveCache }
            guard let archive = read(directory.appending(path: Self.archiveName)) else { return pendingArchive }
            let limited = pendingArchive.isEmpty ? Array(archive.prefix(Self.archiveLimit)) : Self.merged(pendingArchive, into: archive)
            if !unreadable.contains(Self.archiveName) { archiveCache = limited }
            return limited
        }
        set {
            if write(newValue, to: directory.appending(path: Self.archiveName)) {
                archiveCache = newValue
                pendingArchive = []
            } else {
                pendingArchive = Self.merged(newValue, into: pendingArchive)
                archiveCache = nil
            }
        }
    }

    /// The file's last read failed (or couldn't keep its copy of entries this version doesn't accept): it
    /// isn't written until it is read again.
    func isUnreadable(_ name: String) -> Bool { unreadable.contains(name) }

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
        name.wholeMatch(of: /([a-z]+)-[A-Za-z]{2}-[A-Za-z]{2}\.json/).flatMap { Source(rawValue: String($0.output.1)) } != nil
    }

    nonisolated static let archiveName = "archive.json"
    nonisolated static let favoritesName = "favorites.json"
    nonisolated private static let brokenMark = ".broken-"
    /// Set-aside copies kept per file, the newest.
    nonisolated static let brokenCopiesKept = 3

    private func historyFile(_ source: Source, _ market: String) -> URL {
        directory.appending(path: Self.historyName(source, market))
    }

    nonisolated static func historyName(_ source: Source, _ market: String) -> String { "\(source.rawValue)-\(market).json" }

    /// `nil` if the file exists but couldn't be read right now; remembered, so it isn't overwritten.
    private func read(_ url: URL) -> [Wallpaper]? {
        took(Self.io.sync { Self.load(url) }, from: url.lastPathComponent)
    }

    /// Remembers how reading a file went: unreadable (not overwritten), incomplete (for the rest of the
    /// session), the favorites this version doesn't accept.
    private func took(_ list: StoredList?, from name: String) -> [Wallpaper]? {
        guard let list else {
            unreadable.insert(name)
            return nil
        }
        // Entries that couldn't be kept in a copy: not saved this session (like an unreadable file), which
        // the favorites report when changed; a later read may succeed in making the copy
        if list.copyFailed { unreadable.insert(name) } else { unreadable.remove(name) }
        if name != Self.archiveName { retained[name] = list.retained.isEmpty ? nil : list.retained }
        return list.items
    }

    /// A stored list as read.
    nonisolated struct StoredList: Sendable {
        var items: [Wallpaper] = []
        /// Entries that decode but this version doesn't accept (`isValid`, e.g. an image host that is no
        /// longer allowed, a text too long). Their images are kept; favorites keep them in their file (see
        /// `write`).
        var retained: [Wallpaper] = []
        /// Entries couldn't be decoded at all: the hashes of the ids in the file (`protectedHashes`).
        var protectedHashes: Set<String> = []
        /// The file was set aside just now (`.broken-<time>`).
        var setAside = false
        /// It has entries that can't be decoded, and the copy that keeps them couldn't be written: saving
        /// the file would lose them.
        var copyFailed = false
    }

    /// Stored lists are validated like feed data – the files could have been edited. A broken entry is
    /// skipped, not the whole list (the file is kept as it was, `.broken-<time>`); a file that isn't a list
    /// at all is set aside (`.broken-<time>`) instead of being overwritten by the next save. No file: an
    /// empty list. `nil`: the file couldn't be read.
    nonisolated private static func load(_ url: URL, preview: Bool = false) -> StoredList? {
        var info = stat()
        guard stat(url.path(percentEncoded: false), &info) == 0 else { return errno == ENOENT ? StoredList() : nil }
        if info.st_size <= maxFileBytes {
            guard let data = try? Data(contentsOf: url) else { return nil }
            if let entries = try? JSONDecoder().decode([Lossy<Wallpaper>].self, from: data) {
                let decoded = entries.compactMap(\.value)
                var list = StoredList(items: decoded.filter(\.isValid), retained: decoded.filter { !$0.isValid })
                if decoded.count < entries.count {
                    list.protectedHashes = protectedHashes(in: data)
                    list.copyFailed = !keepCopy(url, data, readOnly: preview)
                }
                return list
            }
        }
        // Still there: not overwritten either
        guard !preview else { return nil }
        return setAside(url) ? StoredList(setAside: true) : nil
    }

    /// Read, but not what it should be (or far too large): kept for inspection under a unique name.
    nonisolated static func setAside(_ url: URL) -> Bool {
        log.error("Unusable \(url.lastPathComponent, privacy: .public), set aside")
        let copy = brokenURL(for: url)
        guard (try? FileManager.default.moveItem(at: url, to: copy)) != nil else { return false }
        pruneBrokenCopies(of: url, keeping: copy)
        return !Desktop.isMissing(copy)
    }

    /// A list with entries that can't be decoded: a copy of the file as it is (unless there is one
    /// already), since the next save leaves them out. Their images stay protected by it. `false`: no copy –
    /// the file must not be saved (see `took`).
    nonisolated private static func keepCopy(_ url: URL, _ data: Data, readOnly: Bool) -> Bool {
        let folder = url.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        let copies = names.filter { $0.hasPrefix(url.lastPathComponent + brokenMark) }
        // Only copies of the same size are read, and none larger than the list itself
        let same = copies.contains { name in
            let copy = folder.appending(path: name)
            var info = stat()
            return stat(copy.path(percentEncoded: false), &info) == 0 && info.st_size == data.count
                && readBounded(copy, limit: data.count) == data
        }
        guard !same else { return true }
        guard !readOnly else { return false }
        log.error("Entries of \(url.lastPathComponent, privacy: .public) can't be read, a copy is kept")
        let copy = brokenURL(for: url)
        do { try data.write(to: copy, options: .withoutOverwriting) } catch {
            log.error("Keeping a copy of \(url.lastPathComponent, privacy: .public) failed: \((error as NSError).code, privacy: .public)")
            return false
        }
        pruneBrokenCopies(of: url, keeping: copy)
        return !Desktop.isMissing(copy)
    }

    /// `<name>.broken-<time>-<UUID>`: never the name of another copy.
    nonisolated private static func brokenURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appending(
            path: url.lastPathComponent + brokenMark + "\(Int(Date.now.timeIntervalSince1970))-\(UUID().uuidString)")
    }

    /// Only the newest set-aside copies of a file are kept (`brokenCopiesKept`) – always `keeping`, the one
    /// just made, whatever the clock or the names say; of the others the most recently created.
    nonisolated static func pruneBrokenCopies(of url: URL, keeping new: URL) {
        let folder = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + brokenMark
        let others = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? [])
            .filter { $0.hasPrefix(prefix) && $0 != new.lastPathComponent }
            .map { name -> (name: String, created: timespec) in
                var info = stat()
                _ = lstat(folder.appending(path: name).path(percentEncoded: false), &info)
                return (name, info.st_birthtimespec)
            }
            .sorted { ($0.created.tv_sec, $0.created.tv_nsec, $0.name) > ($1.created.tv_sec, $1.created.tv_nsec, $1.name) }
        for (name, _) in others.dropFirst(brokenCopiesKept - 1) { Desktop.unlinkFile(folder.appending(path: name)) }
    }

    /// Told after each write whether the list could be saved (`false`: disk full, no permission, or refused
    /// because the file couldn't be read – the change is only in memory); with the file's name.
    var onSave: (@MainActor @Sendable (_ name: String, _ saved: Bool) -> Void)?

    /// On the main queue, which keeps the order the writes ended in (separate tasks might not).
    nonisolated private static func tell(_ report: @escaping @MainActor @Sendable (String, Bool) -> Void, _ name: String, _ saved: Bool) {
        DispatchQueue.main.async { MainActor.assumeIsolated { report(name, saved) } }
    }

    /// Encoded here, written in the background (durably, see `DurableFile`). Refused while the file's last
    /// read failed.
    @discardableResult
    private func write(_ items: [Wallpaper], to url: URL) -> Bool {
        let report = onSave, name = url.lastPathComponent
        // Through the writes' queue, so it is told in order with the writes before it
        func refused() -> Bool {
            if let report { Self.io.async { Self.tell(report, name, false) } }
            return false
        }
        guard !unreadable.contains(name) else {
            log.error("Not saving \(name, privacy: .public): it could not be read")
            return refused()
        }
        // Entries this version doesn't accept stay in the file (a later version may again), and so their
        // images are kept
        var items = items
        if let kept = retained[url.lastPathComponent] {
            let ids = Set(items.map(\.id))
            items += kept.filter { !ids.contains($0.id) }
        }
        let data: Data
        do { data = try JSONEncoder().encode(items) } catch {
            log.error("Encoding \(name, privacy: .public) failed")
            return refused()
        }
        // Include retained entries and JSON escaping: never publish a list our own reader would set aside.
        guard data.count <= Self.maxFileBytes else {
            log.error("Not saving \(name, privacy: .public): list exceeds the read limit")
            return refused()
        }
        Self.io.async {
            do {
                try DurableFile.write(data, to: url)
                if let report { Self.tell(report, name, true) }
            } catch {
                log.error("Saving \(name, privacy: .public) failed: \((error as NSError).code, privacy: .public)")
                if let report { Self.tell(report, name, false) }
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
    private(set) var needsRetry = false
    private var revision = 0
    var onSave: (@MainActor (Bool) -> Void)?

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
            if files != stored { try Self.queue.sync { [url, files] in try DurableFile.write(Self.encoded(files), to: url) } }
            prefs.remove(.ownedFiles)
        } catch {
            log.error("Saving \(Self.fileName, privacy: .public) failed: \((error as NSError).code, privacy: .public)")
        }
    }

    func retryReading(preview: Bool) async {
        guard isUnreadable else { return }
        let stored = await withCheckedContinuation { continuation in
            Self.queue.async { [url] in continuation.resume(returning: Self.load(url, preview: preview)) }
        }
        // Only the first of overlapping reads installs its result.
        if isUnreadable, let stored {
            files = stored
            isUnreadable = false
        }
    }

    /// Changes the entries and waits until they are on disk – written in the order of the changes. Throws
    /// if the file can't be read (it is tried again first) or written; a file must then not get its name.
    /// A change that couldn't be written stays in memory and is written with the next one.
    func update(_ change: (inout [String: String]) -> Void) async throws {
        if isUnreadable { await retryReading(preview: false) }
        guard !isUnreadable else { throw CocoaError(.fileReadNoPermission) }
        var changed = files
        change(&changed)
        guard changed != files || needsRetry else { return }
        let data = try Self.encoded(changed)
        files = changed
        revision += 1
        let attempt = revision
        var saved = false
        defer {
            if attempt == revision {
                needsRetry = !saved
                onSave?(saved)
            }
        }
        // Queued right here, on the main actor: the files are written in the order of the changes
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Self.queue.async { [url] in
                do {
                    try DurableFile.write(data, to: url)
                    continuation.resume()
                } catch {
                    log.error("Saving \(Self.fileName, privacy: .public) failed: \((error as NSError).code, privacy: .public)")
                    continuation.resume(throwing: error)
                }
            }
        }
        saved = true
    }

    nonisolated private static func encoded(_ files: [String: String]) throws -> Data {
        let data = try JSONEncoder().encode(files)
        guard data.count <= Library.maxFileBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        return data
    }

    /// No file: empty. `nil`: the file exists but couldn't be read.
    nonisolated private static func load(_ url: URL, preview: Bool = false) -> [String: String]? {
        var info = stat()
        guard stat(url.path(percentEncoded: false), &info) == 0 else { return errno == ENOENT ? [:] : nil }
        if info.st_size <= Library.maxFileBytes {
            guard let data = try? Data(contentsOf: url) else { return nil }
            if let files = try? JSONDecoder().decode([String: String].self, from: data) { return files }
        }
        return !preview && Library.setAside(url) ? [:] : nil
    }

}

/// Decodes an element if it can, `nil` otherwise – one bad entry doesn't spoil a list.
nonisolated struct Lossy<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

/// Decisions without side effects – kept apart so they can be tested.
nonisolated enum Plan {
    /// Bing serves a complete week plus today. Spotlight history spans multiple batches.
    static func historyLimit(_ source: Source) -> Int { source == .spotlight ? 12 : 8 }

    static func mergeHistory(_ fetched: [Wallpaper], into old: [Wallpaper], source: Source, archive: [Wallpaper]) -> [Wallpaper] {
        let limit = historyLimit(source)
        guard source == .spotlight else { return Array(fetched.sorted { $0.day > $1.day }.prefix(limit)) }
        // A returning Spotlight image keeps the day used in its downloaded file name.
        let days = Dictionary(archive.map { ($0.id, $0.day) }, uniquingKeysWith: { first, _ in first })
        let known = Set(old.map(\.id))
        let additions = fetched.filter { !known.contains($0.id) }.map { image in
            guard let day = days[image.id], day != image.day else { return image }
            var returned = image.withDay(day)
            returned.returnedDay = image.day
            return returned
        }
        return Array((additions + old).prefix(limit))
    }

    /// Before 0.8.2, Spotlight images that came again were stored without the day they did. The list is in the order they
    /// came, so that was at least the day of the ones after them.
    static func addingReturnedDays(_ history: [Wallpaper]) -> [Wallpaper] {
        var history = history, latest = ""
        for i in history.indices.reversed() where history[i].source == .spotlight {
            let day = history[i].returnedDay ?? history[i].day
            if day < latest { history[i].returnedDay = latest } else { latest = day }
        }
        return history
    }

    /// A preview of tomorrow's image must not postpone today's check by another day.
    static func nextPublication(in history: [Wallpaper], source: Source, now: Date) -> Date? {
        guard source == .bing else { return nil }
        let starts = history.compactMap(\.published)
        let upcoming = starts.filter { $0 > now && $0.timeIntervalSince(now) <= Bing.maxFutureStart }.min()
        let regular = starts.filter { $0 <= now }.max()?.addingTimeInterval(24 * 60 * 60)
        return [regular, upcoming].compactMap { $0 }.min()
    }

    static func isFeedDue(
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

    /// Keep the JPEG and the light/dark variant of each image, including those on inactive Spaces.
    static func protectedPaths(_ paths: [String]) -> Set<String> {
        var keep = Set<String>()
        for path in paths {
            let url = URL(filePath: path), folder = url.deletingLastPathComponent()
            let name = url.lastPathComponent
            for variant in [name, Desktop.dimmedName(name), Desktop.undimmedName(name)] {
                keep.insert(Desktop.canonicalPath(folder.appending(path: variant)))
            }
        }
        return keep
    }

    /// Files eligible for cleanup: recorded downloads (path → identity) that are still the
    /// same file, not in any history or the favorites, and not (possibly) on a desktop.
    static func removableFiles(
        owned: [String: String], keepNames: Set<String>, keepHashes: Set<String> = [], keepPaths: Set<String>,
        policy: Retention = .current, now: Date = .now,
        identity: (URL) -> String?, isOwnFile: (URL) -> Bool
    ) -> [String] {
        let cutoff = policy.cutoff(at: now)
        return owned.compactMap { path, recorded in
            let url = URL(filePath: path)
            guard !keepPaths.contains(path), !keepPaths.contains(Desktop.canonicalPath(url)), !keepNames.contains(url.lastPathComponent),
                !(Desktop.nameHash(url.lastPathComponent).map(keepHashes.contains) ?? false), isOwnFile(url),
                policy.permits(url.lastPathComponent, before: cutoff), Desktop.allowsDeletion(recorded),
                identity(url) == recorded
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

    /// Every photo once, at the place of its first version; the version is the one with the highest `rank`.
    static func onePerPhoto(_ images: [Wallpaper], rank: (Wallpaper) -> Int) -> [Wallpaper] {
        var photos: [String] = [], best: [String: (image: Wallpaper, rank: Int)] = [:]
        for image in images {
            let rank = rank(image)
            if best[image.photo] == nil { photos.append(image.photo) }
            if best[image.photo].map({ rank > $0.rank }) ?? true { best[image.photo] = (image, rank) }
        }
        return photos.compactMap { best[$0]?.image }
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

/// Written so that it survives a crash or power loss: a temporary file, flushed to the drive, renamed into
/// place, and the folder flushed, too – an atomic write alone may leave an empty file after a power loss.
nonisolated enum DurableFile {
    /// Writes a temporary file, flushes it to the disk itself and renames it over `url`; then flushes the
    /// folder, so the rename is on disk, too.
    /// Removes the temporary files a crash or power loss left behind (`.<name>.json.<UUID>.tmp`, regular files
    /// older than `minimumAge` – younger ones may belong to a write that is running).
    @concurrent
    static func removeLeftovers(in directory: URL, minimumAge: TimeInterval = 10 * 60, now: Date = .now) async {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        for name in names where name.hasPrefix(".") && name.hasSuffix(".tmp") {
            let inner = name.dropFirst().dropLast(".tmp".count)
            guard let dot = inner.lastIndex(of: "."), inner[..<dot].hasSuffix(".json"),
                UUID(uuidString: String(inner[inner.index(after: dot)...])) != nil
            else { continue }
            let path = directory.appending(path: name).path(percentEncoded: false)
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                now.timeIntervalSince(Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))) >= minimumAge
            else { continue }
            unlink(path)
        }
    }

    static func write(_ data: Data, to url: URL) throws {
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
    private static func flush(_ descriptor: Int32) -> Bool {
        fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0
    }
}
