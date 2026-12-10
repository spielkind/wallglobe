# Architecture

Wallglobe is a single SwiftPM executable target of about 1,200 lines of Swift, without any third-party
code. This document explains how it is put together, how data flows through it and which rules keep it
correct, private and cheap to run. For building and contributing see [CONTRIBUTING.md](../CONTRIBUTING.md),
for the security model [SECURITY.md](../SECURITY.md).

## Overview

```mermaid
flowchart LR
    subgraph App["Wallglobe.app (App Sandbox)"]
        direction TB
        UI["MenuView<br/><i>SwiftUI</i>"]
        Store["WallpaperStore<br/><i>@Observable, MainActor</i>"]
        Client["WallpaperClient<br/><i>Bing · Spotlight parsers</i>"]
        Desktop["Desktop<br/><i>files · NSWorkspace</i>"]
        UI <--> Store
        Store --> Client
        Store --> Desktop
    end

    Client -- "HTTPS GET (allowlist)" --> MS[("www.bing.com<br/>fd.api.iris.microsoft.com<br/>res.public.onecdn.static.microsoft")]
    Desktop -- "write JPEG" --> Folder[("~/Pictures/Wallglobe<br/>or chosen folder")]
    Desktop -- "setDesktopImageURL" --> WP["macOS wallpaper<br/>(every screen)"]
    Store -- "history JSON" --> Container[("App container<br/>Application Support")]
    Store -- "settings, state" --> Defaults[("UserDefaults")]
    macOS["macOS events<br/>wake · unlock · Space · display<br/>NSBackgroundActivityScheduler"] --> Store
```

| File | Responsibility |
|---|---|
| [`WallglobeApp.swift`](../Sources/Wallglobe/WallglobeApp.swift) | `@main` app: the `MenuBarExtra` (window style) with the chosen SF Symbol; `AppDelegate` starts the store and shows the menu in a window when the running app is opened again |
| [`MenuView.swift`](../Sources/Wallglobe/MenuView.swift) | The whole UI: gallery (preview, pager, actions), settings, footer. Fixed layout sizes, see [UI notes](#ui-notes) |
| [`WallpaperStore.swift`](../Sources/Wallglobe/WallpaperStore.swift) | State and logic: preferences, history, refresh scheduling, applying, downloads, cleanup, folder access, persistence |
| [`WallpaperClient.swift`](../Sources/Wallglobe/WallpaperClient.swift) | Networking (host allowlist, redirect guard) and the `Bing` and `Spotlight` feed parsers |
| [`Wallpaper.swift`](../Sources/Wallglobe/Wallpaper.swift) | The source-independent `Wallpaper` model, file names, display date |
| [`Desktop.swift`](../Sources/Wallglobe/Desktop.swift) | Talking to macOS: setting the wallpaper per screen, which wallpapers may be replaced, file ownership checks, thumbnail decoding |
| [`Snapshot.swift`](../Sources/Wallglobe/Snapshot.swift) | Debug builds only: renders the UI to PNG files (`--snapshot <dir>`) for the README |

## Data model

```mermaid
classDiagram
    class Source {
        <<enum>>
        bing
        spotlight
    }
    class Wallpaper {
        source: Source
        id: String
        name: String
        title, caption: String
        credit: String?
        infoURL: URL?
        day: String
        uhdURL, hdURL: URL
        thumbnailURL: URL?
        hasSizes: Bool
        fileName(uhd) String
        displayDay: String
    }
    class WallpaperStore {
        source, market, uhd, autoChange, …
        history: [Wallpaper]
        index: Int
        appliedID: String?
        previews: [id: NSImage]
        refresh(force, applyNewest)
        applyCurrent()
    }
    Wallpaper --> Source
    WallpaperStore "1" o-- "0..12" Wallpaper : history
```

- **`id`** identifies an image across launches: `bing-<asset id incl. market>` or `spotlight-<entityId>`.
- **`day`** is a calendar day (`yyyy-MM-dd`), not a `Date`. For Bing it is the *market's* day: the feed
  gives the start in UTC (`fullstartdate`, e.g. `202612082300` for de-DE), rounding it to the nearest
  UTC day yields the local day of the market (`2026-12-09`) whatever the Mac's time zone is. Spotlight
  images get the day they were fetched.
- **File names** are `<day>_<source>_<name>_<uhd|hd>.jpg`. The size is part of the name, so an HD
  fallback never stands in for a later 4K download. Spotlight only serves 4K (`hasSizes == false`).

## Feeds

| | Bing | Windows Spotlight |
|---|---|---|
| Endpoint | `www.bing.com/HPImageArchive.aspx?format=js&n=8&mkt=<market>` | `fd.api.iris.microsoft.com/v4/api/selection?placement=88000820&bcnt=4&country=<CC>&locale=<market>` |
| Images | `www.bing.com/th?id=<asset>_UHD.jpg` / `_1920x1080.jpg` / `_1280x768.jpg` (preview) | `res.public.onecdn.static.microsoft/…_3840x2160.jpg` |
| History | the last 8 days, replaced on each fetch | 4 random images per fetch, merged, newest first, capped at 12 |
| New images | once a day at the market's midnight | whenever fetched (Wallglobe fetches once a day) |
| Parsing | `Bing.parse` | `Spotlight.parse`: each item is a JSON document *inside a string*, decoded twice |

Both parsers drop entries they can't use (missing fields, non-HTTPS or foreign image hosts) instead of
failing the whole feed. "Learn more" links are only kept if they are `https` (`WallpaperClient.webLink`).

## Refresh and apply

### Triggers

```mermaid
flowchart TD
    Launch["App launch"] -->|"force"| R
    Wake["didWake / screen unlocked"] --> R
    Hourly["NSBackgroundActivityScheduler<br/>every 60 min ± 10"] --> R
    Manual["Refresh now / Retry"] -->|"force"| R
    Feed["Source or region changed"] -->|"cancel running · force · applyNewest"| R
    Auto["Auto-change switched on"] -->|"force · applyNewest"| R

    R{"refresh(force, applyNewest)"} -->|"another refresh running"| Pending["remember as pending<br/>(merged flags), run afterwards"]
    R --> Due{"forced or due?<br/>Bing: >50 min or new day<br/>Spotlight: new day<br/>no failure in last 10 min"}
    Due -->|no| Skip["nothing (no network)"]
    Due -->|yes| Fetch["fetch feed"]
    Fetch --> Merge["merge history · save JSON · keep selection"]
    Merge --> NewQ{"auto-change on and<br/>(applyNewest or newest ≠ autoAppliedID)?"}
    NewQ -->|no| Done["done"]
    NewQ -->|yes| Apply["apply(newest, automatic)"]
    Apply -->|"success"| Mark["autoAppliedID = newest"]
    Apply -->|"failure"| Retry["autoAppliedID unchanged →<br/>retried on the next due refresh"]
```

**Auto-change applies each new image exactly once.** `autoAppliedID` remembers the newest feed item
that was applied automatically. A forced refresh (launch, *Refresh now*) only fetches, so an older
image the user picked stays on the desktop until a genuinely new one is published. Only switching feeds
or turning auto-change on passes `applyNewest`.

### Applying an image

```mermaid
sequenceDiagram
    autonumber
    participant UI as MenuView
    participant S as WallpaperStore
    participant C as WallpaperClient
    participant FS as Image folder
    participant D as Desktop / NSWorkspace

    UI->>S: applyCurrent()
    S->>S: applySequence += 1 (remember own number)
    S->>S: cachedFile? (UHD satisfies HD, not vice versa)
    alt not cached
        S->>C: download(wallpaper, uhd)
        C->>C: GET UHD → validate image data
        C-->>C: fallback GET HD (only if sizes differ)
        C-->>S: data, gotUHD
        S->>FS: write <day>_<source>_<name>_<uhd|hd>.jpg (atomic, current folder)
        S->>S: record path in ownedFiles
    end
    S->>S: still the latest apply? (automatic: same feed & auto-change still on)
    S->>D: setDesktopImageURL on every screen (continue on errors)
    S->>S: appliedID, appliedPath · cleanUp()
```

Concurrent requests for the same image share one download (`downloads[id-uhd]`).

### Spaces and displays

macOS only lets apps set the wallpaper of the *active* Space of each screen. Wallglobe therefore
re-applies the current image when the active Space changes or displays are (re)connected – but only
while *Change wallpaper automatically* is on, and only over wallpapers it may replace:

```mermaid
flowchart LR
    E["activeSpaceDidChange /<br/>didChangeScreenParameters"] --> A{"auto-change on and<br/>applied file exists?"}
    A -->|no| X["do nothing"]
    A -->|yes| P["for each screen"] --> Q{"current wallpaper"}
    Q -->|"macOS default picture"| Set["set Wallglobe image"]
    Q -->|"file no longer exists"| Set
    Q -->|"earlier Wallglobe/Daypaper image"| Set
    Q -->|"anything else<br/>(chosen by the user)"| Keep["keep"]
```

## Concurrency

The target is compiled with Swift 6 and `defaultIsolation(MainActor.self)`: everything runs on the
main actor unless marked otherwise. Work that must not block the UI is explicitly off the main actor:

- **Networking** – `URLSession` async APIs suspend, they don't block.
- **Image decoding** – `Desktop.thumbnail` is `@concurrent nonisolated` and reads and scales the file
  or data on a background thread.
- **Parsers and the client** are `nonisolated` value types (`Sendable`).

The main actor serialises code *between* suspension points, not across them. Three counters guard
against stale results after an `await`:

| Guard | Bumped when | Checked after `await` in | Prevents |
|---|---|---|---|
| `generation` | source or region changes | `runRefresh`, automatic `apply` | results of the old feed overwriting the new one |
| `applySequence` | every `apply` starts | `apply` | a slow download replacing a newer choice |
| `refreshTask` / `pendingRefresh` | — | `refresh` | parallel refreshes; requests are merged and run afterwards instead of being dropped |

`busy` is derived from an activity counter (`activity > 0`), so overlapping operations can't clear each
other's flag.

## Storage

```mermaid
flowchart TB
    subgraph Real["Real home (via getpwuid – the sandbox redirects NSHomeDirectory)"]
        Pics["~/Pictures/Wallglobe/<br/>2026-12-10_bing_CheshireDeer_uhd.jpg …"]
    end
    subgraph Container["~/Library/Containers/io.github.spielkind.wallglobe/Data/Library"]
        Hist["Application Support/Wallglobe/<br/>bing-de-DE.json · spotlight-de-DE.json …"]
        Prefs["Preferences/io.github.spielkind.wallglobe.plist"]
    end
    Custom["Custom folder<br/>(security-scoped bookmark)"]
```

| Data | Where | Notes |
|---|---|---|
| Images | `~/Pictures/Wallglobe` (entitlement `assets.pictures.read-write`) or a folder chosen in an open panel | the bookmark (`folderBookmark`) is resolved at launch and refreshed when stale; if it fails the app falls back to the default and says so |
| History | `Application Support/Wallglobe/<source>-<market>.json` in the container | one file per feed, so switching region shows the right cached images offline |
| Settings | UserDefaults: `source`, `market`, `uhd`, `autoChange`, `keepArchive`, `showDockIcon`, `menuBarSymbol`, `folderBookmark` | |
| State | UserDefaults: `appliedID`, `appliedPath`, `autoAppliedID`, `lastCheck`, `lastAttempt`, `ownedFiles` | `lastCheck`/`lastAttempt` survive restarts, so wake/unlock don't cause extra requests |

**Cleanup** (only with *Keep downloaded images* off) deletes nothing but paths recorded in `ownedFiles`
when Wallglobe wrote them, and only if they are regular files (no folders, no symlinks), match the
naming scheme, are in no history of any feed and aren't the current wallpaper.

## Security model

```mermaid
flowchart LR
    subgraph Sandbox["App Sandbox + hardened runtime"]
        App["Wallglobe"]
    end
    App -- "network.client" --> Allow{"WallpaperClient.isAllowed<br/>https + host in allowlist"}
    Allow -->|yes| Net["3 Microsoft hosts"]
    Allow -->|no| Block["URLError, request never sent"]
    Net -. "redirect" .-> Guard{"RedirectGuard<br/>same check"}
    Guard -->|foreign host| Block
    App -- "assets.pictures.read-write" --> Pics["~/Pictures"]
    App -- "files.user-selected.read-write<br/>+ bookmarks.app-scope" --> Chosen["folders/files picked in a panel"]
    App -- "NSWorkspace.open" --> Browser["browser – https links only"]
```

- The allowlist is enforced for every request, every redirect and every image URL that comes from a feed.
- The ad-hoc signature's designated requirement is pinned to the bundle identifier
  (`codesign -r '=designated => identifier "io.github.spielkind.wallglobe"'`), so macOS treats updates as
  the same app (sandbox container, folder bookmark, login item).

## UI notes

- **`MenuBarExtra(.window)` gives views no size proposal.** Anything that only has an aspect ratio or
  is a scroll view (`Form`, `List`) can collapse to zero height. The preview therefore has a fixed
  frame (`Layout.previewWidth` × 9/16) and the settings are plain rows in a `VStack`.
- The pager buttons have a large transparent hit area and the shortcuts ← / →. A single click on the
  preview does nothing (double-click opens it), so near-misses don't open the image.
- **Reopen fallback:** `applicationShouldHandleReopen` shows the same `MenuView` in a normal window –
  for menu bars where the icon is hidden behind the notch.
- `Snapshot` renders the views offscreen. Liquid Glass effects aren't drawn there, so the README
  screenshots show the pager and badges without glass.

## Build and release

```mermaid
flowchart LR
    subgraph Local["scripts/build.sh"]
        B1["swift build -c release<br/>(host arch or UNIVERSAL=1)"] --> B2["bundle build/app.noindex/Wallglobe.app<br/>Info.plist version + build number"]
        B2 --> B3["actool: AppIcon.icon →<br/>Assets.car + AppIcon.icns"]
        B3 --> B4["codesign ad hoc<br/>hardened runtime · entitlements ·<br/>pinned designated requirement"]
        B4 --> B5{"install / dist"}
        B5 -->|install| I["swap into /Applications<br/>(rollback on failure) · open"]
        B5 -->|dist| Z["zip + sha256"]
    end

    subgraph CI["GitHub Actions"]
        PR["push / PR"] --> Lint["pre-commit: typos, actionlint,<br/>zizmor, shellcheck, …"]
        PR --> Leaks["gitleaks"]
        PR --> Mac["macos-26: swift-format,<br/>swift test, universal build"]
        Tag["signed tag vX.Y.Z on main"] --> Rel["release.yml: verify tag signature,<br/>version, changelog · test · build"]
        Rel --> Att["build provenance attestation<br/>(Sigstore bundle, in-toto)"]
        Att --> GH["GitHub release (draft → publish)"]
        GH --> Tap["homebrew job:<br/>update Casks/wallglobe.rb in spielkind/homebrew-tap<br/>(no version rollback)"]
    end
```

The `.noindex` suffix keeps Spotlight and Launchpad from listing the build output next to the installed app.

## Testing

`swift test` runs the [Swift Testing](https://developer.apple.com/xcode/swift-testing/) suites in
[`Tests/WallglobeTests`](../Tests/WallglobeTests). They cover everything that can be checked without the
network or the desktop: feed parsing (including double-encoded Spotlight items and rejected hosts), the
market's calendar day, file names, the host allowlist and link filter, file ownership (folders and
symlinks are never "own files"), the replace rules for Spaces and the market detection.

The UI is checked with `swift run Wallglobe --snapshot <dir>` (debug builds), which renders the menu
and settings in light and dark mode.

## Extending

**A new image source** needs:

1. a case in `Source` (with a `label`),
2. a parser in `WallpaperClient.swift` that returns `[Wallpaper]` (unique `id`, filesystem-safe `name`
   via `Wallpaper.slug`, `day`, image URLs; `hdURL == uhdURL` if there is only one size),
3. its hosts in `WallpaperClient.allowedHosts` **and** in [SECURITY.md](../SECURITY.md),
4. its due rule in `WallpaperStore.isDue` and, if it is not a dated feed, a merge rule in `merge`,
5. the source name in the file name pattern in `Desktop` (`isOwnFileName`, `isReplaceable`),
6. parser tests with a recorded feed.
