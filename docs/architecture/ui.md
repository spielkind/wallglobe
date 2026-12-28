# User interface

[Architecture](../architecture.md) › User interface

**In short:** the views are SwiftUI, but the menu bar item, the panel and the windows are AppKit. Many choices
here look unusual. They avoid limits of macOS or of menu bar managers such as Bartender, which store every new
menu bar window they see as another Wallglobe item, for good.

## Rules for the menu bar

Keep these, or menu bar managers show phantom items:

| Don't | Do | Why |
|---|---|---|
| `MenuBarExtra` | `NSStatusItem` | no right-click, no tooltip, black background in Bartender |
| `NSPopover` at the icon | own panel (`MenuPanel`) | recorded as a second item |
| panel at status bar level | pop-up menu level | taken for a menu bar item |
| pop-up buttons (`Picker` with the menu style) | radio groups, segments, pull-down `Menu`s | their menu can reach over the menu bar |
| share picker from the right-click menu | only from the gallery | it would sit in the menu bar |
| naming the item (`autosaveName`) | the system's own name | managers identify items by it; a rename leaves an orphan |
| a status item without a bundle identifier | show the window instead | recorded for good |

Pull-down menus for *Region* and *Rotate* deviate from the Human Interface Guidelines on purpose.

Builds without a bundle identifier (`swift run`) work on temporary data and never change the desktop or the login item.
Leftovers are removed after a day, unless the run still holds its lock.

## The gallery panel

The panel is borderless and *non-activating*: it takes the keyboard without making Wallglobe the active app.
SwiftUI content is created when it opens and released when it closes.

**It closes** with Esc, a click on the icon, when it loses the keyboard, when displays or the Space change, and on a
click outside that doesn't move the keyboard, such as on the desktop. A global mouse monitor reports the latter
and ignores Wallglobe's own icon, whose action already toggles the panel.

**Its own save, open or share panel** keeps it open. Meanwhile it steps down to the normal level so it doesn't
cover them.

**Windows opened from it** activate the app with `activate(ignoringOtherApps:)`. The newer `activate()` is declined
while another app is active, and the window would open behind it.

**In a window.** Opening the running app again shows the gallery in a normal window, for Macs where the icon is hidden
by the notch or a manager. If the settings are open, they come to the front instead.
`applicationShouldTerminateAfterLastWindowClosed` is `false`, or closing the panel would quit the app.

**Layout.** Panels and windows don't propose a reliable size to SwiftUI, so views with only an aspect ratio and scroll
views can collapse to zero height. The preview therefore has a fixed size.

## Using the gallery

| Key | Action |
|---|---|
| ← / → | browse |
| ↩ | set as wallpaper |
| ⌘D, ⌘S, ⌘R | favorite, save a copy, refresh |
| ⌘, | settings |

- **Focus:** the preview takes it when the gallery opens, but not again after a switch to another app. It shows a border
  only with Keyboard navigation on. A click on it only takes the focus back; a double-click opens the image.
- **Previews** come from disk. For Bing, a missing one is fetched in a small size while browsing. Spotlight has no
  small images, so the 4K original (about 2 MB) is loaded once an image has been selected for 0.3 s. On an expensive
  connection or in Low Data Mode, *Show Preview* offers that instead. It stops when the menu closes, unless something
  else needs the image. Reopening the gallery shows a running download again.
- **Recent** starts with the feed's history. Further back follow the images of the archive that are from the same source
  and still in the folder. For Bing, only those older than the feed: other regions' images of the last days would start
  over at the newest day. They are looked up in one listing when the menu opens, and need no request.
- **New images:** after a switch of the feed, or a refresh while the newest image is selected, the gallery goes on to
  the newest one. Otherwise it stays where the user is.
- **One photo, several regions:** Bing gives the same photo another id in each region, and sometimes another day, so its
  name decides. The checkmark and the star count for all versions. Lists of downloaded images show it
  once, in the current region's version if there is one (`Plan.onePerPhoto`). The files stay separate, because sharing
  one would complicate the rules for deleting them.
- **Source and region** can be switched on the picture, too. That only changes the gallery, so trying them out is free.
  The menu isn't shown for favorites, which come from any source.
- **The size shown** is that of the best file on disk, not what its name says. An image that is in neither
  list, such as a random one of the other source, leaves the place in the list unchanged, so browsing continues there.
- **The checkmark** for the current wallpaper is read when the menu opens and after changes, not on every redraw. The UI
  reads no files while drawing.
- **Accessibility:** controls carry labels and values, help texts double as VoiceOver hints, and the preview offers
  *Open full size* as an action. The icon's description is "Wallglobe".

## Sharing

The gallery uses `NSSharingServicePicker`, not `ShareLink`: the picker and services such as Messages take the keyboard,
which would close the panel and the picker with it. `SharePicker` holds the gallery open until

- the picker is dismissed by a click in the gallery, which then gets the keyboard back,
- the service has shared or was cancelled; then the gallery closes, like a menu after a choice,
- the user goes elsewhere: another app, ⌘-Tab, or Esc. The picker's menu runs in another process, so Wallglobe never
  sees that Esc.

If the user has selected another image meanwhile, the picker for the earlier one doesn't open. The picker keeps the
image's lease, so the file isn't cleaned up while it is being shared.

## The settings window

An ordinary window that `AppDelegate` creates once and keeps. SwiftUI's `Settings` scene opens behind other apps if the
app has no Dock icon.

- **Height:** the form reports the height of its rows, the window takes it up to the height of the screen, then the form
  scrolls. The hosting controller must not size the window (`sizingOptions = []`): with a scroll view that ends in an
  endless layout loop.
- **First opening:** the window stays transparent until the height is known, at most 0.5 s, so it doesn't visibly grow.
- **Closing:** Esc or ⌘W. It stays open when another window gets the keyboard.
- **Launch at login** is read again when the window opens and when the app becomes active, because it can be changed in
  System Settings.
- **Dock icon:** without one, macOS hands the activation to another app a moment later. Wallglobe asks for it back, and
  the settings come to the front once the app is active. Nothing waits for that.

## Shortcuts

The actions in `Intents.swift` run in the app and use the same store. They wait for lists that are still being read,
but not for downloads of other favorites. macOS only lists them if the bundle contains `Metadata.appintents`, which
`scripts/build.sh` creates; the build fails if actions are missing.

## Screenshots

`--snapshot <dir>` (debug builds) shows the views in real windows and captures them with ScreenCaptureKit, because
offscreen rendering leaves out Liquid Glass and accent colors. It uses temporary data, never changes the desktop and
creates no status item. `--sample <jpeg>` replaces the feed with local images, so that screenshots need no third-party
pictures.
