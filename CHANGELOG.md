# Changelog

All notable changes to this project are documented in this file.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and the project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.1.0] - 2026-12-09

### Added
- Opening the running app again shows the menu in a window (if the menu bar icon is hidden)
- Menu bar app with a large preview of the image of the day (double-click to open it full size), browsable with ‹ › or the arrow keys, its title, description and credit
- Sources: Bing image of the day (last 8 days) and Windows Spotlight (4K)
- Browse the history and set any image as wallpaper; save a copy, show in Finder, open "Learn more"
- Region (Bing market), defaulting to the Mac's region
- 4K (UHD) downloads with automatic fallback to 1920×1080
- Wallpaper on all displays and Spaces; re-applied when displays change
- Automatic update: hourly check scheduled by macOS, on wake and on unlock
- Launch at login, optional Dock icon, a choice of menu bar symbols, light and dark mode
- Liquid Glass app icon (Icon Composer) with light, dark and tinted variants
- Choosable image folder (default `~/Pictures/Wallglobe`) and optional cleanup of old images
- App Sandbox; network access limited to Microsoft's image endpoints (enforced, including redirects); no telemetry

[Unreleased]: https://github.com/spielkind/wallglobe/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/spielkind/wallglobe/releases/tag/v0.1.0
