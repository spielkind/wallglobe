import Foundation

/// What Wallglobe remembers about images, as JSON files in the app's container:
/// one history per source and region (the feed as last fetched), the favorites, and the archive –
/// every image seen, so downloaded images keep their title after they've left the feed.
final class Library {
    let directory: URL

    static var defaultDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "Wallglobe", directoryHint: .isDirectory)
    }

    nonisolated static let archiveLimit = 2000
    /// Larger files are not read at all (a full archive is about 1.5 MB).
    nonisolated static let maxFileBytes = 8_000_000

    /// The archive is read once and then kept in memory (it is consulted on every random pick and lookup).
    private var archiveCache: [Wallpaper]?

    init(directory: URL = Library.defaultDirectory) { self.directory = directory }

    func history(source: Source, market: String) -> [Wallpaper] { read(historyFile(source, market)) }

    func saveHistory(_ history: [Wallpaper], source: Source, market: String) {
        write(history, to: historyFile(source, market))
    }

    /// Every stored history (all sources and regions) – their images are kept when cleaning up.
    func allHistories() -> [Wallpaper] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { Self.isHistoryFile($0.lastPathComponent) }.flatMap { read($0) }
    }

    var favorites: [Wallpaper] {
        get { read(directory.appending(path: "favorites.json")) }
        set { write(newValue, to: directory.appending(path: "favorites.json")) }
    }

    var archive: [Wallpaper] {
        get {
            if let archiveCache { return archiveCache }
            guard let archive = readIfPossible(directory.appending(path: "archive.json")) else { return [] }  // try again later
            let limited = Array(archive.prefix(Self.archiveLimit))
            archiveCache = limited
            return limited
        }
        set {
            archiveCache = newValue
            write(newValue, to: directory.appending(path: "archive.json"))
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

    private func historyFile(_ source: Source, _ market: String) -> URL {
        directory.appending(path: "\(source.rawValue)-\(market).json")
    }

    /// Stored lists are validated like feed data – the files could have been edited. A broken entry is
    /// skipped, not the whole list; a file that can't be read at all is set aside (`.broken`) instead
    /// of being overwritten by the next save.
    private func read(_ url: URL) -> [Wallpaper] { readIfPossible(url) ?? [] }

    /// `nil` if the file couldn't be read right now (permissions, I/O) – nothing is moved then.
    private func readIfPossible(_ url: URL) -> [Wallpaper]? {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return [] }  // no file
        guard let data = size <= Self.maxFileBytes ? try? Data(contentsOf: url) : Data() else { return nil }
        guard size <= Self.maxFileBytes, let items = try? JSONDecoder().decode([Lossy<Wallpaper>].self, from: data) else {
            // Read, but not a list of images (or far too large): kept for inspection under a unique name
            log.error("Unusable \(url.lastPathComponent, privacy: .public), set aside")
            let stamp = Int(Date.now.timeIntervalSince1970)
            try? FileManager.default.moveItem(at: url, to: url.appendingPathExtension("broken-\(stamp)"))
            return []
        }
        return items.compactMap(\.value).filter(\.isValid)
    }

    private func write(_ items: [Wallpaper], to url: URL) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(items).write(to: url, options: .atomic)
        } catch { log.error("Saving \(url.lastPathComponent, privacy: .public) failed: \((error as NSError).code, privacy: .public)") }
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
