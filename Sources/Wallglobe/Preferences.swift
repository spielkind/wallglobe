import Foundation

/// Typed access to the app's settings and bookkeeping in UserDefaults. Injectable for tests.
struct Preferences {
    enum Key: String {
        case source, market, uhd, autoChange, keepArchive, retention, showDockIcon, menuBarSymbol, folderBookmark
        case rotation, rotationPool, perDisplay, dimInDarkMode
        case appliedPath, appliedFiles, autoAppliedID, lastAttempt, lastRotation, screenFiles
        case feedChecks
        /// The newest image of each feed's last successful check. Until 0.8.2 that was `checkedImageID`, for the current
        /// feed only.
        case checkedImages, checkedImageID
        /// When the source or region was switched, until the first successful check; and the daily image that is done
        /// with, per feed (`handledImages`). Until 0.8.0 that was `autoAppliedID`, for the current feed only.
        case feedSwitched, handledImages
        /// Until 0.3.2; taken over by `OwnedFiles`.
        case ownedFiles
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
    func has(_ key: Key) -> Bool { defaults.object(forKey: key.rawValue) != nil }

    func dictionary(_ key: Key) -> [String: String] { defaults.dictionary(forKey: key.rawValue) as? [String: String] ?? [:] }

    func checked(_ source: Source, _ market: String) -> Date? {
        let value = defaults.dictionary(forKey: Key.feedChecks.rawValue)?[Library.historyName(source, market)] as? Double
        return value.map(Date.init(timeIntervalSince1970:))
    }

    func checkedImage(_ source: Source, _ market: String) -> String? { dictionary(.checkedImages)[Library.historyName(source, market)] }

    func recordCheckedImage(_ id: String, source: Source, market: String) {
        remove(.checkedImageID)
        set(dictionary(.checkedImages).merging([Library.historyName(source, market): id]) { $1 }, .checkedImages)
    }

    func recordCheck(_ date: Date, source: Source, market: String) {
        var checks = defaults.dictionary(forKey: Key.feedChecks.rawValue) as? [String: Double] ?? [:]
        checks[Library.historyName(source, market)] = date.timeIntervalSince1970
        set(checks, .feedChecks)
    }

    func loadRetention() -> Retention {
        // Until 0.8.0; without it a version before 0.7 keeps everything
        defer { remove(.keepArchive) }
        if has(.retention) { return string(.retention).flatMap(Retention.init(rawValue:)) ?? .always }
        guard has(.keepArchive) else { return .always }
        let policy: Retention = bool(.keepArchive, default: true) ? .always : .current
        set(policy.rawValue, .retention)
        return policy
    }

    /// Feed (`Library.historyName`) → the last daily image that was set, or that the user's choice stood in for.
    var handledImages: [String: String] {
        get { defaults.dictionary(forKey: Key.handledImages.rawValue) as? [String: String] ?? [:] }
        nonmutating set { set(newValue, .handledImages) }
    }

    var desktopIntent: DesktopIntent {
        get { DesktopIntent(fallback: string(.appliedPath), displays: screenFiles) }
        nonmutating set {
            if let fallback = newValue.fallback { set(fallback, .appliedPath) }
            screenFiles = newValue.displays
        }
    }
    /// Per-display wallpapers: display UUID → path. Displays without an entry show `appliedPath`.
    var screenFiles: [String: String] {
        get { dictionary(.screenFiles) }
        nonmutating set { if newValue.isEmpty { remove(.screenFiles) } else { set(newValue, .screenFiles) } }
    }
}
