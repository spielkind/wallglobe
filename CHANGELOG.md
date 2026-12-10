# Changelog

All notable changes to this project are documented in this file.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and the project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Settings show the version and build number, with a link to the source code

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

[Unreleased]: https://github.com/spielkind/wallglobe/compare/v0.1.1...HEAD
[0.1.1]: https://github.com/spielkind/wallglobe/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/spielkind/wallglobe/releases/tag/v0.1.0
