import AppKit

/// The displays and whose pictures they show. Its file operations are in `ImageFiles.swift`.
enum Desktop {
    /// A stable key per display (its UUID survives reconnecting and rearranging). Identical monitors
    /// without serial numbers can share a UUID; those get their position appended.
    static func keys(for uuids: [String]) -> [String] {
        var seen: [String: Int] = [:]
        return uuids.map { uuid in
            seen[uuid, default: 0] += 1
            return seen[uuid] == 1 ? uuid : "\(uuid)#\(seen[uuid, default: 1])"
        }
    }

    static func uuid(of screen: NSScreen) -> String {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(number(of: screen))?.takeRetainedValue() else { return screen.localizedName }
        return CFUUIDCreateString(nil, uuid) as String
    }

    /// The display's number while it is connected (`kCGNullDirectDisplay` if unknown).
    static func number(of screen: NSScreen) -> CGDirectDisplayID {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? kCGNullDirectDisplay
    }

    /// What the screens show right now (`nil` where it can't be read).
    static func shownWallpapers(on desktop: any DesktopEnvironment) -> [URL?] {
        desktop.screens.map { desktop.imageURL(for: $0)?.standardizedFileURL }
    }

    /// What macOS shows on a new Space or display that nobody has configured: the default desktop
    /// (`/System/Library/CoreServices/DefaultDesktop.heic`, a link into `/System/Library/Wallpapers/.default`).
    nonisolated static func isDefaultWallpaper(_ url: URL?) -> Bool {
        guard let path = url?.standardizedFileURL.path(percentEncoded: false) else { return true }
        return path == "/System/Library/CoreServices/DefaultDesktop.heic"
            || path.hasPrefix("/System/Library/Wallpapers/.default/")
    }

    /// Whose picture it is: the macOS default and pictures that definitely no longer exist (`isGone`) are
    /// nobody's, images with Wallglobe's naming scheme in its folder(s) its own. Everything else was chosen by
    /// the user.
    nonisolated static func kind(of url: URL?, ownFolders: [URL]) -> ShownPicture {
        guard let url else { return .unknown }
        if isDefaultWallpaper(url) || isGone(url) { return .vacant }
        let folder = url.deletingLastPathComponent()
        let inOwnFolder = ownFolders.contains { ImageRepository.isSameFolder($0, folder) }
        return inOwnFolder && isOwnFileName(url.lastPathComponent, includingLegacy: true) ? .own : .foreign
    }
}

/// A connected display as the store sees it: its stable key (see `Desktop.keys`), its number while it is
/// connected (see `Desktop.number`) and its name.
struct DesktopScreen {
    let key: String
    let number: CGDirectDisplayID
    let name: String
    /// The system's screen behind it (`nil` for screens of a test desktop).
    var screen: NSScreen? = nil
}

/// The screens and their wallpapers – the system's (`SystemDesktop`), or a stand-in in tests, which must
/// never change the real desktop.
protocol DesktopEnvironment: AnyObject {
    /// Main display first.
    var screens: [DesktopScreen] { get }
    func imageURL(for screen: DesktopScreen) -> URL?
    func setImageURL(_ url: URL, for screen: DesktopScreen) throws
}

final class SystemDesktop: DesktopEnvironment {
    var screens: [DesktopScreen] {
        let screens = NSScreen.screens
        return zip(screens, Desktop.keys(for: screens.map(Desktop.uuid))).map { screen, key in
            DesktopScreen(key: key, number: Desktop.number(of: screen), name: screen.localizedName, screen: screen)
        }
    }

    func imageURL(for screen: DesktopScreen) -> URL? {
        screen.screen.flatMap { NSWorkspace.shared.desktopImageURL(for: $0) }
    }

    func setImageURL(_ url: URL, for screen: DesktopScreen) throws {
        guard let nsScreen = screen.screen else { return }
        let options: [NSWorkspace.DesktopImageOptionKey: Any] = [
            .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
            .allowClipping: true,
        ]
        try NSWorkspace.shared.setDesktopImageURL(url, for: nsScreen, options: options)
    }
}
