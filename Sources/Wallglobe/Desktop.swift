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

    /// Sets the image on every screen. Keeps going if one screen fails and reports the first error.
    static func apply(_ file: URL, onlyReplacing replaceable: ((URL?) -> Bool)? = nil) throws {
        let options: [NSWorkspace.DesktopImageOptionKey: Any] = [
            .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
            .allowClipping: true,
        ]
        var firstError: Error?
        for screen in NSScreen.screens {
            let current = NSWorkspace.shared.desktopImageURL(for: screen)
            guard current != file, replaceable?(current) ?? true else { continue }
            do {
                try NSWorkspace.shared.setDesktopImageURL(file, for: screen, options: options)
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
    }

    /// The wallpapers currently shown (one per screen, for its active Space).
    static var currentWallpapers: Set<URL> {
        Set(NSScreen.screens.compactMap { NSWorkspace.shared.desktopImageURL(for: $0)?.standardizedFileURL })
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

    /// Our files are named `yyyy-MM-dd_<source>_<name>-<hash>_<uhd|hd>.jpg` (ASCII only). Older versions
    /// used names without hash or size; those are recognised for re-applying, never for deleting.
    nonisolated static func isOwnFileName(_ name: String, includingLegacy: Bool = false) -> Bool {
        if includingLegacy {
            return name.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}_(bing|spotlight)_[A-Za-z0-9]+(-[0-9a-f]{8})?(_(uhd|hd))?\.jpg/)
                != nil
        }
        return name.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}_(bing|spotlight)_[A-Za-z0-9]+-[0-9a-f]{8}_(uhd|hd)\.jpg/) != nil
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
            width > 0, height > 0, width * height <= 60_000_000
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
