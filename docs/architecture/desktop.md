# Setting the desktop

[Architecture](../architecture.md) › Setting the desktop

**In short:** a new image replaces whatever is shown. Everything else, such as a new Space, only restores what
Wallglobe had set and leaves other pictures alone. `DesktopReconciler` is the only place that changes the desktop.

## Which pictures may be replaced

```mermaid
flowchart LR
    New["manual choice ·<br/>daily image · rotation"] --> Prep["get the files"]
    Prep --> Wanted{"still wanted?"}
    Wanted -->|no| Drop["nothing changes"]
    Wanted -->|yes| SetNew["set and remember"]
    Old["Space or display<br/>became visible"] --> May{"may the picture<br/>be replaced?"}
    May -->|no| Keep["leave it alone"]
    May -->|yes| SetOld["set what is<br/>remembered"]
    Swap["dimming ·<br/>folder change"] --> Files["swap Wallglobe's files,<br/>nothing else"]
```

| Trigger | Wallglobe's own | macOS default or gone | someone else's | can't be read |
|---|---|---|---|---|
| Manual choice, daily image, rotation | replace | replace | replace | replace |
| Space or display became visible | replace | replace | keep | keep |
| *Dim in Dark Mode* switched | swap for its variant | keep | keep | keep |
| Image folder changed | swap for the copy | keep, or download if it was Wallglobe's | keep | keep |

`Desktop.kind` tells whose picture is shown:

| Shown | Counts as |
|---|---|
| a file with a Wallglobe name in a Wallglobe folder | Wallglobe's own |
| `DefaultDesktop.heic` or a file in `Wallpapers/.default` of the system | macOS default |
| a file that is definitely gone | gone |
| anything else, also files the sandbox can't read | someone else's |

**"Definitely gone" is strict.** In the sandbox, `fileExists` is also `false` for files the app may not read. Only
`ENOENT` from `lstat` counts, and only if the nearest existing folder (links resolved) is neither under `/Volumes`
nor on autofs: a drive may come back, an unmounted share can leave an empty folder, and another drive of the same
name may take its place.

## What is remembered

`DesktopIntent` holds the image for each display (`screenFiles`) and one for displays without an entry
(`appliedPath`).

- A new image changes it only for displays that really show theirs, so a failed choice leaves it as it was.
- A choice for all displays also sets the image for displays without an entry, if the main display shows it.
- A choice for one display leaves everything else alone. Only the very first one also counts for displays without an
  entry.

## Setting a new image

```mermaid
sequenceDiagram
    participant S as WallpaperStore
    participant A as ApplyArbiter
    participant R as ImageRepository
    participant D as DesktopReconciler
    S->>A: begin (replaces older requests)
    S->>R: prepare the files
    R->>R: find or download, then dim
    R-->>S: files from the folder in use
    S->>A: still wanted?
    S->>D: set each display
    S->>S: remember, clean up
    S->>A: finish
```

- **The request is registered before any waiting**, so the last choice wins however long a download takes. Requests
  for different displays don't affect each other; one for all displays replaces them.
- **Replacing a request stops only its waiting.** The download goes on if a favorite or another display needs it.
- **All files come from the same folder.** If it changes meanwhile, the files are copied along and looked up again, so
  a choice survives without a network. A rotation that was still listing the old folder is dropped.
- **Displays are independent.** If one fails, the others are still set. The main display decides whether the image
  counts as set.
- **A chosen display is looked up again** by its number right before setting, because identical monitors can swap
  their keys when rearranged.
- **macOS reports a new picture late**, about 0.15 s after it was set; until then the one before. `JustSet` bridges that
  for 2 s, or the gallery would take the previous image for the current one.

**Shared downloads.** `DownloadPool` keeps one transfer per image and size. A request by the user replaces a
background transfer, which may not use every network, and everyone waiting moves along. Anyone can stop waiting
without waiting for the network; the last one to leave stops the transfer.

## Files in use

`ImageRepository` hands out each image as an `ImageLease`: the file and the folder it was found in. While someone
keeps the lease, the cleanup leaves the file alone and the folder stays readable.

Another folder in use, also because a drive came or went, makes earlier leases *outdated*: their files may still be
read and copied, but no longer put on the desktop. `ImageRepository.isCurrent` alone decides this.

Access to a chosen folder (`FolderAccess`) ends by itself when neither the repository nor a lease needs it. After
`stop` the repository keeps it, because pending writes may still need it.

## Spaces and displays

macOS lets apps set only the *active* Space of each display. There is no public API for the others. Wallglobe
therefore sets the image again when a Space or display becomes visible. It waits 0.5 s, because these events come
in bursts, and does so only while the daily image or rotation is on and the session is active.

## Rotation and random images

A second schedule runs every 1 to 12 hours, with a tenth of that as tolerance so macOS can combine it with other
work. It changes the image if at least 85 % of the interval has passed, and avoids what is on screen.

- **Pools:** recent images, favorites or everything downloaded. Recent images may be downloaded, under the
  [network rules](checks.md#without-a-network) for automatic downloads.
- **A new daily image or a manual choice** stays for a full interval.
- ***Random Wallpaper*** picks from the downloaded images and those of the last 30 days; without a network only from
  the downloaded ones.
- ***Different image on each display*** gives the main display the image of the day and the others the days before.
  Rotation gives each a different random image.

## Swapping files

Dimming and a folder change don't bring a new image, only another file for the same one. Both therefore do the same
(`WallpaperStore.replaceFiles`): wherever the old file is on a display or remembered, the new one takes its place.

That needs no waiting and no order. A picture or image chosen meanwhile is another file, so it stays; a choice that
fails leaves the old file to be swapped. For displays that are unplugged the right file is
remembered; when they are back they get it like any [display that becomes visible](#spaces-and-displays).

## Dimming in Dark Mode

macOS switches between a light and a dark wallpaper by itself if a HEIC file holds both images and the XMP property
`apple_desktop:apr` (a base64 property list `{l: 0, d: 1}`), as in Apple's `Sonoma.heic`. Wallglobe writes such a
file next to the JPEG, with a copy that is 35 % darker. That takes about 0.7 s once per image. It works on the lock
screen and while Wallglobe isn't running.

Switching the option [swaps the files](#swapping-files). Only the last of several quick switches counts.

## Changing the folder

1. The images in use and the favorites are copied while the old folder is still accessible. The cleanup leaves the copies
   alone until all are in use.
2. One image after the other [is swapped](#swapping-files) for its copy.
3. One that can't be copied is downloaded if that is possible right away. Otherwise it stays where it is, and the menu
   says so.

Earlier folders stay readable until every image in use and every favorite has arrived. If a change is interrupted because
the drive is pulled or full, the change goes on when the drive is back, or with the next folder that is chosen. Quitting ends that:
after a restart only the default folder is searched.

If a chosen folder is unavailable, for example on an unplugged drive, Wallglobe uses the default folder and says
so. When it is back, missing favorites are copied to it and the images in use move there, too.
