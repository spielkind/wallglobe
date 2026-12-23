# Rules and concurrency

[Architecture](../architecture.md) › Rules and concurrency

**In short:** these rules hold whatever part of the app a change touches. Most of them exist because the world can
change during an `await`: the user picks another image, a drive disappears, the Mac goes to sleep.

## Rules

| # | Rule | Why |
|---|---|---|
| 1 | **Pictures of others** are replaced only by a manual choice, the daily image or rotation | Wallglobe doesn't own the desktop |
| 2 | **Spaces** that can't be seen are never assumed to show anything | macOS only tells the picture of the active Space |
| 3 | **Displays:** a change for one never alters another | choices and folder moves overlap |
| 4 | **Replaced requests** are never applied, but their download may finish for others | a wish and a transfer end at different times |
| 5 | **User first:** the user's choice wins over automatic work | it is what the user asked for |
| 6 | **Automatic changes** need an active session and the settings they started with | otherwise their reason is gone |
| 7 | **One folder:** what was read before an `await` counts only while the folder is still in use | it can change or disappear |
| 8 | **Dimming:** only the last switch changes the desktop | quick switches overlap |
| 9 | **Deletion** only of recorded files, provably Wallglobe's and not in use | they lie among the user's own files |
| 10 | **No deletion on incomplete knowledge:** not while a list is unreadable or an image is being set | either could name the file |
| 11 | **Existing data survives a failure:** a failed write leaves the old file as it was | full disks, crashes, pulled drives |
| 12 | **Folder access** is stopped exactly once, never while in use | leaked or lost access |
| 13 | **Quitting** stops all writers before pending writes are drained | nothing may be written afterwards |

### Where they are enforced

Test names are functions or suites in [`Tests/WallglobeTests`](../../Tests/WallglobeTests).

1. **Pictures of others:** `ShownPicture.mayBeReplaced`, `DesktopReconciler.replace`.
   Tests: `aPictureSetInSystemSettingsDuringAFolderChangeStays`, `aPictureSetInSystemSettingsWhileAMoveDownloadsStays`,
   `newSpacesAndDisplaysGetTheImageButUserPicturesStay`, `aRotationYieldsToAChoiceButNotToAPictureSetBySomeoneElse`
2. **Spaces:** `DesktopReconciler.showOnNewlyVisible`, `Desktop.kind`.
   Tests: `aPictureThatChangedDuringTheChecksStays`,
   `picturesAreOwnVacantOrChosenByTheUser`, `aLinkToADriveThatIsntThereKeepsThePicture`
3. **Displays:** `ApplyArbiter.Target`, `screenFiles`.
   Tests: `completingAnOlderPickCannotClearItsReplacementOrAnotherDisplay`,
   `aDisplayConnectedWhileAMoveDownloadsKeepsItsPicture`, `aDisplayUnpluggedDuringAMoveKeepsItsImage`,
   `aChoiceForOneDisplayDoesntKeepTheOtherFromMoving`
4. **Replaced requests:** `ApplyArbiter.begin`, `Request.waitForFile`, `DownloadPool`.
   Tests: `preparingANewChoiceAlreadySupersedesAnOlderDownload`,
   `aCancelledCallerLeavesImmediatelyWithoutStoppingTheOtherWaiter`
5. **User first:** `ApplyArbiter.userIsChoosing`, `canRotate`, `standsInForDaily`.
   Tests: `theUsersChoiceWinsOverASlowImageOfTheDay`, `sleepingDuringAnAutomaticCheckDoesNotUndoAManualPick`,
   `aRotationYieldsToAChoiceButNotToAPictureSetBySomeoneElse`
6. **Automatic changes:** `ApplyArbiter.isCurrent`, `stillWanted`.
   Tests: `automaticRequestsRequireAnActiveSessionAndCurrentSettings`,
   `sleepingDuringTheInitialCacheLookupStartsNoRotationDownload`, `aRotationForOldSettingsIsDropped`
7. **One folder:** `ImageRepository.isCurrent`, `prepare`.
   Tests: `aDownloadLandsInTheFolderChosenMeanwhile`, `aLookupWaitingForDeletionDoesNotUseThePreviousFolder`,
   `noScreenGetsAFileFromTheFolderInUseBefore`, `aChoiceBeingDimmedWhileTheFolderChangesIsSetFromTheNewOne`,
   `aRotationThatListedTheFolderInUseBeforeIsDropped`, `aFileHandedOutBeforeAFolderChangeIsOutdated`,
   `aDimmingSwitchDuringAFolderChangeRemembersNoFileInTheOldFolder`
8. **Dimming:** `WallpaperStore.updateDimming`.
   Tests: `onlyTheLastOfSeveralQuickDimmingSwitchesCounts`,
   `switchingDimmingWhileAnImageIsSetOnOneDisplayRecordsBoth`
9. **Deletion:** `removableFiles`, `FileActivity.withDeletion`, `Desktop.removeOwnFiles`.
   Tests: `RetentionTests`, `cleanupKeepsFavoritesShownAndReplacedFiles`,
   `onlyTheRecordedFileIsDeletedNeverAFolderInItsPlace`, `aFileOnAnotherDriveWithTheSameNameIsKept`
10. **No deletion on incomplete knowledge:** `removableFiles`, `runCleanUp`.
    Tests: `aListSetAsideByTheCleanupKeepsItsImages`, `anUnreadableSetAsideCopyStopsTheCleanup`,
    `cleanupKeepsTheFileOfAnImageThatIsBeingSet`
11. **Existing data survives a failure:** `DurableFile`, `Desktop.writePartial`, `Desktop.publish`.
    Tests: `anOversizedSaveLeavesTheLastReadableFavoritesIntact`, `aDamagedFavoritesFileKeepsTheFavoriteImages`,
    `aRecordThatCantBeReadIsNeverOverwritten`, `aFileDoesNotGetItsNameIfItsRecordCantBeSaved`
12. **Folder access:** `FolderAccess`, `ImageLease`. Tests: `FolderAccessTests`
13. **Quitting:** `stop`, `FileActivity.close`.
    Tests: `aWriterCanBeJoinedDuringShutdownButNotRestarted`, `quitDrainsTheFinalRecordOfACopy`

## Concurrency

The target uses Swift 6 with `defaultIsolation(MainActor.self)`: everything runs on the main actor unless marked
otherwise. What could block the UI runs elsewhere (`@concurrent`):

| Work | Where |
|---|---|
| requests and transfers | `WallpaperClient`, `URLSession` |
| reading, writing, copying and decoding images, listing the folder | `Desktop` |
| file checks that could hang on a dead network drive | `ImageFileChecks` |
| scanning for the cleanup, deleting | `ImageFileChecks`, `Desktop.removeOwnFiles` |
| lists and the record of files | a serial queue each, so reading a list never waits for the record |

Three short checks remain on the main actor: which images are Wallglobe's when dimming is switched, whose file it is
when a name turns out to be taken, and whether a chosen folder is on the right drive when it is opened.

### After an `await`

The main actor keeps code in order only *between* suspension points. After each `await`, a guard tells whether the
result still counts:

| Guard | Asks | Prevents |
|---|---|---|
| `ApplyArbiter.isCurrent`, `canReapply` | Is this request still the latest for its displays? | a slow download replacing a newer choice |
| `ApplyArbiter.canRotate`, `lastRotation` | Same rotation settings, no new image since? | rotating with old settings or twice in one interval |
| `ImageRepository.isCurrent` | Same folder? | files of the old folder on the desktop |
| `generation` | Same source and region? | results of the old feed in the new one |
| `dimInDarkMode` | Still switched the same way? | an older switch having the last word |
| `RefreshQueue` request identity | Is this still the active check? | a late end clearing the next check |
| `GalleryState.revision` | Still the same selection? | a save panel for an earlier image |

### Reading, writing and deleting files

`FileActivity` keeps the three apart:

- Whoever reads or writes a file reserves its path. The cleanup skips reserved paths.
- Readers and writers wait for a deletion that is running, if it concerns their files; writers register before they
  wait. Only previews and the search for missing favorites don't wait. A drive that stopped responding therefore
  only holds up its own files, and quitting waits for writers at most 10 s.
- A file that got its name after a cleanup started scanning is left out of that cleanup.
- After `close` no new write or deletion starts. Running writers are still awaited.

### Overlapping work

- **Checks and applying are counted separately** (`refreshing`, `applying`), so *Set as Wallpaper* stays usable during
  a background check.
- **A folder change or a dimming switch** doesn't wait for anything, see [Swapping files](desktop.md#swapping-files).
- **Loading a history** happens in the background. A check waits for it before merging new images; switching feeds
  cancels it.
