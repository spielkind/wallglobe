import AppIntents
import Foundation

// Actions for the Shortcuts app, Spotlight and Siri. They run inside the running app (launching it
// in the background if needed) and use the same store as the menu.

struct SetImageOfTheDayIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Image of the Day"
    static let description = IntentDescription("Sets the newest image as wallpaper.")

    @Dependency private var store: WallpaperStore

    @MainActor func perform() async throws -> some IntentResult {
        guard await store.applyNewest() else { throw WallglobeError.failed }
        return .result()
    }
}

struct SetRandomWallpaperIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Random Wallpaper"
    static let description = IntentDescription("Sets a random downloaded image as wallpaper – works offline.")

    @Dependency private var store: WallpaperStore

    @MainActor func perform() async throws -> some IntentResult {
        guard await store.applyRandom() else { throw WallglobeError.noImages }
        return .result()
    }
}

struct RefreshIntent: AppIntent {
    static let title: LocalizedStringResource = "Check for New Images"
    static let description = IntentDescription("Loads the newest images now.")

    @Dependency private var store: WallpaperStore

    @MainActor func perform() async throws -> some IntentResult {
        await store.refreshAndWait(force: true)
        if let error = store.errorMessage { throw WallglobeError.message(error) }
        return .result()
    }
}

struct FavoriteCurrentWallpaperIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Wallpaper to Favorites"
    static let description = IntentDescription("Adds the Wallglobe image on the main display to the favorites.")

    @Dependency private var store: WallpaperStore

    @MainActor func perform() async throws -> some IntentResult {
        store.updateShownWallpapers()
        guard let applied = store.applied else { throw WallglobeError.noWallpaper }
        guard await store.addFavorite(applied) else { throw WallglobeError.failed }
        return .result()
    }
}

struct GetCurrentWallpaperIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Current Wallpaper"
    static let description = IntentDescription(
        "Returns the Wallglobe image on the main display, with its title as the file name.")

    @Dependency private var store: WallpaperStore

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> & ProvidesDialog {
        store.updateShownWallpapers()
        guard let applied = store.applied, let url = await store.appliedFile() else { throw WallglobeError.noWallpaper }
        let file = IntentFile(fileURL: url, filename: Self.fileName(applied, extension: url.pathExtension), type: nil)
        return .result(value: file, dialog: "\(applied.title)")
    }

    /// "2026-12-10 Breath of the wild.jpg" – without path separators, at most ~200 bytes.
    static func fileName(_ wallpaper: Wallpaper, extension ext: String) -> String {
        // By scalar: a slash followed by a combining accent is one Character, but still a path separator
        let title = String(String.UnicodeScalarView(wallpaper.title.unicodeScalars.map { "/:\\".unicodeScalars.contains($0) ? "-" : $0 }))
        var name = "\(wallpaper.day) \(title)"
        while name.utf8.count > 200 { name.removeLast() }
        return "\(name).\(ext)"
    }
}

enum WallglobeError: Error, CustomLocalizedStringResourceConvertible {
    case failed, noImages, noWallpaper
    case message(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .failed: "That didn't work. Check the network and try again."
        case .noImages: "There are no images yet."
        case .noWallpaper: "The main display doesn't show a Wallglobe image."
        case .message(let text): "\(text)"
        }
    }
}

struct WallglobeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SetImageOfTheDayIntent(),
            phrases: ["Set the image of the day with \(.applicationName)", "\(.applicationName) image of the day"],
            shortTitle: "Image of the Day", systemImageName: "sun.max")
        AppShortcut(
            intent: SetRandomWallpaperIntent(),
            phrases: ["Set a random wallpaper with \(.applicationName)", "\(.applicationName) random wallpaper"],
            shortTitle: "Random Wallpaper", systemImageName: "shuffle")
        AppShortcut(
            intent: FavoriteCurrentWallpaperIntent(),
            phrases: ["Add the wallpaper to favorites in \(.applicationName)"],
            shortTitle: "Add to Favorites", systemImageName: "star")
    }
}
