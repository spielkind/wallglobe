# Changelog

All notable changes to this project are documented in this file.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and the project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.3.2] - 2026-12-10

### Fixed
- Bartender could show a second Wallglobe entry (the app icon) next to the real one: the menu bar item no
  longer carries an extra accessibility title, so menu bar managers identify it like any other item;
  VoiceOver still reads "Wallglobe"
- Builds without a bundle (`swift run`) no longer create a menu bar item that menu bar managers would
  remember; they show the window instead

## [0.3.1] - 2026-12-10

### Fixed
- Opening the menu made Bartender and other menu bar managers show a second Wallglobe icon (the menu's
  window was at the menu bar's own level)
- Temporary files that a crash or forced quit left behind while downloading are removed at launch

### Changed
- CI starts the packaged app as a smoke test, and tests read data stored by 0.1.1 and 0.2.0

## [0.3.0] - 2026-12-10

### Changed
- *Random wallpaper* picks from every downloaded image and every image of the current source from the last
  30 days (only the picked one is downloaded); offline it falls back to a downloaded image
- The README screenshots show the app as it looks (Liquid Glass, accent colors)
- Code scanning runs in its own workflow instead of GitHub's default setup, so a busy macOS runner queue no
  longer cancels it

### Fixed
- Bartender and other menu bar managers showed a second, empty Wallglobe entry after updating to 0.2.0;
  the menu bar item keeps the identity it had in 0.1 again
- After *Random wallpaper* or a rotation the preview shows the new wallpaper, also when it is an older
  downloaded image that is in neither list

## [0.2.0] - 2026-12-10

### Added
- Favorites: ☆ on the preview or ⌘D; kept offline and never cleaned up, browsable as their own list
- Rotation every 1, 3, 6 or 12 hours through the recent images, the favorites or all downloaded images
- Random wallpaper from the downloaded images, also offline
- Different image on each display (image of the day on the main display, the days before on the
  others), and *Set as Wallpaper* on a single display
- Dim in Dark Mode: a darker variant that macOS switches to with the appearance, like its own
  light/dark wallpapers
- Shortcuts actions: set the image of the day, set a random wallpaper, check for new images, add the
  wallpaper to the favorites, get the current wallpaper
- Right-click menu on the menu bar icon, and the title of the current image as its tooltip
- Keyboard shortcuts: ↩ set as wallpaper, ⌘D favorite, ⌘R refresh, ⌘S save a copy
- German translation (the app follows the system language)
- Tooltips with a short description for every setting
- Settings show the version, with a link to the source code

### Changed
- The menu bar item is a native status item with a popover instead of SwiftUI's `MenuBarExtra` – a custom position of the icon (⌘-drag) or its place in a menu bar manager has to be set once
  again
- "Change wallpaper automatically" is now called "New image of the day"
- The window shown when the app is opened again closes when you click elsewhere or press Esc, and
  opens on the current Space (also next to a full-screen app)
- ⌘, opens Wallglobe's settings

### Fixed
- The menu bar icon had a black background in menu bar managers such as Bartender and in the menu
  bar of full-screen apps

## [0.1.1] - 2026-12-10

### Fixed
- The menu bar item is called "Wallglobe" for VoiceOver and menu bar managers like Bartender, whatever
  symbol is chosen (SwiftUI named it after the symbol, e.g. "Photo", so Bartender treated each symbol
  change as a new item and could show the app icon instead)

## [0.1.0] - 2026-12-10

### Added
- Menu bar app with a large preview of the image of the day (double-click or ⤢ to open it full size),
  browsable with ‹ › or the arrow keys, its title, description and credit
- Sources: Bing image of the day (last 8 days) and Windows Spotlight (4K; previews loaded on request)
- Browse the history and set any image as wallpaper; save a copy, show in Finder, open "Learn more"
- Region (Bing market), defaulting to the Mac's region
- 4K (UHD) downloads with automatic fallback to 1920×1080
- Wallpaper on all displays; with automatic change also on other Spaces and newly connected displays
  as they are shown – never over your own pictures
- Automatic update right after Bing publishes the next image (one or two requests a day), checked when
  macOS schedules background work, on wake and on unlock; respects Low Data Mode and never keeps the
  Mac awake
- Launch at login, optional Dock icon, a choice of menu bar symbols, light and dark mode
- Opening the running app again shows the menu in a window (if the menu bar icon is hidden)
- Liquid Glass app icon (Icon Composer) with light, dark and tinted variants
- Choosable image folder (default `~/Pictures/Wallglobe`) and optional cleanup of old images, which
  only ever deletes files Wallglobe downloaded itself
- App Sandbox; network access limited to Microsoft's image endpoints (enforced, including redirects),
  size-limited and validated downloads; no telemetry

[Unreleased]: https://github.com/spielkind/wallglobe/compare/v0.3.2...HEAD
[0.3.2]: https://github.com/spielkind/wallglobe/compare/v0.3.1...v0.3.2
[0.3.1]: https://github.com/spielkind/wallglobe/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/spielkind/wallglobe/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/spielkind/wallglobe/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/spielkind/wallglobe/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/spielkind/wallglobe/releases/tag/v0.1.0
