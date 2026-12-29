# Changelog

All notable changes to this project are documented in this file.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and the project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.9.0] - 2026-12-29

### Added
- Wallglobe in French, Spanish, Italian, Portuguese (Brazil), Japanese and Chinese (Simplified), also its actions in
  Shortcuts and the phrases for Siri. Corrections by native speakers are welcome.

### Changed
- The German texts name the default folder as the settings show it, `~/Pictures/Wallglobe`.

## [0.8.3] - 2026-12-28

### Changed
- Switching to Windows Spotlight fetches new images only if none were fetched that day. Before, each switch brought
  more. *Refresh now* still does.

### Fixed
- *Check for New Images* in Shortcuts no longer reports a failure if the source or region is switched meanwhile.
- An image isn't cleaned up while it is being shared, and *Get Current Wallpaper* hands over a copy of it.
- "1 file" instead of "1 files" in the settings.

## [0.8.2] - 2026-12-24

### Changed
- Spotlight previews load by themselves while browsing. *Show Preview* only remains on expensive connections and in
  Low Data Mode.
- *Refresh now* with Windows Spotlight adds images to the gallery and no longer changes the wallpaper each time.
- A photo set or added to the favorites in one Bing region also counts in the others.

### Fixed
- The gallery shows right after setting an image that it is the current wallpaper. Before, it took the previous one for
  it until it was opened again, which then couldn't be set again.
- After a switch of the source or region, the gallery starts at the newest image, not at one from the last visit.
- Images from other regions no longer start over at the newest day after the feed, and a photo that a region had on
  another day appears once.
- Bing images from Australia have the description as their title instead of "Info".
- A Spotlight image that comes again days later is listed with the day it came, not with an earlier one in between.
- The window no longer shrinks for a moment while another region loads.

## [0.8.1] - 2026-12-23

### Added
- Source and region can be switched in the gallery, on the picture next to the date.

### Changed
- Switching the source or region no longer changes the wallpaper right away. The gallery shows the new
  images; the wallpaper changes with the next new one, or when you set one.
- Internal: about a dozen flags, counters and guards are gone that newer checks had made unnecessary.

### Fixed
- A photo downloaded for several Bing regions appears once when browsing back, in rotation through the
  downloaded images and in *Random Wallpaper*.
- A change of the image folder that was interrupted because a drive was pulled goes on when the drive is
  back, for the wallpaper and the favorites.
- A drive or network share that stopped responding no longer holds up images in other folders, and no longer
  keeps Wallglobe from quitting.
- A display connected while the Mac was asleep, or while an image is being set on another display, gets the
  wallpaper.
- A check interrupted by sleep is made up for on waking up, not up to an hour later. A bad connection no
  longer delays checks by up to six hours.
- Switching on *New image of the day* without a network sets the newest image once it can be loaded.
- After *Random Wallpaper* showed an image from the archive, the gallery follows a switch of the source or
  region, and a check no longer loses the place in the list.
- Rotation no longer replaces a photo by the same photo from another region.

## [0.8.0] - 2026-12-23

### Added
- Browsing back in *Recent* no longer ends with the feed: the images of the chosen source that are
  already in the image folder follow, newest first, also offline.

### Changed
- Internal: the image folder, downloads, dimmed variants and the cleanup now have a single owner
  (`ImageRepository`), and the desktop is changed in one place only (`DesktopReconciler`). A file in use
  keeps its folder accessible and is safe from the cleanup. No changes to settings or stored file formats.

### Fixed
- Changing the image folder: setting an image on one display, unplugging a display or switching *Dim in
  Dark Mode* meanwhile no longer keeps the other images from moving, and an unplugged display keeps its
  image. If an image can't be moved, the menu says so.

## [0.7.2] - 2026-12-23

### Fixed
- A folder chosen on an external drive is no longer replaced by a folder of the same name on another
  drive with the same name. Wallglobe uses `~/Pictures/Wallglobe` until the chosen drive is back.
- Changing the image folder while a wallpaper is being downloaded or dimmed no longer sets a file from
  the previous folder: the choice is kept and set from the new one, also offline. A rotation that had
  already listed the previous folder is skipped.

## [0.7.1] - 2026-12-22

### Changed
- Internal: gallery navigation, preview caching, feed checks and competing wallpaper requests now
  have separate, independently tested rules. Shared downloads, file access and macOS events each
  have a single owner. No changes to the interface, settings or stored file formats.

### Fixed
- A late callback from a previous rotation schedule is ignored after the interval changes.
- A later wallpaper choice wins even while a shortcut is still loading a feed or listing files.
  Display sleep no longer causes a successful manual choice to be forgotten.
- Cancelling a refresh shortcut also stops its pending rotation from changing the desktop.
  Overlapping checks no longer skip a due rotation, and waking after unplugging a display
  takes the remaining screens into account.
- Cancelling a wallpaper shortcut releases the menu without waiting for the network. A shared
  download continues for anyone still waiting for it.
- Reopening the gallery shows the progress of a shared Spotlight download. A folder change
  still moves the current wallpaper if a new choice fails while loading.

## [0.7.0] - 2026-12-21

### Added
- Gallery navigation above the unobstructed 16:9 photo, a position indicator, local resolution and
  availability, and the last successful check. Secondary actions are grouped under More.
- A monochrome Wallglobe menu bar symbol, colored settings headers and a fixed 4K indicator for
  Windows Spotlight. Switching sources preserves your Bing resolution preference.
- Choose how long to keep downloaded images: always, a year, three months, a month or only current
  images. Settings shows disk usage and a preview before applying a cleanup rule. Your previous choice
  carries over. Favorites, histories and wallpapers in use stay protected.

### Fixed
- A save cannot replace the last readable favorites list with one too large to open. Missing archive
  additions and failed file records (including copies on exFAT/FAT) are retried on the next check.
- Favorites downloaded while a custom drive was unavailable follow it when it reconnects, even
  after a restart. The Favorites shortcut reports a failed save.
- A changed storage estimate needs confirmation again. Cleanup rechecks protection while removing
  images, and a drive temporarily mounted in another's place no longer erases its file records.
- A manual wallpaper now wins over a pending automatic download. Separate displays can finish their
  own choices independently, and a rotation doesn't start a new download after display sleep.
- The image of the day checks for an overdue update before using the cache. A successful rotation
  no longer masks a failed check in Shortcuts.
- Retrying a pending image no longer refreshes an otherwise current feed or replaces a Spotlight
  selection. A missing 4K version no longer causes repeated downloads of the same HD fallback.
- A slow Share request cannot reopen the picker for an earlier selection.
- The gallery reports the size of the actual JPEG. An HD response at a 4K URL no longer prevents
  a later upgrade. Offline rotation prefers the selected resolution when both sizes are present.
- Opening the gallery early restores its position. Save a copy (⌘S) works with More closed.
- A cancelled shortcut or an inactive session no longer sets a pending wallpaper. Daily changes
  respect manual choices in progress, and a failed choice no longer consumes the daily image.
- Installing a build from source restores the previous app when the new one fails to start.

### Changed
- Wallglobe loads saved histories off the UI thread and spaces out background checks after repeated
  feed failures. *Refresh now* remains available.
- Internal: cache probes are separate from the store. Tests control the handoff between downloads,
  and CI exercises the gallery and captures screenshots using offline samples.

## [0.6.2] - 2026-12-13

### Fixed
- Switching *Dim in Dark Mode* or the image folder while an image was being set could bring the previous
  image (or variant) back on the next Space switch – also when setting that image failed. Both now wait
  for the image being set (dimming only for one past its download, not behind a slow download), and with
  an image set on one display meanwhile the other displays' variants are remembered, too.
- Favorites and histories are flushed to the drive before they replace the old file, so a power loss is
  far less likely to leave them empty (empty favorites let the cleanup delete their images). A save that
  fails (or is refused because the file couldn't be read) is shown until the list is saved again (a
  history only while its feed is chosen); temporary files of an interrupted save are removed.
- Sharing: after a chosen service (Messages, Mail, …) has shared or was cancelled, the gallery closes
  instead of taking the keyboard behind another app; so does going elsewhere while the share menu is up (a
  click in another app, ⌘-Tab, Esc); a click in the gallery keeps it open.
- A picture of yours on a drive that isn't mounted right now (a network share after wake, under /Volumes,
  automounted or reached through a link, also when another drive of the same name is mounted there) is no
  longer replaced on other Spaces as if it had been deleted.
- A refresh you asked for while a background check was running is no longer dropped when the Mac goes
  to sleep (with another user active it still is: it could change that session's wallpaper).
- Two folder changes in a row could put back the previous images over one you picked in between; a
  picture you set in System Settings while the folder changes stays, and the other displays still move.
- The favorites, the current history and the archive (with the current images) are saved again with the
  next check after a save failed (a full disk, say) – also offline or if nothing in them changed.
- One malformed entry in the Windows Spotlight feed no longer drops the other images of that response.

### Changed
- The README states about 40 MB of memory (measured), the CI UI check also covers the share picker keeping
  the gallery open (and fails if the picker didn't come up), and tests pin the image file names of earlier
  versions.
- The README screenshots show the gallery in its real panel.
- CI also checks for unused code (Periphery) and analyzes `main` and pull requests on SonarQube Cloud, with
  the tests' line coverage (badge in the README); downloads in CI only follow https redirects, and `uvx` never builds packages from source.
- SECURITY.md, the architecture notes and CONTRIBUTING describe saving a copy over a file, temporary
  download files, leftovers of a crash and what the UI checks cover more precisely; SECURITY.md lists every
  way Wallglobe sets the wallpaper, and the README and architecture notes what *Random wallpaper* picks from.

## [0.6.1] - 2026-12-13

### Changed
- Internal cleanup: gallery previews of JPEG images are decoded by the JPEG decoder at a reduced size instead
  of being scaled through Core Graphics, which kept a copy of each in its image cache. This doesn't change
  the app's measured memory use (that cache is purgeable memory macOS doesn't count and frees itself) –
  only fewer cached images and a simpler decoding path.

## [0.6.0] - 2026-12-13

### Added
- **Share** an image – AirDrop, Messages, Mail and the other macOS share services – with the share button
  in the gallery. The gallery stays open while you pick where to share it.

### Changed
- The README explains how to give a Shortcuts action a global keyboard shortcut, and that updates come
  with `brew upgrade`. Sizes and memory use are up to date, and the architecture notes describe the
  gallery panel instead of the popover.
- Internal: the save and open panels, the Dock icon and the login item moved out of the store (and are now
  covered by tests), the cleanup is split into named steps, and AppKit callbacks whose thread isn't
  documented go to the main actor explicitly. Switching the Dock icon no longer holds the gallery with a
  2-second timer: the settings window comes back once the app is active again.

## [0.5.0] - 2026-12-12

### Changed
- The menu (the gallery under the menu bar icon) is a panel of its own instead of a popover, like the menus
  of other menu bar apps. It looks the same, opens centered below the icon and closes with Esc, a click
  elsewhere or when another app or menu takes over. It takes the keyboard without bringing Wallglobe to
  the front, so ← / →, Return and the shortcuts work right away.

### Fixed
- Menu bar managers like Bartender no longer record a second Wallglobe item: the popover, shown from the
  menu bar icon, took part in the menu bar's presentation of the icon. This replaces the workaround of
  0.4.3 and 0.4.4.

## [0.4.4] - 2026-12-12

### Fixed
- The menu opens on the display with the menu bar icon and below the menu bar, also when the menu bar is
  hidden (full screen, auto-hide).
- The menu also closes when another Space comes up or the displays change, and reopens at once with
  VoiceOver or Voice Control right after closing.

## [0.4.3] - 2026-12-12

### Fixed
- Menu bar managers like Bartender could record a second Wallglobe item – shown as an extra icon – when
  the menu was opened or closed shortly after Wallglobe started (for example after `brew upgrade`). The
  menu now points at a window of its own under the menu bar icon instead of the icon itself, and closes
  on a click elsewhere (another app, the desktop, another menu bar item) as before.

## [0.4.2] - 2026-12-12

### Fixed
- After a right-click or ⌃-click on the menu bar icon, Wallglobe stayed stuck in that click once its menu
  closed: it no longer took a quit request, so `brew upgrade` couldn't quit it and the old version kept
  running. The menu now opens when the button is released.

## [0.4.1] - 2026-12-11

### Fixed
- The Region and Rotate menus in the settings closed again as soon as they opened.

## [0.4.0] - 2026-12-11

### Added
- Settings have a window of their own, *Wallglobe Settings* (⌘,), opened from the menu's *Settings…*, the
  right-click menu and the app menu. It groups the options into Images, Wallpaper, Storage and General,
  fits its height to the options and the screen, and stays in front when the Dock icon is switched. The
  link to approve *Launch at login* disappears as soon as it is approved in System Settings. Opening
  Wallglobe again (Spotlight, Finder) brings the window to the front while it is open.

### Changed
- The menu shows only the gallery; it no longer switches to the settings.
- Source and *Rotate through* are radio buttons; Region and Rotate are pull-down menus that open below
  their button.

### Fixed
- Menu bar managers like Bartender could record an extra Wallglobe item when a settings menu opened over
  the menu bar.
- *Set Image of the Day* now also shows that image in the gallery.
- The Homebrew cask uses `postflight_steps` instead of the deprecated `postflight` block, so `brew` no longer
  warns about it.
- With *Keep downloaded images* off, a file of yours on another drive mounted where Wallglobe's folder had
  been (e.g. a second stick with the same name) could be deleted if it had the same name and file number as
  one of Wallglobe's images. Files are now recognised by the drive's UUID, file number and creation time.
  Images that earlier versions saved on another drive are kept rather than cleaned up automatically;
  delete them by hand if you no longer need them.
- A folder on an exFAT or FAT drive (most USB sticks) works: no image could be saved there before. Images
  are copied into new files there, so nothing is ever replaced; a file left half-written (e.g. when the
  stick was pulled) is not used – the menu says which file to delete.
- A damaged favorites or history file, or entries a newer version doesn't accept, no longer get their
  images deleted: the cleanup skips every image they (or the newest 3 set-aside copies) name, and entries
  that aren't accepted stay in their file.
- A Bing entry dated far in the future – also one an earlier version stored – no longer stops the automatic
  checks until that date.
- Feed texts are also limited in bytes, and Bing histories to 8 images (also ones stored before), so the
  stored lists can't grow too large to be read; only the newest 3 set-aside copies of a damaged list are
  kept.
- Re-applying the wallpaper on another Space or display no longer undoes an image chosen at that moment.
- German: clearer wording for *Rotate through*, *Show in Finder*, the login item, dimming and cleanup
  texts; VoiceOver reads the whole "Set as Wallpaper" action.
- The link to approve *Launch at login* names System Settings' current section, *Login Items &
  Extensions*.
- ⌘, opens the settings from the menu also without the Dock icon; ⌘W closes them also with Caps Lock on.
- VoiceOver reads the names of the menu bar symbols in Settings; Voice Control also accepts the full
  "Set as Wallpaper" label.
- Switching Spaces, loading the menu's previews and looking for or downloading an image check their files
  in the background, so a folder on a network drive that stopped responding no longer freezes the menu
  there.
- German: corrected thirteen translations with wrong words (such as the folder setting and several
  help texts).

## [0.3.3] - 2026-12-10

### Added
- *Set Image of the Day* is now also a button in the gallery, so it works with the keyboard, VoiceOver and
  when the menu bar icon is hidden.

### Fixed
- A background check that finds no network (e.g. right after wake) no longer counts as an attempt and pauses
  checks for 10 minutes; it runs again as soon as a network is back – also if it comes back while the
  failing check is still running – and missing favorites are fetched once the network is neither in Low
  Data Mode nor expensive. Background checks and
  downloads no longer wait for a network, so a download held up by Low Data Mode can't block *Set as Wallpaper*, and
  asking for an image that is being downloaded in the background starts your own download – which the
  background work then waits for, too.
- Choosing the current custom folder again no longer drops access to it; a folder on an external or network
  volume is picked up again once it is mounted, and resolving it never shows a prompt.
- Cleanup only deletes files Wallglobe recorded itself, moves each one aside and checks it there before
  deleting (a file that took its place meanwhile is put back, under a "recovered" name if needed, and
  anything a crash left aside is put back at the next launch), also works on exFAT and FAT drives, never
  deletes a folder, deletes nothing when
  a history can't be read, and no longer forgets a file written while it ran or one in a folder that is
  unavailable.
- An unreadable archive or favorites file is no longer overwritten; changing the favorites reads the file
  again first and shows an error if it still can't be read, instead of silently not saving.
- A download is recorded as Wallglobe's own before it gets its final name, in a file of its own in the app's
  container that is flushed to disk first (if it can't be written, the file isn't either; while it can't be
  read, nothing is deleted), so a crash can't orphan it. The record no longer lives in the settings, which
  the system saves later; it is taken over once. Leftover partial downloads are only removed once they are
  older than 10 minutes.
- A wallpaper that macOS can't report is no longer replaced automatically.
- Moving the folder, a random pick or rotation no longer overrides a wallpaper you set in the meantime.
- Switching folders back and forth no longer keeps an extra access to the first folder.
- Closing the menu stops loading a 4K Spotlight preview that nothing else needs; browsing away and back
  or reopening the menu while it loads shows its progress and then the preview.
- A download that is being cancelled is no longer joined by a new request.
- Two quick favorites changes after the favorites file couldn't be read no longer lose one of them, and
  quitting waits for them.
- Library changes made right before quitting are saved.
- Two writes of the same image share one write, so they no longer show an error or skip dimming.
- A cancelled download can no longer hang.
- Sleep, display sleep and fast user switching are tracked separately, so a background instance stays quiet
  while another user is active.
- Folder listing, copying, cleanup and library writes no longer block the menu.
- The display menu follows displays being connected or rearranged, and sets the image on the display
  chosen even if two identical monitors swapped places meanwhile.
- Save and folder dialogs are no longer covered by the popover.
- ← / → browse right after the menu opens and again after clicking the preview; buttons keep their focus
  rings, the preview shows its focus when Keyboard navigation is on, and switching to another app or a
  dialog and back no longer moves the focus.
- The actions row no longer cuts off longer translations of *Set as Wallpaper*.
- Hiding the Dock icon no longer closes the popover on a slow machine.
- A preview that finishes late no longer changes the cache of a closed gallery.
- `swift run` uses temporary settings and a folder of its own per run (never removed while the run is
  going) and never changes the desktop.
- German: fixed two translations.

### Security
- Releases verify the exact ZIP they ship: both architectures, and for each of them the signature,
  designated requirement, entitlements and hardened runtime; resources, Siri phrases and a launch test: the
  app starts, keeps running for 30 s and can be stopped (only its own process, by its PID).
- A full re-run of the release workflow uses its own build, not the first attempt's.
- The release gate requires a successful CI run for the tagged commit; a re-run of an already published
  release doesn't download its build (which may have expired) and takes the cask checksum from the
  published asset. If the release can't be looked up, the run fails instead of assuming it is unpublished.
- CI artifacts are kept per run attempt.
- Xcode is pinned in all workflows; zizmor also runs online in CI.

### Changed
- CI runs on `main` are never cancelled or replaced by a newer push.
- The installer in `scripts/build.sh` keeps the old app until the new one has started.
- `brew uninstall --zap` no longer lists a group container Wallglobe never used.

## [0.3.2] - 2026-12-10

### Fixed
- Bartender could show a second Wallglobe entry (the app icon) next to the real one: the menu bar item no
  longer carries an extra accessibility title, so menu bar managers identify it like any other item;
  VoiceOver still reads "Wallglobe"
- Builds without a bundle (`swift run`) no longer create a menu bar item that menu bar managers would
  remember; they show the window instead

## [0.3.1] - 2026-12-10

### Fixed
- Opening the menu made Bartender and other menu bar managers show a second Wallglobe icon (the menu's
  window was at the menu bar's own level)
- Temporary files that a crash or forced quit left behind while downloading are removed at launch

### Changed
- CI starts the packaged app as a smoke test, and tests read data stored by 0.1.1 and 0.2.0

## [0.3.0] - 2026-12-10

### Changed
- *Random wallpaper* picks from every downloaded image and every image of the current source from the last
  30 days (only the picked one is downloaded); offline it falls back to a downloaded image
- The README screenshots show the app as it looks (Liquid Glass, accent colors)
- Code scanning runs in its own workflow instead of GitHub's default setup, so a busy macOS runner queue no
  longer cancels it

### Fixed
- Bartender and other menu bar managers showed a second, empty Wallglobe entry after updating to 0.2.0;
  the menu bar item keeps the identity it had in 0.1 again
- After *Random wallpaper* or a rotation the preview shows the new wallpaper, also when it is an older
  downloaded image that is in neither list

## [0.2.0] - 2026-12-10

### Added
- Favorites: ☆ on the preview or ⌘D; kept offline and never cleaned up, browsable as their own list
- Rotation every 1, 3, 6 or 12 hours through the recent images, the favorites or all downloaded images
- Random wallpaper from the downloaded images, also offline
- Different image on each display (image of the day on the main display, the days before on the
  others), and *Set as Wallpaper* on a single display
- Dim in Dark Mode: a darker variant that macOS switches to with the appearance, like its own
  light/dark wallpapers
- Shortcuts actions: set the image of the day, set a random wallpaper, check for new images, add the
  wallpaper to the favorites, get the current wallpaper
- Right-click menu on the menu bar icon, and the title of the current image as its tooltip
- Keyboard shortcuts: ↩ set as wallpaper, ⌘D favorite, ⌘R refresh, ⌘S save a copy
- German translation (the app follows the system language)
- Tooltips with a short description for every setting
- Settings show the version, with a link to the source code

### Changed
- The menu bar item is a native status item with a popover instead of SwiftUI's `MenuBarExtra` – a custom position of the icon (⌘-drag) or its place in a menu bar manager has to be set once
  again
- "Change wallpaper automatically" is now called "New image of the day"
- The window shown when the app is opened again closes when you click elsewhere or press Esc, and
  opens on the current Space (also next to a full-screen app)
- ⌘, opens Wallglobe's settings

### Fixed
- The menu bar icon had a black background in menu bar managers such as Bartender and in the menu
  bar of full-screen apps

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

[Unreleased]: https://github.com/spielkind/wallglobe/compare/v0.8.1...HEAD
[0.8.1]: https://github.com/spielkind/wallglobe/compare/v0.8.0...v0.8.1
[0.8.0]: https://github.com/spielkind/wallglobe/compare/v0.7.2...v0.8.0
[0.7.2]: https://github.com/spielkind/wallglobe/compare/v0.7.1...v0.7.2
[0.7.1]: https://github.com/spielkind/wallglobe/compare/v0.7.0...v0.7.1
[0.7.0]: https://github.com/spielkind/wallglobe/compare/v0.6.2...v0.7.0
[0.6.2]: https://github.com/spielkind/wallglobe/compare/v0.6.1...v0.6.2
[0.6.1]: https://github.com/spielkind/wallglobe/compare/v0.6.0...v0.6.1
[0.6.0]: https://github.com/spielkind/wallglobe/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/spielkind/wallglobe/compare/v0.4.4...v0.5.0
[0.4.4]: https://github.com/spielkind/wallglobe/compare/v0.4.3...v0.4.4
[0.4.3]: https://github.com/spielkind/wallglobe/compare/v0.4.2...v0.4.3
[0.4.2]: https://github.com/spielkind/wallglobe/compare/v0.4.1...v0.4.2
[0.4.1]: https://github.com/spielkind/wallglobe/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/spielkind/wallglobe/compare/v0.3.3...v0.4.0
[0.3.3]: https://github.com/spielkind/wallglobe/compare/v0.3.2...v0.3.3
[0.3.2]: https://github.com/spielkind/wallglobe/compare/v0.3.1...v0.3.2
[0.3.1]: https://github.com/spielkind/wallglobe/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/spielkind/wallglobe/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/spielkind/wallglobe/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/spielkind/wallglobe/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/spielkind/wallglobe/releases/tag/v0.1.0
