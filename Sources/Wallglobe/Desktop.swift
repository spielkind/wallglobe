import AppKit
import os

let log = Logger(subsystem: "io.github.spielkind.wallglobe", category: "app")

/// Where downloaded images live and how they're put on the desktop.
enum Desktop {
    /// The real home folder (inside the sandbox `NSHomeDirectory()` points into the app's container).
    static let realHome: URL = {
        let home = getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return URL(filePath: home, directoryHint: .isDirectory)
    }()

    /// `~/Pictures/Wallglobe`
    static var defaultFolder: URL { realHome.appending(path: "Pictures/Wallglobe", directoryHint: .isDirectory) }

    /// `~/…` for display.
    static func displayPath(_ url: URL) -> String {
        var path = url.path(percentEncoded: false)
        if path.count > 1, path.hasSuffix("/") { path.removeLast() }
        let home = realHome.path(percentEncoded: false)
        return path.hasPrefix(home) ? "~/" + path.dropFirst(home.count) : path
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

    /// True when the wallpaper is one of macOS's own pictures (e.g. on a new Space).
    static func isSystemWallpaper(_ url: URL?) -> Bool {
        guard let path = url?.path(percentEncoded: false) else { return true }
        return path.hasPrefix("/System/Library/Desktop Pictures/") || path.hasPrefix("/Library/Desktop Pictures/")
    }

    /// Wallpapers Wallglobe may replace when re-applying on other Spaces and displays: macOS's defaults,
    /// pictures that no longer exist and earlier images from this app (also older naming schemes).
    /// Anything else was chosen by the user and stays.
    static func isReplaceable(_ url: URL?) -> Bool {
        guard let url else { return true }
        return isSystemWallpaper(url)
            || !FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
            || url.lastPathComponent.wholeMatch(of: /\d{4}-\d{2}-\d{2}_(bing|spotlight)_[A-Za-z0-9]+(_(uhd|hd))?\.jpg/) != nil
    }

    /// Our files are named `yyyy-MM-dd_<source>_<name>_<uhd|hd>.jpg`; never touch anything else.
    static func isOwnFileName(_ name: String) -> Bool {
        name.wholeMatch(of: /\d{4}-\d{2}-\d{2}_(bing|spotlight)_[A-Za-z0-9]+_(uhd|hd)\.jpg/) != nil
    }

    /// A regular file (not a folder or symlink) with our naming scheme.
    static func isOwnFile(_ url: URL) -> Bool {
        guard isOwnFileName(url.lastPathComponent),
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    /// Reads and scales an image off the main thread.
    @concurrent
    nonisolated static func thumbnail(of file: URL?, data: Data?, maxPixel: Int = 1280) async -> CGImage? {
        guard let data = data ?? file.flatMap({ try? Data(contentsOf: $0) }),
            let src = CGImageSourceCreateWithData(data as CFData, nil)
        else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(
            src, 0,
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ] as CFDictionary)
    }
}
