<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/banner-dark.jpg">
  <img src="docs/images/banner-light.jpg" width="100%" alt="Wallglobe – the image of the day on your Mac's desktop">
</picture>

# Wallglobe

[![CI](https://github.com/spielkind/wallglobe/actions/workflows/ci.yml/badge.svg)](https://github.com/spielkind/wallglobe/actions/workflows/ci.yml)
[![Quality Gate](https://sonarcloud.io/api/project_badges/measure?project=spielkind_wallglobe&metric=alert_status)](https://sonarcloud.io/summary/new_code?id=spielkind_wallglobe)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

A tiny, native macOS menu bar app that puts the **Bing image of the day** or a
**Windows Spotlight** image on your desktop – every day, on every display.
Website: [spielkind.github.io/wallglobe](https://spielkind.github.io/wallglobe/) (English and German).

- **Small and frugal:** about 3 MB to download, including the code for Apple silicon and Intel.
  Written in Swift/SwiftUI, no third-party code at all. About 40 MB of memory, one or two
  small requests a day, no timers, ~0 % CPU when idle, and it never keeps your Mac awake.
- **Private:** talks only to Microsoft's image endpoints, sends no identifiers or cookies, no
  analytics, no accounts. Runs in the macOS App Sandbox. Details in [SECURITY.md](SECURITY.md).
- **Verifiable:** every release is built by GitHub Actions from this repository and carries a
  signed build provenance.

## Features

- Bing image of the day and the **last 8 days** to browse, or Windows Spotlight images (4K) – and
  **further back** through the images you have already downloaded, also offline
- **Region** of the Bing images (de-DE, en-US, ja-JP, …), defaults to your Mac's region. Try out regions and
  sources right in the gallery: your wallpaper stays as it is until you set one or the next new image
  appears
- **4K (UHD)** downloads with fallback to 1920×1080 for Bing; Windows Spotlight always uses 4K
- Wallpaper on **all displays** – or a **different image on each display** – and on other Spaces
  and newly connected displays while daily changes or rotation are on
- **Automatic updates** when the next check finds a new Bing image (the publication time is in the feed), checked
  energy-efficiently when macOS schedules background work, on wake and on unlock
- **Favorites** (☆ or ⌘D): kept offline, never cleaned up, browsable on their own. The gallery shows
  which full images are available offline, their downloaded resolution and the last successful check.
- **Rotation** every 1, 3, 6 or 12 hours through the recent images, the favorites or everything
  downloaded, and a **random wallpaper** from the downloaded and recent images – both work offline
- **Dim in Dark Mode:** a darker variant that macOS itself switches to with the appearance, like its
  own light/dark wallpapers (no work for Wallglobe at runtime)
- **Shortcuts** actions: set the image of the day, set a random wallpaper, check for new images,
  add the wallpaper to the favorites, get the current wallpaper
- Title, description and credit of each image, **Learn more** link; the title also as tooltip of the
  menu bar icon
- **Open full size**, **Save a copy**, **Share** (AirDrop, Messages, Mail, …), **Show in Finder**,
  choose the **image folder** (default `~/Pictures/Wallglobe`),
  and preview disk usage before choosing a **retention period**: always, a year, three months, a
  month or only current images. Favorites, histories and wallpapers in use stay protected.
- **Launch at login**, optional **Dock icon**, a choice of **menu bar symbols**, light and dark mode
- **Languages:** English, German, French, Spanish, Italian, Portuguese (Brazil), Japanese and Chinese (Simplified),
  following your Mac's language. English and German aside, no native speaker has checked them yet:
  [corrections are welcome](CONTRIBUTING.md#translations). Titles and descriptions of the images are in the language
  of the chosen region.

Requires macOS 26 (Tahoe) or later, Apple Silicon or Intel.

## Screenshots

<table>
  <tr>
    <th>Gallery</th>
    <th>Settings</th>
  </tr>
  <tr>
    <td>
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/images/menu-dark.png">
        <img src="docs/images/menu-light.png" width="420" alt="Wallglobe menu showing the Eye of the Sahara seen from the International Space Station, with title, description, credit and actions">
      </picture>
    </td>
    <td>
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="docs/images/settings-dark.png">
        <img src="docs/images/settings-light.png" width="420" alt="Wallglobe Settings: Images, Wallpaper, Storage with retention and disk usage, and General with a choice of menu bar symbols">
      </picture>
    </td>
  </tr>
</table>

The banner and screenshots use public-domain images from the International Space Station (NASA / Luke Delaney).

The app icon adapts to macOS 26's light, dark, tinted and clear styles:

<p align="center"><img src="docs/images/icon-variants.png" width="560" alt="The Wallglobe icon in light, dark, tinted and clear style"></p>

With *New image of the day* on, each new image is set once when it is published; an older image you
pick stays until the next one appears (or the next rotation). When Wallglobe puts its image on other
Spaces and newly connected displays, your own pictures and Apple pictures you chose in System Settings stay
where they are (unless the picture was deleted, see [SECURITY.md](SECURITY.md)). The lock screen
shows the wallpaper of the main display, as macOS does for any wallpaper.

## Install

### Homebrew

```sh
brew install --cask spielkind/tap/wallglobe
```

Updates come with `brew upgrade` (Wallglobe has no updater of its own that would download and replace
code); `brew autoupdate` from [homebrew-autoupdate](https://github.com/DomT4/homebrew-autoupdate) can run
that regularly.

### Download

Get `Wallglobe-X.Y.Z.zip` from the [releases](https://github.com/spielkind/wallglobe/releases).
Verify that it was built from this repository by GitHub Actions **before** unzipping it (replace
`X.Y.Z` with the version you downloaded, in both places):

```sh
gh attestation verify Wallglobe-X.Y.Z.zip --repo spielkind/wallglobe \
  --signer-workflow spielkind/wallglobe/.github/workflows/release.yml \
  --source-ref refs/tags/vX.Y.Z --deny-self-hosted-runners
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
Use ‹ › above the photo or the arrow keys to browse, double-click the preview (or use **… → Open full size**) to open it
full size and **Set as Wallpaper** (↩) to use one – with several displays, the display button next
to it sets it on just one. ☆ (⌘D) adds an image to the favorites, ⤨ sets a random one, ⌘R checks
for new images, ⌘S saves a copy and the share button passes the image on. The **…** menu also offers
the image of the day, Learn more and Show in Finder. Preferences are under
**Settings…** (⌘,), which opens the settings window.

**Right-click** the icon for a short menu: add the current wallpaper to the favorites, the image of
the day, a random wallpaper, refresh, settings and quit.

**Storage:** the previous *Keep downloaded images* switch becomes *Always* (on, also the default)
or *Only current images* (off). Age is measured from the image date, not the last time you viewed
the file. Settings estimates the file count and size across accessible download locations, including
dark variants. Previewing does not delete anything. Applying a cleanup rule starts a fresh check.
If the candidates changed, review the new estimate before confirming. The rule runs automatically
from then on; removed files do not go to the system Trash.

Don't see the icon? On Macs with a notch, icons that don't fit are hidden behind it, and macOS 26
can hide apps under *System Settings → Menu Bar*. Open Wallglobe again (Spotlight, Launchpad or
Finder) to get the same menu in a window – or, while the settings window is open, to bring it to the
front.

The Shortcuts actions are in the Shortcuts app under *Apps → Wallglobe* and can run on a schedule
with personal automations. For a **global keyboard shortcut** (e.g. a random wallpaper), make a
shortcut with the action and give it a key combination in its details (ⓘ → *Add Keyboard Shortcut*).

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

Wallglobe is [MIT licensed](LICENSE).

Wallglobe is an independent project. It is not affiliated with, endorsed or sponsored by Microsoft;
Bing and Windows Spotlight are trademarks of Microsoft and are named here only to identify where the
images come from.

The images are © their respective owners (Microsoft and its photo partners, as credited in each
image's caption) and are not covered by Wallglobe's license. They are provided for personal use as
wallpaper only: keep the images you download or save for yourself and don't redistribute or publish
them without the rights holder's permission. The image feeds are unofficial and may change or stop
working at any time. The screenshots above show such images only to illustrate the app.
