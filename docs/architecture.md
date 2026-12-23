# Architecture

Wallglobe is a single SwiftPM executable target without any third-party code.
This document explains how it is put together, how data flows through it and which rules keep it
correct, private and cheap to run. For building and contributing see [CONTRIBUTING.md](../CONTRIBUTING.md),
for the security model [SECURITY.md](../SECURITY.md).

## Overview

```mermaid
flowchart LR
    subgraph App["Wallglobe.app (App Sandbox)"]
        direction TB
        Item["StatusItemController<br/><i>NSStatusItem · MenuPanel · menu</i>"]
        UI["MenuView · SettingsView<br/><i>SwiftUI</i>"]
        Intents["App Intents<br/><i>Shortcuts</i>"]
        Store["WallpaperStore<br/><i>@Observable, MainActor</i>"]
        Events["SystemEvents<br/><i>notifications, network, schedules</i>"]
        Images["ImageRepository<br/><i>folder · downloads · cleanup</i>"]
        Client["WallpaperClient<br/><i>Bing · Spotlight parsers</i>"]
        Desktop["Desktop · Dimming<br/><i>files · NSWorkspace · HEIC</i>"]
        Lib["Library · Preferences<br/><i>JSON · UserDefaults</i>"]
        Item --> UI
        UI <--> Store
        Item --> Store
        Intents --> Store
        Events --> Store
        Store --> Images
        Store -- "feeds" --> Client
        Store -- "screens" --> Desktop
        Store --> Lib
        Images -- "images" --> Client
        Images -- "files" --> Desktop
        Images -- "owned files" --> Lib
    end

    Client -- "HTTPS GET (allowlist)" --> MS[("www.bing.com<br/>fd.api.iris.microsoft.com<br/>res.public.onecdn.static.microsoft")]
    Desktop -- "write JPEG" --> Folder[("~/Pictures/Wallglobe<br/>or chosen folder")]
    Desktop -- "setDesktopImageURL" --> WP["macOS wallpaper<br/>(every screen)"]
    Lib -- "histories, favorites, archive" --> Container[("App container<br/>Application Support")]
    Lib -- "settings, state" --> Defaults[("UserDefaults")]
    macOS["macOS events<br/>wake · unlock · Space · display<br/>NSBackgroundActivityScheduler"] --> Events
```

| File | Responsibility |
|---|---|
| [`WallglobeApp.swift`](../Sources/Wallglobe/WallglobeApp.swift) | `@main` app; `AppDelegate` creates the store and the status item, registers the store for App Intents, owns the settings window (`SettingsWindow`) and shows the menu in a window when the running app is opened again |
| [`StatusItem.swift`](../Sources/Wallglobe/StatusItem.swift) | The menu bar item (`NSStatusItem`): icon and tooltip, the gallery panel with `MenuView` on click and when it closes, menu on right-click; *Settings…* hands over to the settings window |
| [`MenuPanel.swift`](../Sources/Wallglobe/MenuPanel.swift) | The gallery's own borderless, non-activating panel under the icon: popover material, sizes itself to the gallery, Esc closes it |
| [`SharePicker.swift`](../Sources/Wallglobe/SharePicker.swift) | The share picker shown from the gallery; holds the gallery open while it or the chosen service is up |
| [`DockIcon.swift`](../Sources/Wallglobe/DockIcon.swift), [`LoginItem.swift`](../Sources/Wallglobe/LoginItem.swift) | The Dock icon (activation policy; brings the settings window back after switching) and launch at login (`SMAppService`); the store gets both through `SystemHooks`, tests have stand-ins |
| [`FilePanels.swift`](../Sources/Wallglobe/FilePanels.swift) | The save and open panels (one at a time, brought to the front); the store gets them through `SystemHooks`, tests answer them |
| [`MenuView.swift`](../Sources/Wallglobe/MenuView.swift) | The SwiftUI views: `MenuView` (gallery: recent/favorites, preview, pager, actions; footer) with fixed layout sizes, and `SettingsView`, the settings window's grouped form. See [UI notes](#ui-notes) |
| [`WallpaperStore.swift`](../Sources/Wallglobe/WallpaperStore.swift) | Observable state for the UI and Shortcuts. Owns lists and settings, runs refreshes and rotations, makes the final decision about changing the desktop |
| [`ImageRepository.swift`](../Sources/Wallglobe/ImageRepository.swift) | The image folder and everything in it: access to it, downloads, dimmed variants, the record of Wallglobe's files and their cleanup. Hands out files as leases, see [Image files and their folder](#image-files-and-their-folder) |
| [`DesktopReconciler.swift`](../Sources/Wallglobe/DesktopReconciler.swift) | The only place that changes the desktop: what each display should show (`DesktopIntent`) and which pictures a trigger may replace, see [Spaces and displays](#spaces-and-displays) |
| [`GalleryState.swift`](../Sources/Wallglobe/GalleryState.swift) | Collection, cursor, selection outside the lists and restoration after loading |
| [`PreviewCache.swift`](../Sources/Wallglobe/PreviewCache.swift) | Decoded thumbnails, which to keep, failures and Spotlight preview download status |
| [`FeedSchedule.swift`](../Sources/Wallglobe/FeedSchedule.swift) | What a check has to do now: nothing, set the outstanding image or fetch the feed; the pause after failed attempts |
| [`RefreshQueue.swift`](../Sources/Wallglobe/RefreshQueue.swift) | One active check, merging waiting requests, cancellation and deferred network returns |
| [`ApplyArbiter.swift`](../Sources/Wallglobe/ApplyArbiter.swift) | Which wallpaper requests can still change the desktop and which manual choices count in place of the daily image |
| [`DownloadPool.swift`](../Sources/Wallglobe/DownloadPool.swift) | Shared transfers by image and size, foreground replacements, preview waiters and cancellation |
| [`FileActivity.swift`](../Sources/Wallglobe/FileActivity.swift) | Scoped path reservations, shared writers, deletion in progress and files published during a scan |
| [`SystemEvents.swift`](../Sources/Wallglobe/SystemEvents.swift) | Notification registrations, session state, network transitions, background schedules and coalescing display changes |
| [`ImageFileChecks.swift`](../Sources/Wallglobe/ImageFileChecks.swift) | Off-main probes of the cache, desktop paths and recorded files using snapshots |
| [`Retention.swift`](../Sources/Wallglobe/Retention.swift) | Calendar cutoffs and the read-only storage estimate |
| [`SystemHooks.swift`](../Sources/Wallglobe/SystemHooks.swift) | Provides the event sources, scheduler factory, login and Dock integration, file panels, opening URLs and revealing files in Finder |
| [`MenuBarSymbol.swift`](../Sources/Wallglobe/MenuBarSymbol.swift) | Symbols and localized labels for the menu bar item |
| [`TemporaryStore.swift`](../Sources/Wallglobe/TemporaryStore.swift) | Temporary stores, run locks and cleanup for snapshots and unbundled launches |
| [`Library.swift`](../Sources/Wallglobe/Library.swift) | `Library` and `OwnedFiles`: lists and file identities on disk. `Plan`: feed scheduling and history merging, cleanup, random picks, daily images per display and rotation due |
| [`Preferences.swift`](../Sources/Wallglobe/Preferences.swift) | Typed access to UserDefaults (injectable for tests) |
| [`WallpaperClient.swift`](../Sources/Wallglobe/WallpaperClient.swift) | Networking (host allowlist, redirect guard) and the `Bing` and `Spotlight` feed parsers; `WallpaperService` is the protocol the store uses |
| [`Wallpaper.swift`](../Sources/Wallglobe/Wallpaper.swift) | The source-independent `Wallpaper` model, file names, display date |
| [`Desktop.swift`](../Sources/Wallglobe/Desktop.swift) | Talking to macOS: the screens and their wallpapers, whose picture is shown, file ownership checks, thumbnail decoding |
| [`Dimming.swift`](../Sources/Wallglobe/Dimming.swift) | Light/dark HEIC for *Dim in Dark Mode* |
| [`Intents.swift`](../Sources/Wallglobe/Intents.swift) | Shortcuts actions and their suggested phrases |
| [`Snapshot.swift`](../Sources/Wallglobe/Snapshot.swift) | Debug builds only: captures the menu and the settings window as PNG files (`--snapshot <dir>`, optionally with local `--sample` images instead of the feed) for the README, on temporary settings and folders |
| [`Localizable.xcstrings`](../Resources/Localizable.xcstrings) | English and German texts (String Catalog) |

One target is enough for an app of this size. The boundary that matters is checked in CI instead: only the
files listed in [`.pre-commit-config.yaml`](../.pre-commit-config.yaml) may import AppKit or SwiftUI, so the
rules, lists, files and downloads stay free of UI code and can be tested without it.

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
        published: Date?
        uhdURL, hdURL: URL
        thumbnailURL: URL?
        hasSizes: Bool
        fileName(uhd) String
        displayDay: String
        isValid: Bool
    }
    class WallpaperStore {
        source, market, uhd, autoChange, …
        history: [Wallpaper]
        favorites: [Wallpaper]
        applied: Wallpaper?
        refresh(force, applyNewest, automatic)
        applyCurrent()
    }
    class GalleryState {
        collection: Collection
        index: Int
        outside: Wallpaper?
    }
    class PreviewCache {
        images: [id: NSImage]
    }
    Wallpaper --> Source
    WallpaperStore "1" o-- "0..12" Wallpaper : history
    WallpaperStore *-- GalleryState
    WallpaperStore *-- PreviewCache
    WallpaperStore ..> FeedSchedule : asks what is due
    WallpaperStore *-- RefreshQueue
    WallpaperStore *-- ApplyArbiter
    WallpaperStore *-- SystemEvents
    WallpaperStore *-- ImageRepository
    WallpaperStore ..> DesktopReconciler : sets the desktop through
    DesktopReconciler ..> DesktopIntent
    ImageRepository *-- DownloadPool
    ImageRepository *-- FileActivity
    ImageRepository *-- OwnedFiles
    ImageRepository ..> ImageLease : hands out
    ImageLease --> ImageFolder
    ImageFolder *-- FolderAccess
```

All of them live on the main actor, and none depends on `WallpaperStore`. They take values or operations;
`ImageRepository` asks the store for live settings, lists and screens through the protocol
`ImageRepositoryHost`. The store checks settings, lists and screens before acting on a result. Only the
store, `ImageRepository` and `PreviewCache` need observable state.

`GalleryState` works on the lists passed in by the store. An archive pick outside both lists leaves
the cursor in place so browsing returns to the previous image. `PreviewCache` checks the current
selection again after decoding. Closing the gallery releases all but the current thumbnail; the
store separately cancels a pending save and invalidates any share request.

- **`id`** identifies an image across launches: `bing-<asset id incl. market>` or `spotlight-<entityId>`.
- **`day`** is a calendar day (`yyyy-MM-dd`), not a `Date`. For Bing it is the *market's* day: the feed
  gives the start in UTC (`fullstartdate`, e.g. `202612082300` for de-DE), rounding it to the nearest
  UTC day yields the local day of the market (`2026-12-09`) whatever the Mac's time zone is. Spotlight
  images get the day they were fetched.
- **`published`** is the feed's start time (Bing only); 24 hours after the newest one Bing publishes
  the next image, which drives the [check schedule](#when-to-check).
- **File names** are `<day>_<source>_<name>-<hash>_<uhd|hd>.jpg`, e.g.
  `2026-12-09_bing_TempleApollo-1a2b3c4d_uhd.jpg`. The hash (FNV-1a of the full `id`) keeps images
  apart that share a name – the same title in another market, Spotlight images without a title. The
  size is part of the name, so an HD fallback never stands in for a later 4K download. Bing responses
  at the UHD URL are classified by their JPEG dimensions. If a recorded HD image from an earlier
  version already occupies the UHD name, an upgrade appends `4K` to the stem before the hash;
  the original is never overwritten or renamed. Spotlight offers a single size
  (`hasSizes == false`). The gallery reads the dimensions on disk, not the name.
- **`isValid`** checks everything that ends up in a file name or URL (day, name, image hosts, link).
  Feed entries *and* stored histories are filtered with it, so an edited history file can't point
  file names outside the folder or "Learn more" at a non-web URL.

## Feeds

| | Bing | Windows Spotlight |
|---|---|---|
| Endpoint | `www.bing.com/HPImageArchive.aspx?format=js&n=8&mkt=<market>` | `fd.api.iris.microsoft.com/v4/api/selection?placement=88000820&bcnt=4&country=<CC>&locale=<market>` |
| Images | `www.bing.com/th?id=<asset>_UHD.jpg` / `_1920x1080.jpg` / `_1280x768.jpg` (preview) | `res.public.onecdn.static.microsoft/…_3840x2160.jpg` |
| History | the last 8 days, replaced on each fetch (capped at 8) | 4 random images per fetch, merged, newest first, capped at 12 |
| New images | once a day at the market's midnight | whenever fetched (Wallglobe fetches once a day) |
| Parsing | `Bing.parse` | `Spotlight.parse`: each item is a JSON document *inside a string*, decoded twice |

Both parsers decode each entry on its own and drop the ones they can't use (wrong types, missing fields,
implausible dates, Bing entries starting more than 36 hours from now – one would postpone the next check
until then –, non-HTTPS or foreign image hosts, duplicates) instead of failing the whole feed. Texts are
made one line without control characters or direction overrides and limited to 500 characters *and*
2,000 bytes (one character can carry any number of combining marks). A
feed with no usable entry at all counts as a failed check, so the stored history is kept. "Learn more"
links are only kept if they are `https` (`WallpaperClient.webLink`).

Downloads go through `LimitedCollector`, a per-task `URLSessionDataDelegate`: it checks the allowlist and
status 200 on the response, rejects a declared length over the limit before any body arrives, counts
the received chunks and cancels the transfer as soon as the limit is exceeded (feeds 2 MB, images
30 MB). The end of a transfer (completion or cancellation) and the caller starting to wait may come in
either order; whichever comes second resumes the caller, exactly once. Images are then only accepted as complete JPEGs (EOI marker) of at most 10,000 px per side.

## Refresh and apply

### Triggers

```mermaid
flowchart TD
    Launch["App launch"] -->|"automatic · force only if no history"| R
    Wake["didWake · screensDidWake ·<br/>session active"] -->|"automatic"| R
    Sched["NSBackgroundActivityScheduler<br/>~hourly, 6 min tolerance, QoS utility<br/>(deferred if macOS asks)"] -->|"automatic"| R
    Net["network back<br/>(NWPathMonitor)"] -->|"automatic"| R
    Manual["Refresh now / Retry"] -->|"force"| R
    Feed["Source or region changed"] -->|"cancel running · force · applyNewest"| R
    Auto["Auto-change switched on"] -->|"force · applyNewest"| R
    Sleep["willSleep · screensDidSleep ·<br/>session inactive"] --> Pause["pause: cancel automatic refresh<br/>and automatic downloads,<br/>no automatic work until back"]

    R{"retry unsaved lists · refresh(force, applyNewest, automatic)"} -->|"automatic and (paused or not due)"| Skip["no feed request"]
    R -->|"another refresh running"| Pending["remember as pending<br/>(merged flags), run afterwards"]
    R --> Due{"forced or due?<br/>(including retry delay)"}
    Due -->|no| Skip
    Due -->|"automatic, only the image is pending"| NewQ
    Due -->|"feed due or explicitly requested"| Fetch["fetch feed<br/>(automatic: background session,<br/>doesn't wait for a network, quiet)"]
    Fetch -->|"no usable entries"| Fail["failed check: history kept"]
    Fetch --> Merge["merge history · save JSON only if changed · keep selection"]
    Merge --> NewQ{"auto-change on and<br/>(applyNewest or newest ≠ autoAppliedID)?"}
    NewQ -->|no| Done["done"]
    NewQ -->|yes| Apply["apply(newest, automatic)"]
    Apply -->|"applied"| Mark["autoAppliedID = newest"]
    Apply -->|"successful manual choice for all screens"| Mark2["autoAppliedID = newest<br/>(the user's choice wins)"]
    Apply -->|"failed / feed changed / auto-change off"| Retry["autoAppliedID unchanged →<br/>retried on the next due check"]
```

**Overlapping checks.** `RefreshQueue` combines requests arriving during a check into one successor.
Any caller can force it; it stays automatic only if all callers asked for an automatic check. The
latest explicit `applyNewest` request supplies the marker for the last successful manual pick.
Callers share the result. A shortcut can withdraw from a cancellation handler off the main actor,
so joining and leaving update the caller count under the same lock. The last caller to withdraw
cancels the task outside the lock, even during a subsequent rotation. A new caller never revives
an abandoned request. The store runs the fetch and acts on the queue's next step.
An accepted successor still drains the queue if the first check made another fetch unnecessary.
This preserves deferred network events, due rotation and favorite downloads. The active request's
identity, not the feed generation, determines who may clear the loading indicator after cancellation.

**The daily image and a user's choice.** `autoAppliedID` remembers a daily image already handled,
including a pending one superseded by a successful manual choice for all displays. A failed choice
leaves the daily image pending. An automatic retry does not fetch a different Spotlight batch when
only the image is outstanding. If the loaded history disagrees with `checkedImageID`, the feed needs
a fresh check instead. *Set Image of the Day* waits for an active check or requests an overdue feed.
With an available history, feed requests do not wait for connectivity. Neither shortcut waits for
unrelated favorite downloads. The daily image is selected only from already published images.
*Check for New Images* returns the result of the corresponding feed request, not a shared error label
that a later rotation may clear.

### When to check

`FeedSchedule` is a value made from the history, the settings, the recorded checks and the current
time. Launch, scheduler, wake, network return and the user's checks all ask it for one step (tested in
`FeedScheduleTests`):

| | Newest image set, or not wanted | Newest image outstanding |
|---|---|---|
| **Feed not due** | nothing | set the image; a check by the user fetches |
| **Feed due** | fetch | fetch |

A forced check fetches where the table says *nothing* and ignores the pause after an attempt; any
other check does nothing during that pause. The feed is also due when the loaded history isn't the
one last checked, or when an image is outstanding and no check was recorded.

`Plan.nextPublication` and `Plan.isFeedDue` use the same instant (tested in `SchedulingTests`).
For Bing the next publication is the earlier of the last published start plus 24 hours and the
next plausible future start.

| Source | Due when |
|---|---|
| Bing | never checked; or the clock was set back; or now ≥ *next publication* and either there was no check since then or the last one is ≥ 30 min ago. Without a publication time: hourly. |
| Spotlight | never checked, the clock was set back or the last check was on another day |

So a Mac that is in use checks Bing once shortly after midnight in the chosen region (the next
scheduler run, wake or unlock after that time) and, if the image is late, every 30 minutes until it is
there: one or two feed requests a day. A check that isn't due can still retry unsaved lists locally.

`FeedBackoff` starts with the usual 10-minute pause. After successive failed feed requests the
minimum interval doubles to 20, 40, 80, 160 and then 300 minutes, plus 0–20% jitter on those longer
pauses. Only the existing scheduler and system events trigger checks. A successful fetch, a feed
change or restarting clears the extra delay. Manual checks bypass it.

### Sleep

`SystemEvents` tracks system sleep, display sleep and an inactive user session independently.
Notifications update `DesktopSession` before calling the store. Each schedule has an identity:
an already queued callback from a replaced schedule finishes without running its work. Stopping
removes each observer from its own notification center, invalidates the schedules and cancels
the network listener and any pending reapplication.

Wallglobe never takes a power assertion, never schedules a wake and has no timers. The scheduler is
`NSBackgroundActivityScheduler`, which runs work when it suits the system and is skipped while the Mac
sleeps; the callback returns `.deferred` when `shouldDefer` is set and `.finished` right away while the
screens sleep (waking up triggers a check anyway). When the Mac goes to sleep, the
screens sleep or the session becomes inactive (fast user switching), `pauseAutomaticWork()` cancels a
running automatic refresh and the downloads it started; a refresh the user asked for that waited behind
it runs right away, except while another user is active. The three conditions are tracked separately;
automatic checks and re-applying resume only once none of them holds any more (screens waking up while
another user is active resume nothing). On return the store reads the displays and their current
images before rotating: sleep can interrupt a pending display update. User-initiated downloads
continue, and pausing a check does not make a manual choice belong to a different feed. A new image
whose automatic download failed or was cancelled counts as due, so it is retried at the next
opportunity (at most every 10 minutes) instead of the next day.

Background requests – including the check at launch – use a second `URLSession` that doesn't wait for
connectivity (`waitsForConnectivity = false`, at most 60 s per request): without a usable network they
fail at once, so nothing holds `refreshing` or `applying` (which would block *Set as Wallpaper*) while
waiting. Network errors there are not shown (`WallpaperClient.isTransient`). A check that failed because
there was no usable network (`WallpaperClient.isOffline`) reached no server: it doesn't count as an
attempt, doesn't start the 10-minute pause and is retried as soon as an `NWPathMonitor` reports a
network back (right after wake it often isn't there yet), or at the next wake or scheduler run. When the
network is also one background downloads may use (not constrained, not expensive), missing favorites are
fetched, too, and a new image that still has to be set skips the 10-minute pause; while the session is
inactive nothing happens. If a refresh is still running
then (the offline attempt may not have failed yet), the event is remembered and handled once it has
ended.
Automatic image downloads set `allowsConstrainedNetworkAccess` and `allowsExpensiveNetworkAccess` to
`false` (Low Data Mode, hotspot, cellular) and fail as offline there; the few-KB feeds and everything the
user asks for are not restricted. User-initiated downloads and manual checks without a history
can wait for a network (up to 5 minutes). The UHD → HD
fallback only happens when UHD is missing or unusable, never on network errors.

### Applying an image

```mermaid
sequenceDiagram
    autonumber
    participant UI as MenuView
    participant S as WallpaperStore
    participant A as ApplyArbiter
    participant R as ImageRepository
    participant C as WallpaperClient
    participant FS as Image folder
    participant D as Desktop / NSWorkspace

    UI->>S: applyCurrent()
    S->>A: begin(target, reason, generation)
    A-->>S: request
    S->>R: prepare(wallpapers, request)
    R->>R: downloaded already? (UHD satisfies HD, not vice versa)
    alt not cached
        R->>C: download(wallpaper, uhd)
        C->>C: GET UHD (size-limited) → complete JPEG?
        C-->>C: fallback GET HD (only if sizes differ, not after cancellation)
        C-->>R: data, gotUHD
        R->>FS: write .partial (off the main actor)
        R->>R: record path + file identity (volume UUID, file number, creation time) of the .partial in owned-files.json (flushed to disk)
        R->>FS: rename without replacing (RENAME_EXCL) → <day>_<source>_<name>-<hash>_<uhd|hd>.jpg (keeps the identity); on exFAT/FAT a copy into a new O_EXCL file, recorded once flushed
    end
    R->>A: is the request still wanted? (after each download)
    opt Dim in Dark Mode
        R->>FS: <name>_dim.heic (original + 35 % darker, tagged apple_desktop:apr)
    end
    R->>A: is the request still wanted?
    opt another folder is in use by now
        R->>FS: copy what is downloaded to the new folder, then look for the files again
    end
    R-->>S: leases of the originals and their variants, all from the folder in use
    S->>D: through DesktopReconciler, per screen: one image everywhere, or one per screen (continue on errors)
    S->>A: recordChange if any screen succeeded
    S->>S: change the DesktopIntent for the screens that succeeded · appliedID (main screen), appliedFiles (last 16) · shownWallpapers · cleanUp()
    S->>A: finish(request) even on early exit
```

Each manual action claims its target before queueing work or waiting for a feed or folder listing.
The same request covers an offline fallback, so it cannot overtake a newer choice. A rotation
triggered by a refresh checks that the refresh is still wanted before changing the desktop.

All files of one `apply` come from the same folder. If the folder changes while they are downloaded or
dimmed, the request stays valid and `ImageRepository.prepare` gets them again in the new folder; what is downloaded
already is copied along, so a choice also survives without a network. A rotation still listing the
folder at that moment is dropped instead: it chose from files that may not be in the new one.

`apply` takes a list of images: one for every screen, or one per screen in screen order (main screen
first) for *Different image on each display* – the image of the day on the main screen and the days
before on the others, or distinct random picks for rotation. *Set as Wallpaper* can also target a
single screen; per-screen choices are kept in `screenFiles` (display UUID → path). The display menu
lists `WallpaperStore.displays`, which is updated when displays change; the chosen display is looked up
again by its display number right before applying (identical monitors may swap keys when rearranged), and
its key is only used to remember the choice.

`DownloadPool` shares a transfer by image ID and requested size. A foreground request replaces a
background transfer, which cannot use Low Data Mode and does not wait for connectivity. All waiting
callers move to the replacement immediately; the old transfer cannot clear its entry. Each caller
can stop waiting without blocking on the network or cancelling a transfer still needed by another
caller. When the last one leaves, the pool removes the entry before stopping the task.
`ApplyArbiter` cancels only the displaced request's wait, not a transfer another display or a
favorite still needs. `PreviewCache` tracks the worker for images without a thumbnail, so a
reopened gallery still sees progress after its previous caller left.

File writes and
reads of whole images run off the main actor (`Desktop.writePartial`, `Desktop.publish`, `Desktop.read`,
`Desktop.copy`, `Desktop.thumbnail`). A file is recorded as Wallglobe's *before* it is renamed into place,
so a crash in between leaves no unrecorded file: the record (`OwnedFiles`, `owned-files.json` in Application
Support) is written atomically and flushed with `F_FULLFSYNC` (`fsync` where that isn't supported) before
the rename; if it can't be written, the file doesn't get its name. Writes of the same file at once (a dimmed
variant for two applies) share the first writer's result; if an earlier writer put the file there, that
counts as success when it is the file Wallglobe recorded.

### Image files and their folder

`ImageRepository` hands out every image as an `ImageLease`: the file's URL together with the folder it was
found in. As long as someone keeps the lease,

- the cleanup leaves the file alone, and
- the folder stays readable, even if another one was chosen meanwhile.

A folder change replaces the `ImageFolder` object, also when the same folder is chosen again. That makes
earlier leases *outdated*: their files can still be read and copied, but are no longer put on the desktop.
`ImageRepository.isCurrent` compares the two objects and is the only place that decides this.

```mermaid
stateDiagram-v2
    [*] --> InUse: image found or downloaded
    InUse --> Outdated: another folder is in use
    InUse --> Released: nobody keeps the lease
    Outdated --> Released: nobody keeps the lease
    Released --> [*]
    note right of InUse
        may be put on the desktop
        cleanup keeps the file
    end note
    note right of Outdated
        may only be read or copied
        its folder stays readable
    end note
```

Access to a chosen folder (`FolderAccess`) starts when the folder is opened and stops when neither the
repository nor a lease refers to it anymore. No code has to remember to stop it. After `stop` the
repository keeps the access, because pending writes may still need it.

### Spaces and displays

macOS only lets apps set the wallpaper of the *active* Space of each screen; there is no public API
for all Spaces. Wallglobe therefore re-applies the current image when the active Space changes or
displays are (re)connected – after the events have settled for 0.5 s (they come in bursts), only
while *New image of the day* or rotation is on and the session is active, and only over wallpapers it
may replace. Each screen gets what `DesktopIntent` holds for it: its entry in `screenFiles`, or `appliedPath`.

There are two kinds of triggers. One brings a new image and changes the intent; the other only brings the
desktop in line with the intent and has to respect pictures of others:

```mermaid
flowchart LR
    New["manual choice ·<br/>daily image · rotation"] --> Prep["get the files<br/>(ImageRepository)"]
    Prep --> Wanted{"still wanted?<br/>(ApplyArbiter)"}
    Wanted -->|no| Drop["nothing changes"]
    Wanted -->|yes| SetNew["set, whatever is shown"]
    SetNew --> Intent["change the intent for the<br/>screens that show their image"]
    Old["Space or display visible ·<br/>dimming · folder change"] --> Read["read the intent and<br/>what each screen shows"]
    Read --> May{"may it be replaced?<br/>(table below)"}
    May -->|no| Keep["leave it alone"]
    May -->|yes| SetOld["set"]
```

`DesktopReconciler` is the only place that changes the desktop. `Desktop.kind` tells whose picture a screen
shows. For Spaces, displays and dimming, `DesktopReconciler.Trigger` decides whether it may be replaced:

| Trigger | Wallglobe's own | macOS default or gone | someone else's | can't be read |
|---|---|---|---|---|
| Manual choice, daily image, rotation | replace | replace | replace | replace |
| Space or display became visible | replace | replace | keep | keep |
| *Dim in Dark Mode* switched | swap for its variant | swap if it was Wallglobe's | keep | keep |
| Image folder changed | swap for the same image in the new folder | swap if it was Wallglobe's | keep | keep |

Switching dimming also swaps the files in the intent (`swapVariants`), so that Spaces shown later get the
right variant. A folder change works the same way: the images on screen are looked up before the change,
prepared together in the new folder, and set only on screens that still show what they showed before
(`set(where:)`). An image that can't be had doesn't keep the other displays from moving, and a display
connected meanwhile keeps its picture.

A new image changes the intent only for screens that really show it, so a failed choice leaves the previous
intent in place. A choice for all displays (`showEverywhere`) also sets what displays without an entry get, if
the main display shows it. A choice for one display (`show`) leaves the others and that fallback alone.

For a Space or display that became visible:

```mermaid
flowchart LR
    E["activeSpaceDidChange /<br/>didChangeScreenParameters"] --> D["wait 0.5 s<br/>(coalesce bursts)"] --> A{"daily image or rotation on,<br/>session active, file exists?"}
    A -->|no| X["do nothing"]
    A -->|yes| P["for each screen"] --> Q{"current wallpaper"}
    Q -->|"can't be read (nil)"| Keep
    Q -->|"macOS default desktop<br/>/System/Library/CoreServices/DefaultDesktop.heic,<br/>/System/Library/Wallpapers/.default/…"| Set["set Wallglobe image"]
    Q -->|"file definitely gone<br/>(lstat → ENOENT, nearest folder<br/>there – links resolved – and<br/>not under /Volumes or on autofs)"| Set
    Q -->|"Wallglobe-named file<br/>in a Wallglobe folder"| Set
    Q -->|"anything else: own pictures, Apple pictures<br/>picked by the user, files the sandbox can't read"| Keep["keep"]
```

Inside the sandbox, `FileManager.fileExists` also returns `false` for files the app may not read
(Downloads, Desktop, iCloud …); only `ENOENT` from `lstat` counts as "gone", and only if the nearest folder
that is still there (links resolved) is neither on autofs nor under `/Volumes`: drives there come and go, an
unmounted share may leave an empty mount folder behind, and another drive of the same name may be mounted
in its place. A screen whose wallpaper
can't be read at all is left alone. Setting an image explicitly (*Set as Wallpaper*, the daily image,
rotation) replaces whatever is shown.

### Rotation and random images

With rotation on, a second `NSBackgroundActivityScheduler` runs at the chosen interval (1–12 hours,
a tenth of it as tolerance, so macOS can batch it with other work). It applies only when
`Plan.isRotationDue` (at least 85 % of the interval since `lastRotation`), while the session is active,
and picks at random from the chosen pool – avoiding what is on screen. Pools: the recent images (may
download, like automatic downloads not on constrained or expensive networks), the favorites, or
everything downloaded (the archive entries whose file exists). A new image of the day resets the
interval, so it stays up for a full period. *Random wallpaper* (menu, right-click, Shortcuts) picks from
the downloaded images and the current source's images of the last 30 days (downloading one if needed);
without a network it falls back to a downloaded one.

### Dimming in Dark Mode

macOS has light/dark wallpapers built in: a HEIC file with two images and the XMP property
`apple_desktop:apr` (a base64 property list `{l: 0, d: 1}`) – the same as in Apple's
`Sonoma.heic`. With *Dim in Dark Mode* on, Wallglobe writes such a file next to the JPEG (original +
a 35 % darker copy, about 0.7 s once per image) and sets it instead; macOS switches with the appearance,
also on the lock screen and without Wallglobe running. Turning the option on or off swaps Wallglobe's
images on the screens for their counterpart.

### Shortcuts

`Intents.swift` defines `AppIntent`s that run in the app process and use the same store (registered
with `AppDependencyManager`). macOS only lists them if the bundle contains
`Contents/Resources/Metadata.appintents`, which Xcode extracts at build time; `scripts/build.sh` runs
the same `appintentsmetadataprocessor` on the constant values Swift Build writes (`.swiftconstvalues`)
and fails if the actions are missing.

## Concurrency

The target is compiled with Swift 6 and `defaultIsolation(MainActor.self)`: everything runs on the
main actor unless marked otherwise. Work that must not block the UI is explicitly off the main actor:

- **Networking** – `WallpaperClient.fetch`, `download`, `getImage` and `get` are `@concurrent`; the
  transfer itself runs in `URLSession`, cancellation is forwarded with `withTaskCancellationHandler`.
- **Files and images** – `Desktop.writePartial`, `publish`, `read`, `copy`, `thumbnail` and `fileNames`
  (the folder listing for *Downloaded images*, rotation and random picks) are `@concurrent`; so are the
  cleanup's scan of the recorded files and stored histories, whose result is checked again on the main
  actor, and the deletion itself (`Desktop.removeOwnFiles`), during which downloads and writes wait.
  `Library` writes its JSON files on a serial background queue, flushed to the drive before they replace
  the old file (`DurableFile`, like the record of owned files; `F_FULLFSYNC`, `fsync` where that isn't
  supported) – an atomic write alone may leave an empty file after a power loss, and empty favorites would
  let the cleanup delete their images. A failed save is shown (`saveWarning`) until that list is saved
  again – the current history, the favorites and the archive are written again with each check (due or not,
  online or not; `saveUnsavedLists`); temporary files an interrupted save left behind are removed at launch once they are older than 10
  minutes. Reads wait for pending writes. The initial history, all histories for archive migration,
  a switched feed's history and any history reread on a save retry load off the main actor.
  Switching feeds cancels the previous read. A refresh waits for the saved history before it merges
  any incoming images. Shortcuts also wait for any pending startup or history read.
  `OwnedFiles` flushes its record on a queue of its own, in the order of the changes, so library reads
  never wait for a flush. The UI reads no files while drawing (e.g. whether a Spotlight preview needs a download
  is found when the preview is loaded). The file checks that could hang on a network drive whose server
  is gone are made off the main actor, too: re-applying on a Space switch or display change (whether the
  stored images are still Wallglobe's and what the screens show may be replaced), looking for a preview's
  file when the menu opens, finding favorites to download and the file for Shortcuts, whether an image is
  downloaded already (`ImageRepository.image`, also for the HD fallback), what is at an image's name before and
  after downloading it (`download`: missing, usable – then it is used without the network, e.g. when
  another request published it meanwhile – or blocking) and the files copied to a new folder. All of them
  use `ImageFileChecks`. `FileActivity.withReservation` waits for any deletion to end, then counts
  reservations for the canonical paths without suspending in between. Cleanup skips those paths until
  the last lookup returns (for copying to a new folder: until the source is read). Writers register
  before waiting for deletion. A file published after a cleanup scan started is excluded from that
  scan, not from an independent storage estimate. If the folder changed meanwhile
  (chosen, reset, recovered or lost), the result is `stale`: a cache lookup counts it as
  not downloaded, and a finished download looks at its name in the current folder again before writing.
  A download given up meanwhile (sleep, a preview whose menu closed) reports and writes nothing.
  Still on the main actor: switching *Dim in Dark Mode* (which images on screen are Wallglobe's) and, when
  publishing finds its name taken, whether that file is the one Wallglobe recorded.
- **Parsers and the client** are `nonisolated` value types (`Sendable`); pure helpers in `Desktop`
  are `nonisolated`.

The main actor serialises code *between* suspension points, not across them. These checks guard
against stale results after an `await`:

| Guard | Changes when | Checked after `await` in | Prevents |
|---|---|---|---|
| `GalleryState.revision` | browsing, focusing a picture or switching collections | startup and saving a copy | restoring an old cursor or opening a save panel for an earlier choice |
| `generation` | source or region changes | `runRefresh`, automatic `apply` | results of the old feed overwriting the new one |
| `ApplyArbiter.isCurrent` and `canReapply` | a request claims a target | preparing the choice, applying and reapplying | a slow request replacing a newer choice; picks on different displays are independent until a request for all displays supersedes them |
| `ApplyArbiter.canRotate`, `lastRotation` | rotation settings change or an image is requested or applied | rotation, after the folder listing | a rotation for old settings, or twice in one interval |
| `ImageRepository.isCurrent` | the effective folder changes (chosen, reset, recovered or lost) | file lookups and publishing, the folder listing for rotation, preparing the files in `apply`, dimming, moving images to a new folder | a lookup, a rotation or the desktop using the folder in use before; an earlier folder change re-applying its images |
| `ApplyArbiter.canMoveWallpapers` | a manual choice is pending or a request other than a folder move changes the desktop | moving images to a new folder | a folder move undoing a choice, even one already underway when the folder changed |
| `dimmingRevision` | *Dim in Dark Mode* switched | after making the variants | an earlier switch's bookkeeping |
| `RefreshQueue` request identity | a check starts, finishes or is cancelled | `RefreshQueue.finish` | a late completion clearing the next check |

`refreshing` and `applying` (a counter) are separate, so *Set as Wallpaper* stays usable while a
background check runs, and overlapping operations can't clear each other's flag. `settingDesktop` counts the
applies past their download. A folder change waits for manual choices still being prepared as well
as running applies (`noApplyRunning`). A successful change wins; a failed choice leaves the old
image to move. Switching *Dim in Dark Mode* only waits for those past their download (one still
downloading makes the variant for the new setting itself) and then swaps the recorded paths that are still
current. Before each move, and again right before it sets the desktop, the screen has to show the picture it
showed when the folder changed.

## Invariants

The rules every change has to keep, whatever part of the app it touches. A review finding that matters breaks
one of them. Test names are functions in `Tests/WallglobeTests`.

| Rule | Why | Enforced in | Tests |
|---|---|---|---|
| **Pictures of others:** a folder move, `reapply()` and dimming leave a picture someone else set alone; a manual choice, the daily image and rotation replace it | Wallglobe doesn't own the desktop: System Settings and other apps change it, too | `DesktopReconciler.set(where:)`, `DesktopReconciler.Trigger` | `aPictureSetInSystemSettingsDuringAFolderChangeStays`, `aPictureSetInSystemSettingsWhileAMoveDownloadsStays`, `newSpacesAndDisplaysGetTheImageButUserPicturesStay`, `aRotationYieldsToAChoiceButNotToAPictureSetBySomeoneElse` |
| **Spaces:** a Space that can't be observed is never assumed to show anything in particular | macOS only tells the picture of the active Space | `DesktopReconciler.showOnNewlyVisible`, `Desktop.kind` | `theTriggerDecidesWhatMayBeReplaced`, `aPictureThatChangedDuringTheChecksStays`, `picturesAreOwnVacantOrChosenByTheUser`, `aLinkToADriveThatIsntThereKeepsThePicture` |
| **Displays:** a change for one display doesn't alter another | per-display choices and folder moves overlap | `ApplyArbiter.Target`, `screenFiles` | `completingAnOlderPickCannotClearItsReplacementOrAnotherDisplay`, `aDisplayConnectedWhileAMoveDownloadsKeepsItsPicture` |
| **Superseded requests:** a request that was replaced is never applied; its download may still finish for others waiting for it | what the user wants and what is being transferred have separate lifetimes | `ApplyArbiter.begin`, `Request.waitForFile`, `DownloadPool` | `preparingANewChoiceAlreadySupersedesAnOlderDownload`, `aCancelledCallerLeavesImmediatelyWithoutStoppingTheOtherWaiter` |
| **User first:** a user's choice wins over automatic work | it is what the user asked for | `ApplyArbiter.userIsChoosing`, `canRotate`, `allowsDaily` | `theUsersChoiceWinsOverASlowImageOfTheDay`, `sleepingDuringAnAutomaticCheckDoesNotUndoAManualPick`, `aRotationYieldsToAChoiceButNotToAPictureSetBySomeoneElse` |
| **Automatic changes** need an active session and the settings they started with | sleep, user switching and changed settings end their reason | `ApplyArbiter.isCurrent`, `stillWanted` | `automaticRequestsRequireAnActiveSessionAndCurrentSettings`, `sleepingDuringTheInitialCacheLookupStartsNoRotationDownload`, `aRotationForOldSettingsIsDropped` |
| **One folder:** what was read from a folder before an `await` is used only while it is still the folder in use | the folder can change or disappear meanwhile | `ImageRepository.isCurrent`, `prepare` | `aDownloadLandsInTheFolderChosenMeanwhile`, `aLookupWaitingForDeletionDoesNotUseThePreviousFolder`, `noScreenGetsAFileFromTheFolderInUseBefore`, `aChoiceBeingDimmedWhileTheFolderChangesIsSetFromTheNewOne`, `aRotationThatListedTheFolderInUseBeforeIsDropped`, `aFileHandedOutBeforeAFolderChangeIsOutdated`, `aDimmingSwitchDuringAFolderChangeRemembersNoFileInTheOldFolder` |
| **Dimming:** only the last switch changes the desktop | quick switches overlap | `dimmingRevision` | `onlyTheLastOfSeveralQuickDimmingSwitchesCounts`, `switchingDimmingWhileAnImageIsSetOnOneDisplayRecordsBoth` |
| **Deletion:** only recorded files that are provably Wallglobe's and not in use are deleted, never through a link or a folder in their place | they lie among the user's own files | `removableFiles`, `FileActivity.withDeletion`, `Desktop.removeOwnFiles` | `RetentionTests`, `cleanupKeepsFavoritesShownAndReplacedFiles`, `onlyTheRecordedFileIsDeletedNeverAFolderInItsPlace`, `aFileOnAnotherDriveWithTheSameNameIsKept` |
| **No deletion on an incomplete picture:** not while a list is unreadable or an image is being set | either could name the file | `removableFiles`, `runCleanUp` | `aListSetAsideByTheCleanupKeepsItsImages`, `anUnreadableSetAsideCopyStopsTheCleanup`, `cleanupKeepsTheFileOfAnImageThatIsBeingSet` |
| **Existing data survives a failure:** a failed or interrupted write leaves the file it would have replaced as it was | full disks, crashes and drives that are pulled | `DurableFile`, `Desktop.writePartial`, `Desktop.publish`, lists set aside instead of overwritten | `anOversizedSaveLeavesTheLastReadableFavoritesIntact`, `aDamagedFavoritesFileKeepsTheFavoriteImages`, `aRecordThatCantBeReadIsNeverOverwritten`, `aFileDoesNotGetItsNameIfItsRecordCantBeSaved` |
| **Folder access:** each security-scoped access that is started is stopped exactly once, never while in use | leaked or lost access | `FolderAccess`, `ImageLease` | `FolderAccessTests` |
| **Quitting:** whatever writes is stopped before the pending writes are drained | nothing may be written afterwards | `stop`, `FileActivity.close` | `aWriterCanBeJoinedDuringShutdownButNotRestarted`, `quitDrainsTheFinalRecordOfACopy` |

### If the app is interrupted

`publishOwned` records a file's identity first and gives it its final name second. On exFAT and FAT the final
file is a copy, whose own identity is recorded third. Whatever is cut off in between, a file can stay behind,
but none is deleted by mistake:

| Interrupted | State at the next launch | Tests |
|---|---|---|
| while the `.partial` file is written | it is never used as an image and removed at launch once it is older than 10 minutes | `onlyLeftoverTemporaryFilesAreRemoved`, `temporaryFilesOfInterruptedSavesAreRemovedLater` |
| recorded, but not yet renamed | a record without a file: the next cleanup forgets it, the `.partial` is removed as above | `aRecordWithoutItsFileIsForgottenAndNothingDeleted` |
| while copying (exFAT, FAT) | an incomplete file under the final name: neither used nor deleted, the menu names it | `aHalfWrittenFileIsNeitherUsedNorDeleted` |
| copied, but the copy not yet recorded (exFAT, FAT) | the complete image is used; the record doesn't match, so it is forgotten and the file is never deleted | `aRecordWithoutItsFileIsForgottenAndNothingDeleted` |
| during the cleanup | what is left in `.wallglobe-trash` is put back, nothing in it is deleted | `leftoversInTheTrashArePutBackNeverDeleted`, `leftoversInTheTrashArePutBackByCopying` |
| while quitting | writers are stopped and the final records are drained | `quitDrainsTheFinalRecordOfACopy` |

### Refreshing

`RefreshQueue` runs one check at a time. Its phase is the only record of what the check is doing; the
progress in the menu follows *working*:

```mermaid
stateDiagram-v2
    [*] --> idle
    idle --> deciding: check requested
    deciding --> working: feed due or image outstanding
    deciding --> idle: nothing due
    working --> idle: finished
    deciding --> idle: cancelled (sleep, new feed, quit)
    working --> idle: cancelled (sleep, new feed, quit)
    idle --> deciding: a request was waiting
```

- Requests made meanwhile join it. They keep their callers and the most recent explicit choice.
- A cancelled caller leaves right away, without stopping work others still wait for.
- Cancelling the last caller stops the work, including a rotation that would have followed.
- Sleep and switching to another user stop an automatic check, not a running one the user asked for. A user's check
  waiting behind the automatic one starts right away on sleep and is dropped when switching users.

Tests: `RefreshQueueTests`, `cancellingTheLastShortcutReleasesTheMenuBeforeTheTransferReturns`,
`aCancelledRefreshShortcutCannotStartAnAutomaticApply`, `aRefreshCancelledDuringItsRotationCannotChangeTheDesktop`.

## Storage

```mermaid
flowchart TB
    subgraph Real["Real home (via getpwuid – the sandbox redirects NSHomeDirectory)"]
        Pics["~/Pictures/Wallglobe/<br/>2026-12-10_bing_CheshireDeer-1a2b3c4d_uhd.jpg …"]
    end
    subgraph Container["~/Library/Containers/io.github.spielkind.wallglobe/Data/Library"]
        Hist["Application Support/Wallglobe/<br/>bing-de-DE.json · spotlight-de-DE.json …<br/>favorites.json · archive.json · owned-files.json"]
        Prefs["Preferences/io.github.spielkind.wallglobe.plist"]
    end
    Custom["Custom folder<br/>(security-scoped bookmark)"]
```

| Data | Where | Notes |
|---|---|---|
| Images | `~/Pictures/Wallglobe` (entitlement `assets.pictures.read-write`) or a folder chosen in an open panel | the bookmark (`folderBookmark`) is resolved at launch (without UI and without mounting volumes) and refreshed when stale. A folder at the same path on another drive is refused: the volume UUID stored in the bookmark has to match (volumes without one are accepted). If it fails the app falls back to the default, says so and tries again when a volume is mounted or the Mac wakes up. Each security scope that is started is stopped exactly once, never while it is the folder in use |
| History | `Application Support/Wallglobe/<source>-<market>.json` in the container | one file per feed, so switching region shows the right cached images offline. A list file that exists but can't be read (permissions, I/O) is never overwritten: saving it is refused until it can be read again; one that isn't valid JSON (or larger than 8 MB) is set aside as `.broken-<time>`, one with entries that can't be decoded is copied there (unless an identical copy exists; names are `.broken-<time>-<UUID>`, never taken). Of the copies of a file, 3 are kept: the one just made – never pruned, whatever the clock or the names say – and the most recently created others; a copy counts as made only if it is still there after pruning. If that copy can't be written, the list isn't saved – like a file that can't be read – until a later read keeps the copy (the current history and the archive are read again with each check while they couldn't be saved), so its broken entries aren't lost. Bing histories keep at most 8 images (what the feed serves, also when an older, longer history is read), Spotlight's 12; entries this version doesn't accept stay in the file |
| Favorites | `Application Support/Wallglobe/favorites.json` | newest first; downloaded when added. Entries this version doesn't accept (e.g. an image host that is no longer allowed) stay in the file when it is saved and keep their images, without being shown. If the file couldn't be read, a change reads it again first (off the main thread) and is made to what it holds; while it stays unreadable the change is refused with an error. Quitting waits for such changes (up to 5 s) |
| Archive | `Application Support/Wallglobe/archive.json` | up to 2,000 images, including additions held in memory during read failures and merged on retry. Keeps titles for rotation and random picks; not a history – it doesn't protect files from cleanup |
| Settings | UserDefaults: `source`, `market`, `uhd`, `autoChange`, `rotation`, `rotationPool`, `perDisplay`, `dimInDarkMode`, `retention`, `showDockIcon`, `menuBarSymbol`, `folderBookmark` | all read through `Preferences`; `keepArchive` migrates to `always` or `current`, unknown durations fall back to `always` |
| State | UserDefaults: `appliedID`, `appliedPath`, `screenFiles`, `appliedFiles`, `autoAppliedID`, `checkedImageID`, `lastCheck`, `feedChecks`, `lastAttempt`, `lastRotation` | `lastCheck`/`lastAttempt` schedule the current feed. `appliedPath` (the fallback) and `screenFiles` (display UUID → path) are the `DesktopIntent`; who chose an image and when is not stored per display, because no rule depends on it. `feedChecks` keeps each region and source's last successful check for display. |
| Owned files | `Application Support/Wallglobe/owned-files.json` | path → file identity of every file Wallglobe wrote, flushed to disk before each gets its final name. Taken over once from the UserDefaults key `ownedFiles` of earlier versions. Unreadable: never overwritten, changes (and so new files) are refused and nothing is deleted until it can be read again; not valid JSON: set aside as `.broken-<time>` |
| Previews | memory only | 800 px thumbnails of the current image and its neighbours; when the menu closes all but the current one are released |

**Storage preview** counts matching, accessible recorded files (including variants) and their logical byte
sizes across download locations. It does not create backups, move unreadable lists, or remove files.
Changing the rule checks the set of paths and identities again. A different set needs confirmation
even if the count is unchanged. The first cleanup scans independently and cannot expand that set.
During removal each file gets another check of the current desktop and the protection revision.
If a history, favorite, drive or Space changes, the old batch stops.
For a duration, only images with a valid date in the file name strictly before the local calendar
cutoff qualify. The current day minus 1, 3 or 12 months defines that cutoff. *Only current images*
has no minimum age. Encoded JSON must fit the same 8 MB limit used on read. A failed final record
of a published copy stays in memory for the next check. Quitting gives pending favorites reads up to
five seconds. `FileActivity.close()` rejects new writes and deletions but keeps existing writers
joinable. The store drains those writers and flushes both write queues before quitting.

**Cleanup** (only when retention isn't *Always*; after applying or a history or policy change)
deletes nothing but files recorded in `owned-files.json` when Wallglobe wrote them – and only if the file at
that path still has the recorded identity (`<volume UUID>/<file number>/<creation time>`, all taken from one
open descriptor, so a file the user put there later is never touched – also not on another drive mounted at
the same place, where device and file numbers repeat; a volume without a readable UUID gives an "unknown"
identity that never allows a deletion), is a regular file with Wallglobe's naming scheme (including the `_dim.heic` variants), is in
no history of any feed and not a favorite, isn't shown on a screen now and isn't one of the last 16
applied images (inactive Spaces may still show them). Deleting runs off the main actor: each file is
moved (`renameatx_np` with `RENAME_EXCL`, relative to the open folder; see below for exFAT and FAT) into a private `.wallglobe-trash`
folder next to it as `<name>.<UUID>` (created `0700` and required to be private – except on volumes
that ignore ownership, such as exFAT and FAT drives, where any real folder is used; never followed if it is
a link, removed again once empty or if created but unusable) and its identity is checked *there* – only
then is it removed with `unlinkat`. A file that took the name between the check and the move is put back
untouched – under `<name> (recovered <time>).<ext>` if its name is taken again. At launch, anything a
crash left in the trash of the folder in use is put back the same way (a trash in another folder waits
for a launch with that folder); nothing in it is ever deleted. Nothing is ever removed
recursively, so a folder or link put there meanwhile is never removed. Nothing is deleted while a history or the favorites can't be read (they
might name the file), while the record of owned files can't be read or while an image is being set. Lists
read only in part, and the set-aside `.broken-*` copies, protect what they may name instead of stopping the
cleanup: the hashes of all image ids (`"id":"…"`) and of all of Wallglobe's file names in their raw text are
kept (a file name carries its image id's hash), as are the images of entries this version rejects – those
entries stay in their list file when it is saved again (favorites and histories alike). A list that the
cleanup itself has to set aside (one not read before, e.g. another region's history) isn't in the folder
listing yet: nothing is deleted in that pass, the next one reads the copy – as when a set-aside copy can't
be read or is larger than the scan budget (`Library.maxScanBytes`, 32 MB; read with a bound, never in full).
A file put back by copying whose copy is there already (under its name or a "recovered" one, compared byte
by byte) isn't copied again: it stays in the trash.
Identities recorded before 0.4.0 (`<device>:<file number>`) never allow a deletion: device numbers are handed
out again per mount. Such an entry is upgraded once its file is found unchanged on the startup disk (the
volume of the app's data, which can't be swapped while the app runs) – both identities read from one open
descriptor; elsewhere it only marks the file as Wallglobe's for using it, so images an earlier version saved
on another drive are never deleted automatically.
exFAT and FAT drives have no `RENAME_EXCL`, and Wallglobe never renames onto a name there: a download is
copied into a new file created with `O_EXCL` (which fails if anything has that name), flushed, and recorded
with the identity of that descriptor only then. If the copy fails it is removed only when it can be proven to
be that copy; otherwise it stays, unrecorded. A file is moved into the trash with a plain rename to a fresh
`<name>.<UUID>` that is checked to be free, and put back by copying into a new `O_EXCL` file with its
extended attributes, dates and permissions (as far as the drive keeps them); the trash entry is removed only
if that metadata could be copied, the name provably still is that copy and the entry still is the one
copied – otherwise it stays and is put back under a "recovered" name (at the next launch, if the copy is
in place). A file at an image's name only counts as downloaded if it
is complete (a JPEG with its end marker, a HEIC with its file type box) or still the recorded file – what a
crash left half-written is neither used nor, not being known as Wallglobe's, replaced or deleted: that
image is not downloaded again, and the menu shows which file to delete (on each of the user's own tries;
for background work once per run).
Temporary files are flushed to the disk (`F_FULLFSYNC`, else `fsync`) before their identity is recorded, so a
recorded file is complete even after a power loss.
The volume UUID is read from the file's own descriptor (`fgetattrlist`), never from the volume's root
folder, which the App Sandbox usually doesn't let the app open on an external drive.
Paths are compared in one spelling (`Desktop.canonicalPath`): `/var`, `/tmp` and `/etc` always with their
`/private` prefix, which Foundation otherwise drops only while the file exists – for the record's keys as for
the pictures on screen and the applied images. Records of earlier versions under the other spelling are
taken over once both spellings name the same file.
Entries whose file is gone or another one are forgotten – unless the file is being written right now or got
its name while the scan ran. "Gone" needs `ENOENT` in a folder that can be opened, a folder or link in the
file's place, or a different identity on a volume with a known UUID: entries in a folder that is unavailable
(unmounted volume, no access, I/O error), of a regular file that can't be opened, or on a volume whose UUID
can't be read are kept. The record is only written when it
changed.
Temporary `.partial` files a crash left behind in the folder in use are removed at launch once they are
older than 10 minutes (younger ones may belong to a download that is running) – not on drives without a
readable UUID, where nothing is deleted automatically.
A *Save a copy* target is removed from the record, so a saved copy is never cleaned up.
**Changing the folder** copies the images on screen and the favorites into the new folder while the old
one is still accessible (no network needed), then moves each screen's wallpaper along. Restoring a
temporarily unavailable folder copies missing favorites from the fallback folder without reapplying the desktop.

## Security model

```mermaid
flowchart LR
    subgraph Sandbox["App Sandbox + hardened runtime"]
        App["Wallglobe"]
    end
    App -- "network.client" --> Allow{"WallpaperClient.isAllowed<br/>https · exact host · port 443 · no user info"}
    Allow -->|yes| Net["3 Microsoft hosts<br/>(size-limited, JPEG-validated)"]
    Allow -->|no| Block["URLError, request never sent"]
    Net -. "redirect / response" .-> Guard{"LimitedCollector<br/>same check"}
    Guard -->|foreign host| Block
    App -- "assets.pictures.read-write" --> Pics["~/Pictures"]
    App -- "files.user-selected.read-write<br/>+ bookmarks.app-scope" --> Chosen["folders/files picked in a panel"]
    App -- "NSWorkspace.open" --> Browser["browser – https links only"]
```

- The allowlist is enforced for every request, every redirect, every response URL and every image URL
  that comes from a feed. The only headers Wallglobe sets are `User-Agent: Wallglobe` and `Accept-Language: en`.
- The ad-hoc signature's designated requirement is pinned to the bundle identifier
  (`codesign -r '=designated => identifier "io.github.spielkind.wallglobe"'`), so macOS treats updates as
  the same app (sandbox container, folder bookmark, login item).

## UI notes

- **The menu bar item is an `NSStatusItem`, not SwiftUI's `MenuBarExtra`.** `MenuBarExtra` can't
  react to a right-click or set a tooltip, and menu bar managers such as Bartender showed its item
  with a black background. The gallery opens in a panel of its own (`MenuPanel`), not an `NSPopover`: a
  popover shown from the icon takes part in the menu bar's presentation of it, and Bartender (on macOS 26)
  recorded that as a second Wallglobe item for good. The panel hosts `MenuView` in an `NSHostingController`
  and is created on each opening and released on closing; the icon is a template image whose accessibility description
  is "Wallglobe" (what VoiceOver reads), with no extra accessibility title. The item keeps the system's
  own autosave name: menu bar managers like Bartender identify items by bundle id and that name, and
  0.2's rename to "Wallglobe" left them a second, orphaned entry. Builds without a bundle identifier
  (`swift run`) create no status item at all – a manager would remember it for good – and show the window;
  they run on temporary settings and folders of their own per run (`WallpaperStore.temporary`; leftovers of
  runs older than a day are removed, unless the run still holds the `flock` on its folder's `.lock`) with `dryRun`: the desktop and the login item are never changed.
  `applicationShouldTerminateAfterLastWindowClosed` returns `false` – otherwise closing the panel would
  quit the app. The panel is at the pop-up menu level; at the status bar level, managers
  took it for another menu bar item. While its own save, open or share panel is up it steps down to the normal level, so it doesn't cover the panel; it is never at the status
  bar level.
- **The gallery panel** is borderless and non-activating: it takes the keyboard (← / →, ↩, the shortcuts)
  without making Wallglobe the active app, centered under the icon and below the menu bar (also when the bar
  is hidden). It closes when it loses the keyboard (a click in another app or window, another menu bar
  item's menu), on a click outside Wallglobe that doesn't take the keyboard (empty menu bar, desktop – a
  global mouse monitor, which ignores the press on Wallglobe's own icon: the icon's action toggles the
  panel), with Esc, a click on the icon, and when the displays change or another Space comes up. Pressing
  the icon opens it, the right-click (or ctrl-click) menu opens on the release. Windows opened from it – the
  settings, a save or open panel – activate the app with `activate(ignoringOtherApps:)`: the cooperative
  `activate()` is declined while another app is active, and they would open behind its windows.
- **Panel and window views get no reliable size proposal.** Anything that only has an aspect ratio or
  is a scroll view (`Form`, `List`) can collapse to zero height. The preview therefore has a fixed
  frame (`Layout.previewWidth` × 9/16).
- **Settings window:** the settings are not in the gallery but in an ordinary window (*Wallglobe
  Settings*, titled and closable only) that `AppDelegate` creates on first use and keeps, centered on the
  screen in use. All entry points – the menu's *Settings…*, the right-click menu (on the next main-queue
  turn, once the menu's tracking has ended), ⌘, in the app menu and in the gallery (panel or window –
  without the Dock icon there is no app menu) – close the gallery panel, activate the app
  and bring the window to the front. It is not SwiftUI's `Settings` scene, which opens behind other apps
  for an app without a Dock icon. Unlike the menu it stays open when another window becomes key; Esc and
  ⌘W close it (⌘W only while it is the key window, so it never takes the shortcut from the gallery). `SettingsView` is a grouped `Form` (Images, Wallpaper, Storage, General, version and link
  in the footer) at a fixed width. The window sizes itself: the form reports the height of its rows
  (`onScrollGeometryChange`) and the window takes it, up to the screen's height, then the form scrolls.
  The hosting controller doesn't size the window (`sizingOptions = []`) – a scroll view takes the height
  it is given, and letting it size the window ended in an endless layout loop. The window keeps the last
  reported height and fits itself again when it is reopened, moves to another screen or the screens change;
  the whole window stays within the screen's visible frame (below the menu bar, 20 pt from the edges). On
  its first opening it stays transparent until the first height arrives (at most 0.5 s) and is then
  centered at that height, so it doesn't visibly grow. Opening it and the app becoming active (e.g. back
  from System Settings) read the login item's state again, so *Allow in System Settings* disappears once
  approved. The open and save panels stay non-modal (`FilePanels`).
- **No pop-up menus.** A pop-up button puts the selected item over the control, so its menu can reach up
  over the menu bar – menu bar managers like Bartender took that window for another Wallglobe item and
  remembered it for good. Choices are radio groups (rotation pool), segmented controls (source, menu bar
  symbol, recent/favorites) or pull-down `Menu`s with an inline `Picker` (region, rotation, retention), which open
  below their button; choosing the current value again changes nothing. Keep it that way: no `Picker`
  with the default (menu) style. This is a deliberate trade-off against the HIG, which suggests a pop-up
  button for choosing one of several options (Region, Rotate): a pull-down menu there looks slightly less
  standard, but a pop-up's menu over the menu bar made Bartender record a phantom Wallglobe item.
- The pager buttons have 32 pt targets above the picture. ← / → browse: the preview is the focusable paging
  target (without the system focus ring – it isn't a control; with Keyboard navigation on it shows a
  tinted border while focused) and takes the focus when the gallery appears and once when the panel or
  window first becomes key – not again after switching to a panel or another app; the keys also reach the
  gallery from a focused button or text that doesn't use them. Buttons keep their focus rings. A single
  click on the preview only takes the focus back (e.g. from the selectable caption); a double-click
  opens it, so near-misses don't open the image. A 4K Spotlight preview that is loading shows a spinner,
  also after browsing away and back or reopening the menu, and the preview once the download has ended; it
  keeps loading until the menu closes.
- The gallery shows the best local rendition without starting a download. *More* holds *Set Image of the Day*,
  *Open full size*, *Learn more*, *Save a copy* and *Show in Finder*. The footer shows the last successful
  check for the selected feed. An older share request cannot open the picker for a newer selection.
- **Share:** the gallery's button downloads the image if needed and shows `NSSharingServicePicker`
  (`SharePicker`), not SwiftUI's `ShareLink`: the picker – and services such as Messages – open a popover
  that takes the keyboard from the non-activating gallery panel, which would close it (and the picker with
  it). `SharePicker` holds the gallery until the picker is dismissed or the service is done, at the latest
  until the gallery closes. Dismissed by a click in the gallery (seen by a local event monitor while the
  picker is up), the gallery stays and gets the keyboard back. The picker's menu runs in a process of its
  own (the share sheet service), so Esc there never reaches Wallglobe: it closes the gallery too, as does
  any other way of going elsewhere – a click in another app, ⌘-Tab, another app's panel, or VoiceOver
  (Spotlight takes the keyboard while the menu stays). Once a chosen service has shared or was cancelled, the gallery
  closes like a menu after a choice – never handing the keyboard back behind another app. Not in
  the right-click menu: a picker shown from the menu bar icon sits in the menu bar, and Bartender recorded
  it as another Wallglobe item (`ShareSheet.Popover`).
- Switching the Dock icon (in the settings window – the gallery panel and the reopen window have closed when
  it took the keyboard) asks to be active again with `activate(ignoringOtherApps:)`: without the icon, macOS
  hands the activation to another app a moment later. The settings window comes back when the app is active
  again (`applicationDidBecomeActive`), unless it was closed or another window has the keyboard by then.
  Nothing waits for it – no hold, no timer: if the activation never comes, the window stays where it is.
- **Reopen fallback:** `applicationShouldHandleReopen` shows the same `MenuView` (the gallery) in a normal window –
  for menu bars where the icon is hidden behind the notch or by a menu bar manager; while the settings
  window is open, it brings that to the front instead. Like the panel it
  closes when another window becomes key (not while its own save or open panel is in front) and is
  released when closed.
- **Keyboard:** ↩ sets the image, ⌘D toggles the favorite, ⌘R refreshes, ⌘S saves a copy, ⌘, opens the
  settings, ← / → browse.
- **Desktop state** (`shownWallpapers`, the "Current wallpaper" checkmark) is read when the menu opens
  and after changes – not on every redraw. A screen whose wallpaper can't be read counts as "not ours".
- **Spotlight previews** need the 4K original (there is no small variant); they are loaded on
  *Show Preview*, not while browsing. A preview that arrives after the menu closed or the user browsed
  on is dropped; loading is cancelled when the menu closes, and so is the download unless something
  else needs the image.
- **Accessibility:** settings use standard controls with labels (`LabeledContent` where the control has
  none of its own; the pull-down menus carry their label and current value) and their help text as
  tooltip and VoiceOver hint, the pager buttons have labels and expose their disabled state,
  and the preview offers an *Open full size* action.
- `Snapshot` shows the views in real windows – the gallery in its `MenuPanel`, as under the icon – and captures them with ScreenCaptureKit (offscreen rendering
  leaves out Liquid Glass and accent colors); it runs with `dryRun` (the wallpaper is never changed) on
  temporary settings and folders, and shows the default folder and the version from `Info.plist`. The
  windows are centered on the screen, away from the menu bar, and snapshot mode returns before the status
  item is created. `--sample <jpeg>` (with `--title`, `--caption`, `--credit`) replaces the feed with local
  files served by a stand-in for the network, so screenshots can show images without third-party rights.

## Build and release

```mermaid
flowchart LR
    subgraph Local["scripts/build.sh"]
        B1["swift build -c release<br/>(host arch or UNIVERSAL=1)"] --> B2["bundle build/app.noindex/Wallglobe.app<br/>Info.plist version + build number"]
        B2 --> B3["actool: AppIcon.icon →<br/>Assets.car + AppIcon.icns,<br/>icon keys merged into Info.plist"]
        B3 --> B3b["xcstringstool: String Catalog →<br/>de.lproj · appintentsmetadataprocessor →<br/>Metadata.appintents"]
        B3b --> B4["codesign ad hoc<br/>hardened runtime · entitlements ·<br/>pinned designated requirement"]
        B4 --> B5{"install / dist"}
        B5 -->|install| I["swap into /Applications<br/>(rollback on failure) · open"]
        B5 -->|dist| Z["zip + sha256"]
    end

    subgraph CI["GitHub Actions"]
        PR["push / PR"] --> Lint["pre-commit: typos, actionlint,<br/>zizmor, shellcheck, …"]
        PR --> Leaks["gitleaks CLI<br/>(pinned + checksum, full history)"]
        PR --> Mac["macos-26: swift-format,<br/>swift test, UI checks, universal build"]
        Tag["signed tag vX.Y.Z on main<br/>(only the maintainer can create it)"] --> V["verify: tag signed & on main,<br/>CI green for the commit,<br/>version, changelog"]
        V --> B["build (no write permissions):<br/>swift test · universal zip"]
        B --> Rel["release: check sha256 ·<br/>provenance attestation (Sigstore bundle)"]
        Rel --> GH["immutable GitHub release<br/>(draft → recheck CI → publish, resumable)"]
        GH --> Tap["homebrew (environment secret, v* only):<br/>update Casks/wallglobe.rb<br/>(validated, no version rollback)"]
    end
```

The `.noindex` suffix keeps Spotlight and Launchpad from listing the build output next to the installed app.

## Testing

`swift test` runs the [Swift Testing](https://developer.apple.com/xcode/swift-testing/) suites in
[`Tests/WallglobeTests`](../Tests/WallglobeTests). They cover everything that can be checked without the
network or the desktop: feed parsing (including double-encoded Spotlight items, malformed and
duplicate entries, implausible dates and rejected hosts), validation of stored histories, the
market's calendar day, file names and their uniqueness, the host allowlist (ports, user info, look-alike
hosts) and link filter, JPEG validation (truncated files, other formats, oversized images), file
ownership and identity (folders and symlinks are never "own files"), exclusive writes, the replace
rules for Spaces, the check schedule (`SchedulingTests`, `FeedScheduleTests`), preference fallbacks and the market detection.
`GalleryStateTests`, `PreviewCacheTests`, `RefreshQueueTests` and `ApplyArbiterTests` exercise the
selection, thumbnail lifetime, queue transitions and competing wallpaper requests without a store.
`ImageRepositoryTests` covers leases across folder changes and cleanup, `FolderAccessTests` that access to a
chosen folder is started and stopped in pairs (counted by `TestSystem.folderAccess`).
`DesktopReconcilerTests` has the tables of triggers and shown pictures and of how a choice changes the intent, and changes the desktop and the intent
while the files are being checked.
`DownloadPoolTests`, `FileActivityTests` and `SystemEventsTests` cover handoff order, overlapping
reservations, writer shutdown, deletion barriers and stale scheduler callbacks in isolation.
`VolumeTests` on the hosted runner advances the lower of two APFS file numbers until a real pair
matches. It then mounts the second volume at the first volume's path and checks that both the
foreign file and the original record survive.
`RobustnessTests` collects the hostile-input cases from an adversarial test run. `FeatureTests` covers
favorites (also after a failed read), the archive, cleanup with favorites, deleting through the trash (a
file that takes the name meanwhile is put back, leftovers are recovered, volumes without ownership), the
record of owned files (on disk before publishing, taken over from UserDefaults, never overwritten while
unreadable, shared writes, entries in unavailable folders), overlapping favorites changes after a failed
read, shared, replaced (both completion orders) and cancelled downloads, rotation and random picks, daily images per display and the light/dark HEIC; the store runs there against a stub `WallpaperService`, its own UserDefaults suite
and temporary folders (`TestSandbox`), never the real desktop or `~/Pictures`. `StoreTests` drives the
store end to end: wallpapers per display and failing screens, supersession (the user's choice, a feed
switch, switched-off automatic changes, changed rotation settings), refresh failures with and without a
network, sleep, wake and network changes, re-applying on new Spaces and displays, rotation, random picks
offline, folder changes, dimming, previews, cleanup and the Shortcuts actions. The store reaches the
screens through `DesktopEnvironment` (`SystemDesktop` in the app, `FakeDesktop` in tests) and system
notifications, network changes, background schedulers, the save and open panels, the Dock icon and the
login item through `SystemHooks`
(`TestSystem` in tests, which answers the panels: saving a copy, cancelling, the folder in use).
`ClientTests` checks `WallpaperClient` against a `URLProtocol` stub: allowlist and redirects, status,
size limits while receiving, the HD fallback and cancellation. CI fails when the line coverage of the
logic drops below a minimum (see [CONTRIBUTING.md](../CONTRIBUTING.md#tests)).

The UI is checked with `swift run Wallglobe --snapshot <dir> [--source spotlight] [--market en-US]`
(debug builds), which renders the menu and the settings window in light and dark mode on temporary
settings and folders, without changing the wallpaper (`--sample <jpeg>` shows local images instead of the
feed). Invalid snapshot arguments print the usage and exit.

In CI `--ui-check` exercises AppKit interactions and [`GalleryUITests`](../Tests/UI/GalleryUITests.swift)
drives the status item, gallery and Settings with mouse and keyboard events. Its Xcode test host
builds the same sources with `WALLGLOBE_UI_TEST`, a separate bundle identifier, a temporary store
and the two offline sample photos. Neither the test host nor its photos ship with Wallglobe.

## Localization

Texts live in [`Resources/Localizable.xcstrings`](../Resources/Localizable.xcstrings) (English source,
German translation); the app follows the system language. `scripts/strings.sh` adds new strings from
the code (via the compiler's `.stringsdata`) and marks removed ones stale; `scripts/build.sh` compiles
the catalog into `<lang>.lproj`. Strings outside SwiftUI views use `String(localized:)` or
`LocalizedStringResource`.

## Extending

**A new image source** needs:

1. a case in `Source` (with a `label`),
2. a parser in `WallpaperClient.swift` that returns `[Wallpaper]` (unique `id`, filesystem-safe `name`
   via `Wallpaper.slug`, `day`, image URLs; `hdURL == uhdURL` if there is only one size),
3. its hosts in `WallpaperClient.allowedHosts` **and** in [SECURITY.md](../SECURITY.md),
4. its schedule in `Plan.isFeedDue` and `Plan.nextPublication`, history limit and merge rule in `Plan.historyLimit` and `Plan.mergeHistory`,
5. the source name in the file name pattern in `Desktop` (`isOwnFileName`),
6. parser tests with a recorded feed.
