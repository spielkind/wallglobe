# Architecture

Wallglobe fetches the image of the day from Bing or Windows Spotlight, keeps it in a folder and puts it on the
desktop. It is one Swift target without third-party code. This page shows how it is put together and where to
change what. The details have pages of their own:

| Page | Answers |
|---|---|
| [Checking for images](architecture/checks.md) | When does Wallglobe ask for new images, and what happens with the answer? |
| [Setting the desktop](architecture/desktop.md) | How does an image get onto the displays, and whose pictures are left alone? |
| [Files and storage](architecture/storage.md) | What is stored where, and when may a file be deleted? |
| [Rules and concurrency](architecture/rules.md) | Which rules must every change keep, and what guards them? |
| [User interface](architecture/ui.md) | Why do the menu bar item, the gallery and the settings work the way they do? |
| [Building and testing](architecture/building.md) | How is the app built, released, tested and translated? |

For contributing see [CONTRIBUTING.md](../CONTRIBUTING.md), for the security model [SECURITY.md](../SECURITY.md).

## The big picture

```mermaid
flowchart LR
    In["Menu · Settings<br/>Shortcuts · macOS events"] --> Store["WallpaperStore<br/>decides"]
    Store --> Client["WallpaperClient<br/>feeds and downloads"]
    Store --> Images["ImageRepository<br/>image folder"]
    Store --> Desk["DesktopReconciler<br/>displays"]
    Store --> Lib["Library · Preferences<br/>lists and settings"]
    Images --> Client
    Desk --> Images
```

`WallpaperStore` is the center: everything that happens arrives there, and it decides what to do. The parts
around it each own one thing, and none of them depends on the store. `ImageRepository` asks for current settings,
lists and screens through a small protocol, `ImageRepositoryHost`.

## From the feed to the desktop

1. **Something asks for a check:** the hourly schedule, waking up, the network coming back or the user.
2. **`FeedSchedule` says what is due:** nothing, setting an image that is still outstanding, or fetching the feed.
3. **`WallpaperClient` fetches the feed**, and the store merges it into the history.
4. **`ApplyArbiter` registers the request** to show the new image. A later choice by the user replaces it.
5. **`ImageRepository` provides the file**, from the folder or by downloading it, and dims it if that is switched on.
6. **`DesktopReconciler` sets it**, if it is still wanted. The store remembers what each display should show.

Choosing an image in the gallery starts at step 4. A new Space or display only needs step 6.

## Words used in the code

| Word | Means |
|---|---|
| *intent* | what each display should show, whether it does right now or not (`DesktopIntent`) |
| *request* | a wish to change the desktop; a newer one can replace it (`ApplyArbiter.Request`) |
| *lease* | an image file handed out; the cleanup leaves it alone while someone keeps it (`ImageLease`) |
| *generation* | counts changes of source and region, so that results of the old feed can be told apart |

## The parts

**Decisions:** small types without network or UI, each tested on its own.

| File | Decides |
|---|---|
| [`FeedSchedule`](../Sources/Wallglobe/FeedSchedule.swift) | what a check has to do now, and the pause after failures |
| [`RefreshQueue`](../Sources/Wallglobe/RefreshQueue.swift) | which check runs, and which requests wait for the next |
| [`ApplyArbiter`](../Sources/Wallglobe/ApplyArbiter.swift) | which request may still change the desktop |
| [`GalleryState`](../Sources/Wallglobe/GalleryState.swift) | which image the gallery shows |
| [`Retention`](../Sources/Wallglobe/Retention.swift) | how old an image may get, and the storage estimate |
| `Plan` in [`Library`](../Sources/Wallglobe/Library.swift) | due times, merging histories, random picks |

**Work:** each owns one resource.

| File | Owns |
|---|---|
| [`WallpaperStore`](../Sources/Wallglobe/WallpaperStore.swift) | the state the UI and Shortcuts see; connects all other parts |
| [`WallpaperClient`](../Sources/Wallglobe/WallpaperClient.swift) | the network and the two feed parsers |
| [`ImageRepository`](../Sources/Wallglobe/ImageRepository.swift) | the image folder: files, downloads, dimmed variants, cleanup |
| [`DownloadPool`](../Sources/Wallglobe/DownloadPool.swift) | transfers shared by several requests |
| [`FileActivity`](../Sources/Wallglobe/FileActivity.swift) | which files are being read, written or deleted |
| [`ImageFileChecks`](../Sources/Wallglobe/ImageFileChecks.swift) | file checks that could hang on a network drive |
| [`DesktopReconciler`](../Sources/Wallglobe/DesktopReconciler.swift) | changes to the desktop |
| [`ImageFiles`](../Sources/Wallglobe/ImageFiles.swift), [`Dimming`](../Sources/Wallglobe/Dimming.swift) | writing, identifying and deleting image files; dark variants |
| [`Desktop`](../Sources/Wallglobe/Desktop.swift) | macOS calls for screens, and whose picture they show |
| [`Library`](../Sources/Wallglobe/Library.swift), [`Preferences`](../Sources/Wallglobe/Preferences.swift) | lists and records on disk, UserDefaults |
| [`SystemEvents`](../Sources/Wallglobe/SystemEvents.swift) | sleep, displays, network and schedules |
| [`SystemHooks`](../Sources/Wallglobe/SystemHooks.swift) | access to macOS services that tests replace with stand-ins |
| [`PreviewCache`](../Sources/Wallglobe/PreviewCache.swift) | decoded thumbnails |

The store is the largest file. Its sections follow the path of an image: *Preferences*, *State*, *Lifecycle*,
*Refresh*, *Gallery*, *Favorites*, *Actions*, *Applying*, *Files*, *Folder*.

**Interface:**

| File | Shows |
|---|---|
| [`WallglobeApp`](../Sources/Wallglobe/WallglobeApp.swift) | app start, settings window, gallery in a window |
| [`StatusItem`](../Sources/Wallglobe/StatusItem.swift), [`MenuBarSymbol`](../Sources/Wallglobe/MenuBarSymbol.swift) | the menu bar item and its symbols |
| [`MenuPanel`](../Sources/Wallglobe/MenuPanel.swift) | the panel below it |
| [`MenuView`](../Sources/Wallglobe/MenuView.swift) | gallery and settings in SwiftUI |
| [`SharePicker`](../Sources/Wallglobe/SharePicker.swift), [`FilePanels`](../Sources/Wallglobe/FilePanels.swift) | sharing, save and open panels |
| [`DockIcon`](../Sources/Wallglobe/DockIcon.swift), [`LoginItem`](../Sources/Wallglobe/LoginItem.swift) | the Dock icon and launch at login |
| [`Intents`](../Sources/Wallglobe/Intents.swift) | Shortcuts |
| [`Snapshot`](../Sources/Wallglobe/Snapshot.swift), [`UICheck`](../Sources/Wallglobe/UICheck.swift) | screenshots and UI checks |

[`Wallpaper`](../Sources/Wallglobe/Wallpaper.swift) is the model all of them share.
[`TemporaryStore`](../Sources/Wallglobe/TemporaryStore.swift) gives screenshots, UI checks and unbundled runs data of
their own.

**Why one target?** Separate modules would add work for Shortcuts, translations and the release build. The
boundary that matters is checked in CI instead: only the files listed in
[`.pre-commit-config.yaml`](../.pre-commit-config.yaml) may import AppKit or SwiftUI, so rules, lists, files and
downloads stay free of UI code.

## Where to change what

| Change | Start in |
|---|---|
| when Wallglobe checks | `FeedSchedule`, `Plan.isFeedDue` |
| which request wins | `ApplyArbiter` |
| which pictures may be replaced | `ShownPicture`, `DesktopReconciler` |
| what the cleanup deletes | `ImageRepository`, `Desktop.removeOwnFiles` in `ImageFiles.swift`; read [Cleanup](architecture/storage.md#cleanup) first |
| a setting | its key in `Preferences`, property and first value in `WallpaperStore`, `SettingsView` in `MenuView.swift`, translation |
| a Shortcuts action | `Intents` |
| texts and translations | [Localization](architecture/building.md#localization) |

Check every change against the [rules](architecture/rules.md#rules).

**A new image source** needs:

1. a case in `Source` with a `label`,
2. a parser in `WallpaperClient.swift` that returns `[Wallpaper]`: unique `id`, file-safe `name` via
   `Wallpaper.slug`, `day`, image URLs (`hdURL == uhdURL` if there is only one size),
3. its hosts in `WallpaperClient.allowedHosts` **and** in [SECURITY.md](../SECURITY.md),
4. its schedule in `Plan.isFeedDue` and `Plan.nextPublication`, its history in `Plan.historyLimit` and
   `Plan.mergeHistory`,
5. parser tests with a recorded feed.
