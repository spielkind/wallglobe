import Foundation

/// What Wallglobe remembers about images, as JSON files in the app's container:
/// one history per source and region (the feed as last fetched), the favorites, and the archive –
/// every image seen, so downloaded images keep their title after they've left the feed.
struct Library {
    let directory: URL

    static var defaultDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "Wallglobe", directoryHint: .isDirectory)
    }

    nonisolated static let archiveLimit = 2000

    init(directory: URL = Library.defaultDirectory) { self.directory = directory }

    func history(source: Source, market: String) -> [Wallpaper] { read(historyFile(source, market)) }

    func saveHistory(_ history: [Wallpaper], source: Source, market: String) {
        write(history, to: historyFile(source, market))
    }

    /// Every stored history (all sources and regions) – their images are kept when cleaning up.
    func allHistories() -> [Wallpaper] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { Self.isHistoryFile($0.lastPathComponent) }.flatMap(read)
    }

    var favorites: [Wallpaper] {
        get { read(directory.appending(path: "favorites.json")) }
        nonmutating set { write(newValue, to: directory.appending(path: "favorites.json")) }
    }

    var archive: [Wallpaper] {
        get { read(directory.appending(path: "archive.json")) }
        nonmutating set { write(newValue, to: directory.appending(path: "archive.json")) }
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

    /// Stored lists are validated like feed data – the files could have been edited.
    private func read(_ url: URL) -> [Wallpaper] {
        guard let data = try? Data(contentsOf: url), let items = try? JSONDecoder().decode([Wallpaper].self, from: data) else {
            return []
        }
        return items.filter(\.isValid)
    }

    private func write(_ items: [Wallpaper], to url: URL) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(items).write(to: url, options: .atomic)
        } catch { log.error("Saving \(url.lastPathComponent, privacy: .public) failed: \((error as NSError).code, privacy: .public)") }
    }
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

    /// Images for the given number of displays, picked at random from the pool. Avoids the images on
    /// screen right now and repeats only when the pool is too small.
    static func randomPick(
        from pool: [Wallpaper], count: Int, avoiding current: Set<String>, using generator: inout some RandomNumberGenerator
    ) -> [Wallpaper] {
        guard !pool.isEmpty, count > 0 else { return [] }
        var fresh = pool.filter { !current.contains($0.id) }.shuffled(using: &generator)
        if fresh.isEmpty { fresh = pool.shuffled(using: &generator) }
        return (0..<count).map { fresh[$0 % fresh.count] }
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
