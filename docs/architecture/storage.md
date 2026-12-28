# Files and storage

[Architecture](../architecture.md) › Files and storage

**In short:** images lie in a folder the user can see, everything else in the app's container. Wallglobe keeps a
record of every image it writes. Only images in that record are ever deleted, and only if nothing needs them. Besides
them it removes only its own temporary files and old set-aside lists.

## What is stored where

```mermaid
flowchart LR
    App["Wallglobe"] --> Pics["~/Pictures/Wallglobe<br/>or a chosen folder"]
    App --> Lists["container:<br/>Application Support/Wallglobe"]
    App --> Prefs["container:<br/>Preferences"]
    Pics --- P1["images, dimmed variants"]
    Lists --- L1["histories, favorites,<br/>archive, record of files"]
    Prefs --- D1["settings, state"]
```

| Data | File | Notes |
|---|---|---|
| Histories | `<source>-<market>.json` | one per feed, so switching works offline |
| Favorites | `favorites.json` | newest first; images are downloaded when added |
| Archive | `archive.json` | titles for rotation and random picks, up to 2,000; protects no files |
| Record of files | `owned-files.json` | path and identity of every file Wallglobe wrote |
| Settings, state | UserDefaults | all through `Preferences` |
| Previews | memory only | 800 px; closing the menu keeps only the current one |

The real home folder comes from `getpwuid`, because the sandbox redirects `NSHomeDirectory`.

**State in UserDefaults**

| Keys | Meaning |
|---|---|
| `appliedPath`, `screenFiles` | what each display [should show](desktop.md#what-is-remembered) |
| `appliedFiles` | the last 16 files set |
| `handledImages` | the daily image each feed is done with |
| `feedSwitched` | when the source or region was switched, until the first check |
| `feedChecks` | the last successful check of each feed |
| `checkedImages` | the newest image of each feed's last successful check |
| `lastAttempt` | when a check was last tried |
| `lastRotation` | when the image last changed |

## File names

`<day>_<source>_<name>-<hash>_<uhd|hd>.jpg`, for example `2026-12-09_bing_TempleApollo-1a2b3c4d_uhd.jpg`. Dimmed
variants end in `_dim.heic`.

- The hash comes from the full `id` and keeps images with the same title apart.
- The size is in the name, so an HD fallback never stands in for a later 4K download. What counts for Bing are the
  dimensions of the JPEG, not the requested URL.
- If an earlier version saved an HD image under the 4K name, the new file gets `4K` before the hash. The old one is
  neither overwritten nor renamed.

Paths are compared in one spelling (`Desktop.canonicalPath`), because Foundation drops the `/private` prefix of
`/var`, `/tmp` and `/etc` only while the file exists.

## The chosen folder

A chosen folder is stored as a security-scoped bookmark. It is resolved at launch without UI and without mounting
drives. A folder at the same path on *another* drive is refused: the volume UUID in the bookmark has to match, if
the volume has one. If the folder can't be opened, Wallglobe
[uses the default folder](desktop.md#changing-the-folder) and tries again when a volume is mounted or the Mac wakes.

## Writing an image

A file is recorded *before* it gets its final name, so a crash leaves no unknown file behind:

```mermaid
flowchart LR
    A["write .partial<br/>and flush"] --> B["record path<br/>and identity"]
    B --> C{"drive can rename<br/>without replacing?"}
    C -->|yes| D["rename"]
    C -->|"no (exFAT, FAT)"| E["copy to a new file,<br/>flush, record the copy"]
```

- **Nothing is overwritten.** The rename uses `RENAME_EXCL`, the copy `O_EXCL`. Both fail if the name is taken.
- **Flushing** uses `F_FULLFSYNC`, or `fsync` where that isn't supported. An atomic write alone can leave an empty file
  after a power loss, and with empty favorites the cleanup would delete their images.
- **If the record can't be written**, the file doesn't get its name.
- **Two writers of the same file** share the first one's result.
- **A failed copy** is removed only if it provably is that copy. Otherwise it stays, unrecorded.
- **Incomplete files** are never used, replaced or deleted. A file counts as downloaded if it is complete (JPEG end
  marker, HEIC file type) or still the recorded one. Otherwise the menu names the file to delete.

**Identity** is `<volume UUID>/<file number>/<creation time>`, read from one open file descriptor. The path alone isn't
enough: the user may put another file there, and another drive may be mounted in the same place, where file numbers
repeat. The UUID comes from the file's descriptor, because the sandbox usually doesn't let the app open the root of an
external drive.

### If the app is interrupted

A file can stay behind, but none is deleted by mistake:

| Interrupted | At the next launch | Tests |
|---|---|---|
| while writing `.partial` | never used; removed once older than 10 minutes | `onlyLeftoverTemporaryFilesAreRemoved`, `temporaryFilesOfInterruptedSavesAreRemovedLater` |
| recorded, not yet renamed | the next cleanup forgets the record | `aRecordWithoutItsFileIsForgottenAndNothingDeleted` |
| while copying (exFAT, FAT) | the incomplete file is neither used nor deleted | `aHalfWrittenFileIsNeitherUsedNorDeleted` |
| copied, copy not recorded (exFAT, FAT) | the image is used, but never deleted | `aRecordWithoutItsFileIsForgottenAndNothingDeleted` |
| during the cleanup | files in the trash folder are put back | `leftoversInTheTrashArePutBackNeverDeleted`, `leftoversInTheTrashArePutBackByCopying` |
| while quitting | records are drained first; a write that hangs for 10 s is given up on, as in a crash | `quitDrainsTheFinalRecordOfACopy` |

Younger `.partial` files may belong to a running download. On drives without a readable UUID they stay, because
nothing is deleted there automatically.

## Lists

Lists are written on a background queue, flushed, and then replace the old file (`DurableFile`). Quitting waits for
pending writes, and up to 5 s for changes to favorites that couldn't be read yet.

| Problem with a list | What happens |
|---|---|
| can't be read (permissions, I/O) | it is never overwritten; saving is refused until it can be read |
| not valid JSON, or over 8 MB | set aside as `.broken-<time>-<UUID>` |
| some entries can't be decoded | copied to such a file first, then saved without them |
| that copy can't be written | the list isn't saved |
| entries this version doesn't accept | kept in the file and hidden; their images stay |
| saving fails | the menu says so; every check tries again |

- **Set-aside copies:** the one just made and the 2 newest others are kept. The new one is never removed, whatever the
  clock says.
- **Favorites** that couldn't be read are read again before a change is made to them. If that fails, the change is
  refused with an error.
- **The archive** keeps additions in memory while it can't be read and merges them later.
- **The record of files** follows the same rules. While it can't be read, no file is written or deleted.
- **A save must fit the 8 MB limit** that applies when reading.

## Cleanup

The cleanup runs after an image was set and after a change to the history, the favorites, dimming or the setting. If
images are kept *Always*, it only tidies the record. Otherwise it deletes a file if **all** of this is true:

- it is in the record, and the file at that path still has the recorded identity,
- it is a regular file with a Wallglobe name,
- it is in no history of any feed and not a favorite,
- it isn't on a display and isn't one of the last 16 images set, which inactive Spaces may still show,
- it is older than the chosen duration. *Only current images* has no minimum age.

A duration of 1, 3 or 12 months counts back from today in the local calendar, by the date in the file name.

**Nothing at all is deleted** while

- a history, the favorites or the record can't be read, since they might name the file,
- an image is being set,
- a set-aside copy can't be read or is over 32 MB, or was made by this very cleanup.

Lists that are readable only in part, and set-aside copies, protect every image whose id or file name appears in
their raw text.

### How a file is deleted

```mermaid
flowchart LR
    A["move to<br/>.wallglobe-trash"] --> B{"still the<br/>recorded file?"}
    B -->|yes| C["delete"]
    B -->|no| D["put back"]
```

Checking first and deleting then would leave a gap in which the user could put another file there. So the file is
moved first and checked where nobody else changes it.

- **The trash folder** lies next to the images and is private to the user, except on drives that ignore ownership. A
  link in its place is never followed.
- **Putting back** never replaces a file. If the name is taken, the file is called `<name> (recovered <time>)`.
- **After a crash**, everything in the trash of the folder in use is put back at launch, or when the
  folder is available again. Nothing in it is deleted.
- **Nothing is removed recursively**, so a folder or link put there meanwhile is safe.
- **exFAT and FAT** can't rename without replacing. A file goes into the trash under a fresh name that was checked to
  be free, and comes back as a copy with its dates, attributes and permissions. The trash entry goes only once the
  copy is proven complete and has all of these, and a copy that is already there isn't made again.

### Confirming a new setting

Before a stricter setting deletes anything, the settings show how many files it affects. Counting changes nothing. The
files are checked again on confirmation, and a different set needs a new confirmation, even with the same count. The
first cleanup can't go beyond that set. If a history, favorite, drive or Space changes while files are being deleted,
the cleanup stops.

### What the record forgets

An entry is dropped only if its file is provably gone or another one: `ENOENT` in a folder that can be opened, a folder
or link in its place, or another identity on a volume with a known UUID. Entries on unavailable drives stay, and so
do those of files being written during the scan. A saved copy (*Save a copy*) is taken out, so the cleanup never
touches it.

### Files of earlier versions

- **Before 0.4.0** identities used device numbers, which macOS hands out again for every mount. They never allow a
  deletion. On the startup disk such an entry is upgraded once its file is found unchanged; on other drives those
  images are never deleted automatically.
- **Records in UserDefaults** (`ownedFiles`) are taken over once.
- **The old setting `keepArchive`** becomes *Always* or *Only current images*. An unknown duration counts as *Always*.
