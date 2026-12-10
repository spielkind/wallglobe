import Foundation

/// Typed access to the app's settings and bookkeeping in UserDefaults. Injectable for tests.
struct Preferences {
    enum Key: String {
        case source, market, uhd, autoChange, keepArchive, showDockIcon, menuBarSymbol, folderBookmark
        case rotation, rotationPool, perDisplay, dimInDarkMode
        case appliedID, appliedPath, appliedFiles, autoAppliedID, lastCheck, lastAttempt, lastRotation, ownedFiles,
            screenFiles
    }

    let defaults: UserDefaults

    init(_ defaults: UserDefaults = .standard) { self.defaults = defaults }

    func string(_ key: Key) -> String? { defaults.string(forKey: key.rawValue) }
    func strings(_ key: Key) -> [String] { defaults.stringArray(forKey: key.rawValue) ?? [] }
    func data(_ key: Key) -> Data? { defaults.data(forKey: key.rawValue) }
    func int(_ key: Key) -> Int? { defaults.object(forKey: key.rawValue) as? Int }
    func date(_ key: Key) -> Date? {
        (defaults.object(forKey: key.rawValue) as? Double).map(Date.init(timeIntervalSince1970:))
    }
    func bool(_ key: Key, default value: Bool) -> Bool { defaults.object(forKey: key.rawValue) as? Bool ?? value }
    func set(_ value: Any, _ key: Key) { defaults.set(value, forKey: key.rawValue) }
    func set(_ date: Date, _ key: Key) { defaults.set(date.timeIntervalSince1970, forKey: key.rawValue) }
    func remove(_ key: Key) { defaults.removeObject(forKey: key.rawValue) }

    func dictionary(_ key: Key) -> [String: String] { defaults.dictionary(forKey: key.rawValue) as? [String: String] ?? [:] }

    /// Downloaded files: path → file identity (see `Desktop.fileIdentity`).
    var ownedFiles: [String: String] {
        get { dictionary(.ownedFiles) }
        nonmutating set { set(newValue, .ownedFiles) }
    }

    /// Per-display wallpapers: display UUID → path. Displays without an entry show `appliedPath`.
    var screenFiles: [String: String] {
        get { dictionary(.screenFiles) }
        nonmutating set { if newValue.isEmpty { remove(.screenFiles) } else { set(newValue, .screenFiles) } }
    }
}
