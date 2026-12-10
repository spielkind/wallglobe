import AppKit
import os

let log = Logger(subsystem: "io.github.spielkind.wallglobe", category: "app")

/// Where downloaded images live and how they're put on the desktop.
enum Desktop {
    /// The real home folder (inside the sandbox `NSHomeDirectory()` points into the app's container).
    nonisolated static let realHome: URL = {
        let home = getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return URL(filePath: home, directoryHint: .isDirectory)
    }()

    /// `~/Pictures/Wallglobe`
    nonisolated static var defaultFolder: URL { realHome.appending(path: "Pictures/Wallglobe", directoryHint: .isDirectory) }

    /// `~/…` for display.
    nonisolated static func displayPath(_ url: URL) -> String {
        func trimmed(_ path: String) -> String { path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path }
        let path = trimmed(url.path(percentEncoded: false))
        let home = trimmed(realHome.path(percentEncoded: false))
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// A stable key per display (its UUID survives reconnecting and rearranging). Identical monitors
    /// without serial numbers can share a UUID; those get their position appended.
    static func key(of screen: NSScreen) -> String {
        let screens = NSScreen.screens
        let base = uuid(of: screen)
        let before = screens.prefix { $0 !== screen }.filter { uuid(of: $0) == base }.count
        return before == 0 ? base : "\(base)#\(before + 1)"
    }

    private static func uuid(of screen: NSScreen) -> String {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
            let uuid = CGDisplayCreateUUIDFromDisplayID(number)?.takeRetainedValue()
        else { return screen.localizedName }
        return CFUUIDCreateString(nil, uuid) as String
    }

    /// Sets the image on every screen. Keeps going if one screen fails and reports the first error.
    static func apply(_ file: URL, onlyReplacing replaceable: ((URL?) -> Bool)? = nil) throws {
        try apply({ _ in file }, onlyReplacing: replaceable)
    }

    /// Sets an image per screen (`nil`: leave the screen alone).
    static func apply(_ files: (NSScreen) -> URL?, onlyReplacing replaceable: ((URL?) -> Bool)? = nil) throws {
        if let error = applyEach(files, onlyReplacing: replaceable).error { throw error }
    }

    /// Like `apply`, but reports which screens (display keys) show their image afterwards, so that a
    /// failure on one screen doesn't hide the success on the others.
    @discardableResult
    static func applyEach(_ files: (NSScreen) -> URL?, onlyReplacing replaceable: ((URL?) -> Bool)? = nil)
        -> (succeeded: Set<String>, error: Error?)
    {
        let options: [NSWorkspace.DesktopImageOptionKey: Any] = [
            .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
            .allowClipping: true,
        ]
        var firstError: Error?
        var succeeded: Set<String> = []
        for screen in NSScreen.screens {
            guard let file = files(screen) else { continue }
            let current = NSWorkspace.shared.desktopImageURL(for: screen)
            if current == file {
                succeeded.insert(key(of: screen))
                continue
            }
            guard replaceable?(current) ?? true else { continue }
            do {
                try NSWorkspace.shared.setDesktopImageURL(file, for: screen, options: options)
                succeeded.insert(key(of: screen))
            } catch {
                firstError = firstError ?? error
            }
        }
        return (succeeded, firstError)
    }

    /// What the screens show right now (`nil` where it can't be read).
    static var shownWallpapers: [URL?] {
        NSScreen.screens.map { NSWorkspace.shared.desktopImageURL(for: $0)?.standardizedFileURL }
    }

    /// What macOS shows on a new Space or display that nobody has configured: the default desktop
    /// (`/System/Library/CoreServices/DefaultDesktop.heic`, a link into `/System/Library/Wallpapers/.default`).
    nonisolated static func isDefaultWallpaper(_ url: URL?) -> Bool {
        guard let path = url?.standardizedFileURL.path(percentEncoded: false) else { return true }
        return path == "/System/Library/CoreServices/DefaultDesktop.heic"
            || path.hasPrefix("/System/Library/Wallpapers/.default/")
    }

    /// Wallpapers Wallglobe may replace when re-applying on other Spaces and displays: the macOS default,
    /// pictures that definitely no longer exist and Wallglobe's own images in its folder(s). Everything
    /// else – including Apple pictures and pictures the sandbox can't see – was chosen by the user.
    nonisolated static func isReplaceable(_ url: URL?, ownFolders: [URL]) -> Bool {
        guard let url else { return true }
        if isDefaultWallpaper(url) || isMissing(url) { return true }
        let folder = url.deletingLastPathComponent().standardizedFileURL.path(percentEncoded: false)
        let inOwnFolder = ownFolders.contains { $0.standardizedFileURL.path(percentEncoded: false) == folder }
        return inOwnFolder && isOwnFileName(url.lastPathComponent, includingLegacy: true)
    }

    /// Only "no such file" counts – inside the sandbox, files the app may not read also look absent.
    nonisolated static func isMissing(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path(percentEncoded: false), &info) != 0 && errno == ENOENT
    }

    /// Our files are named `yyyy-MM-dd_<source>_<name>-<hash>_<uhd|hd>.jpg` (ASCII only), dimmed variants
    /// `…_<uhd|hd>_dim.heic`. Older versions used names without hash or size; those are recognised for
    /// re-applying, never for deleting.
    nonisolated static func isOwnFileName(_ name: String, includingLegacy: Bool = false) -> Bool {
        if includingLegacy,
            name.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}_(bing|spotlight)_[A-Za-z0-9]+(-[0-9a-f]{8})?(_(uhd|hd))?\.jpg/) != nil
        {
            return true
        }
        return name.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}_(bing|spotlight)_[A-Za-z0-9]+-[0-9a-f]{8}_(uhd|hd)(\.jpg|_dim\.heic)/)
            != nil
    }

    /// `…_uhd.jpg` ⇄ `…_uhd_dim.heic`
    nonisolated static func dimmedName(_ name: String) -> String {
        name.hasSuffix(".jpg") ? String(name.dropLast(4)) + "_dim.heic" : name
    }

    nonisolated static func undimmedName(_ name: String) -> String {
        name.hasSuffix("_dim.heic") ? String(name.dropLast(9)) + ".jpg" : name
    }

    /// A regular file (not a folder or symlink) with our naming scheme.
    nonisolated static func isOwnFile(_ url: URL) -> Bool {
        guard isOwnFileName(url.lastPathComponent),
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    /// Identifies the file at a path (volume + file number), so a file the user put at the same path later
    /// is not mistaken for ours.
    nonisolated static func fileIdentity(_ url: URL) -> String? {
        var info = stat()
        guard lstat(url.path(percentEncoded: false), &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return "\(info.st_dev):\(info.st_ino)"
    }

    /// File I/O off the main thread.
    @concurrent
    nonisolated static func write(_ data: Data, to url: URL) async throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Write a temporary file, then move it into place only if nothing is there yet: complete files
        // only, and never replacing a file someone else put there in the meantime
        let partial = folder.appending(path: ".\(url.lastPathComponent).\(UUID().uuidString).partial")
        defer { try? FileManager.default.removeItem(at: partial) }
        try data.write(to: partial)
        try moveIntoPlace(partial, url)
    }

    /// Removes temporary files (`.<own name>.<UUID>.partial`) a crash or a forced quit left behind while
    /// writing. Called at launch, when nothing is being written. Other files are never touched.
    @concurrent
    nonisolated static func removeStalePartials(in folder: URL) async {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        for name in names where isStalePartial(name) {
            let url = folder.appending(path: name)
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// `.2026-12-10_bing_Deer-1a2b3c4d_uhd.jpg.<UUID>.partial`
    nonisolated static func isStalePartial(_ name: String) -> Bool {
        guard name.hasPrefix("."), name.hasSuffix(".partial") else { return false }
        let inner = name.dropFirst().dropLast(".partial".count)
        guard let dot = inner.lastIndex(of: "."), UUID(uuidString: String(inner[inner.index(after: dot)...])) != nil else {
            return false
        }
        return isOwnFileName(String(inner[..<dot]))
    }

    /// Moves a complete temporary file to its place – only if nothing is there yet.
    nonisolated static func moveIntoPlace(_ partial: URL, _ url: URL) throws {
        guard renamex_np(partial.path(percentEncoded: false), url.path(percentEncoded: false), UInt32(RENAME_EXCL)) == 0 else {
            throw CocoaError(errno == EEXIST ? .fileWriteFileExists : .fileWriteUnknown)
        }
    }

    /// Copies a file atomically: an existing target is replaced by the complete copy or left untouched.
    @concurrent
    nonisolated static func copy(_ source: URL, to target: URL) async throws {
        try Data(contentsOf: source).write(to: target, options: .atomic)
    }

    /// Reads and scales an image off the main thread. Files are read by ImageIO directly (no full copy in
    /// memory); images above 60 megapixels are refused.
    @concurrent
    nonisolated static func thumbnail(of file: URL?, data: Data?, maxPixel: Int) async -> CGImage? {
        let source: CGImageSource? =
            if let data { CGImageSourceCreateWithData(data as CFData, nil) } else {
                file.flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }
            }
        guard let source,
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
            width > 0, height > 0, width * height <= WallpaperClient.maxImageArea
        else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(
            source, 0,
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary)
    }
}
