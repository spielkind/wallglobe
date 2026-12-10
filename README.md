<p align="center"><img src="docs/images/icon.png" width="128" alt="Wallglobe icon"></p>

# Wallglobe

[![CI](https://github.com/spielkind/wallglobe/actions/workflows/ci.yml/badge.svg)](https://github.com/spielkind/wallglobe/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

A tiny, native macOS menu bar app that puts the **Bing image of the day** or a
**Windows Spotlight** image on your desktop – every day, on every display.

- **Small and frugal:** a 0.6 MB binary (2.2 MB with the icon), written in Swift/SwiftUI, no
  third-party code at all. One or two small requests a day, no timers, ~0 % CPU when idle, and it
  never keeps your Mac awake.
- **Private:** talks only to Microsoft's image endpoints, sends no identifiers or cookies, no
  analytics, no accounts. Runs in the macOS App Sandbox. Details in [SECURITY.md](SECURITY.md).
- **Verifiable:** every release is built by GitHub Actions from this repository and carries a
  signed build provenance.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/menu-dark.jpg">
    <img src="docs/images/menu-light.jpg" width="420" alt="Wallglobe menu showing today's Bing image with title, description, credit and actions">
  </picture>
</p>

## Features

- Bing image of the day and the **last 8 days** to browse, or Windows Spotlight images (4K)
- **Region** of the Bing images (de-DE, en-US, ja-JP, …), defaults to your Mac's region
- **4K (UHD)** downloads with fallback to 1920×1080
- Wallpaper on **all displays**; with automatic change also on other Spaces and newly connected
  displays as soon as they are shown
- **Automatic updates** right after Bing publishes the next image (the time is in the feed), checked
  energy-efficiently when macOS schedules background work, on wake and on unlock
- Title, description and credit of each image, **Learn more** link
- **Save a copy**, **Show in Finder**, choose the **image folder** (default `~/Pictures/Wallglobe`),
  optionally delete old images
- **Launch at login**, optional **Dock icon**, a choice of **menu bar symbols**, light and dark mode

Requires macOS 26 (Tahoe) or later, Apple Silicon or Intel.

## Screenshots

<table>
  <tr>
    <th>Windows Spotlight</th>
    <th>Settings</th>
  </tr>
  <tr>
    <td>
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/images/spotlight-dark.jpg">
        <img src="docs/images/spotlight-light.jpg" width="420" alt="Wallglobe showing a Windows Spotlight image of Budapest">
      </picture>
    </td>
    <td>
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/images/settings-dark.png">
        <img src="docs/images/settings-light.png" width="420" alt="Settings: source, region, menu bar icon, 4K, automatic change, launch at login, Dock icon, keep images, folder">
      </picture>
    </td>
  </tr>
</table>

The app icon adapts to macOS 26's light, dark, tinted and clear styles:

<p align="center"><img src="docs/images/icon-variants.png" width="560" alt="The Wallglobe icon in light, dark, tinted and clear style"></p>

With *Change wallpaper automatically* on, each new image is set once when it is published; an
older image you pick stays until the next one appears. Your own pictures and Apple pictures you
choose in System Settings are never overwritten on other Spaces or displays.

## Install

### Homebrew

```sh
brew install --cask spielkind/tap/wallglobe
```

### Download

Get `Wallglobe-<version>.zip` from the [releases](https://github.com/spielkind/wallglobe/releases).
Verify that it was built from this repository by GitHub Actions **before** unzipping it:

```sh
gh attestation verify Wallglobe-0.1.0.zip --repo spielkind/wallglobe \
  --signer-workflow spielkind/wallglobe/.github/workflows/release.yml \
  --source-ref refs/tags/v0.1.0 --deny-self-hosted-runners
```

Then unzip it and move `Wallglobe.app` to `/Applications`.

Wallglobe is signed ad hoc but **not notarized** (notarization needs a paid Apple Developer
account), so macOS blocks the first start. Either open *System Settings → Privacy & Security* and
click **Open Anyway**, or run once:

```sh
xattr -dr com.apple.quarantine /Applications/Wallglobe.app
```

### Build from source

Needs Xcode 26 or later (free in the App Store):

```sh
git clone https://github.com/spielkind/wallglobe.git && cd wallglobe
scripts/build.sh install     # builds, signs ad hoc, moves it to /Applications and starts it
```

## Usage

Click the Wallglobe icon in the menu bar (a picture; you can pick another symbol in Settings).
Use ‹ › or the arrow keys to browse earlier images, double-click the preview (or use ⤢) to open it
full size and **Set as Wallpaper** to use one. With *Change wallpaper automatically* on, each new
image replaces the wallpaper as soon as it is published. Everything else is under **Settings…**.

Don't see the icon? On Macs with a notch, icons that don't fit are hidden behind it, and macOS 26
can hide apps under *System Settings → Menu Bar*. Open Wallglobe again (Spotlight, Launchpad or
Finder) to get the same menu in a window.

Logs go to the unified log:

```sh
log stream --predicate 'subsystem == "io.github.spielkind.wallglobe"'
```

### Uninstall

Quit Wallglobe and delete it (or `brew uninstall --zap wallglobe`). Settings live in
`~/Library/Containers/io.github.spielkind.wallglobe`, images in `~/Pictures/Wallglobe`.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) and the [architecture overview](docs/architecture.md). Security problems: [SECURITY.md](SECURITY.md).

## Credits and license

Wallglobe is [MIT licensed](LICENSE). It was inspired by
[DailyWalls](https://github.com/Xiaohan-Tian/DailyWalls) and
[BingPaper](https://github.com/pengsrc/BingPaper) but shares no code or artwork with them.

The images are © their respective owners and provided by Microsoft Bing; they are for personal
use as wallpaper. Wallglobe is not affiliated with Microsoft.
