import Foundation

extension WallpaperStore {
    /// A store on its own settings and temporary folders that never changes the desktop or the login
    /// item – for snapshots and runs without an app bundle. Nothing of the real app is read or changed.
    /// Each run has its own settings suite and folder, so runs at the same time don't share them; what
    /// earlier runs left behind (quit with Ctrl-C) is removed after a day – unless that run is still going
    /// (it holds a lock in its folder as long as it runs).
    static func temporary(
        name: String, defaults values: [String: Any] = [:], client: any WallpaperService = WallpaperClient()
    ) -> WallpaperStore {
        let prefix = "wallglobe-\(name)-"
        let dayAgo = Date.now.addingTimeInterval(-24 * 60 * 60)
        let runs = FileManager.default.temporaryDirectory
        removeStaleTemporaryData(prefix: prefix, suffix: "", in: runs, olderThan: dayAgo)
        removeStaleTemporaryData(
            prefix: prefix, suffix: ".plist", in: URL.libraryDirectory.appending(path: "Preferences"), olderThan: dayAgo, runs: runs)
        let run = UUID().uuidString
        let suite = prefix + run
        let defaults = UserDefaults(suiteName: suite)!
        for (key, value) in values { defaults.set(value, forKey: key) }
        let directory = runs.appending(path: prefix + run)
        lockRun(directory)
        return WallpaperStore(
            preferences: Preferences(defaults), library: Library(directory: directory.appending(path: "support")), client: client,
            folder: directory.appending(path: "Pictures", directoryHint: .isDirectory),
            desktop: SystemDesktop(), system: .live, temporaryData: (suite, directory))
    }

    nonisolated static let runLockName = ".lock"

    /// Creates the run's folder and locks it as long as the returned descriptor stays open – here for the
    /// rest of the process.
    @discardableResult
    nonisolated static func lockRun(_ directory: URL) -> Int32? {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lock = open(
            directory.appending(path: runLockName).path(percentEncoded: false), O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { return nil }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            close(lock)
            return nil
        }
        return lock
    }

    /// Whether a running process holds the lock of a run's folder.
    nonisolated static func isRunLocked(_ directory: URL) -> Bool {
        let lock = open(directory.appending(path: runLockName).path(percentEncoded: false), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard lock >= 0 else { return false }  // no lock: a run of an older version, or none
        defer { close(lock) }
        return flock(lock, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }

    /// Removes `<prefix><UUID><suffix>` entries (not links) last changed before `date` – not those of a run
    /// that is still going (its folder `<prefix><UUID>` in `runs` is locked, see `lockRun`).
    nonisolated static func removeStaleTemporaryData(
        prefix: String, suffix: String, in folder: URL, olderThan date: Date, runs: URL? = nil
    ) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isSymbolicLinkKey]
        let entries = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? []
        for entry in entries {
            let name = entry.lastPathComponent
            let run = String(name.dropLast(suffix.count))
            guard name.hasPrefix(prefix), name.hasSuffix(suffix), UUID(uuidString: String(run.dropFirst(prefix.count))) != nil,
                let values = try? entry.resourceValues(forKeys: keys), values.isSymbolicLink == false,
                let modified = values.contentModificationDate, modified < date,
                !isRunLocked((runs ?? folder).appending(path: run))
            else { continue }
            try? FileManager.default.removeItem(at: entry)
        }
    }

    /// Deletes the settings and folders of a `temporary` store (nothing for the real one).
}
