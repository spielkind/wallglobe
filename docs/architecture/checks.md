# Checking for images

[Architecture](../architecture.md) › Checking for images

**In short:** many things can ask for a check, but `FeedSchedule` alone decides whether one is due. On most days
that means one or two feed requests. Only one check runs at a time.

## The feeds

| | Bing | Windows Spotlight |
|---|---|---|
| Feed host | `www.bing.com` | `fd.api.iris.microsoft.com` |
| Image host | `www.bing.com` | `res.public.onecdn.static.microsoft` |
| Sizes | 4K, HD and a small preview | 4K only |
| New images | daily at midnight in the chosen region | 4 random ones per request |
| History | the last 8 days, replaced each time | merged, newest first, at most 12 |
| Parser | `Bing.parse` | `Spotlight.parse` (JSON inside a JSON string) |

**Parsing.** Each entry is decoded on its own, and unusable ones are dropped: wrong types, missing fields, foreign
or non-HTTPS image hosts, duplicates, implausible dates. A Bing entry more than 36 hours ahead counts as
implausible, because it would postpone the next check until then. If no entry is usable, the check has failed
and the history stays. Texts become one line without control characters or direction overrides, with at most
500 characters *and* 2,000 bytes, since one character can carry any number of combining marks.

**Transfers.** `LimitedCollector` checks host and status before the body arrives and stops as soon as a limit is
exceeded: 2 MB for feeds, 30 MB for images. Images must be complete JPEGs of at most 10,000 px per side and 40
megapixels. The end of a transfer and the caller's wait can come in either order; the caller is resumed exactly once.

## The image model

- **`id`** identifies an image across launches: `bing-<asset id with market>` or `spotlight-<entityId>`.
- **`day`** is a calendar day, not a `Date`. For Bing it is the *region's* day: the feed's start time in UTC,
  rounded to the nearest UTC day, gives it whatever the Mac's time zone is. Spotlight images get the day they
  were first fetched. If one comes again, the gallery shows that day (`returnedDay`); its file keeps the name.
- **`published`** (Bing only) is the start time. The next image is expected 24 hours after the newest one.
- **`isValid`** checks everything that ends up in a file name or URL. It filters feeds *and* stored histories, so
  an edited file can't point outside the folder or to a link that isn't `https`.

## What asks for a check

| Trigger | Kind |
|---|---|
| Launch, hourly schedule, wake, unlock, network back | automatic; forced if there is no history at launch, or an image is outstanding when the network is back |
| *Refresh now*, *Retry*, *Check for New Images* | forced by the user |
| Source or region changed | replaces the running check. Forced for Bing; Spotlight is only asked if it is due. The desktop stays, see below |
| *New image of the day* switched on | forced; the newest image counts as outstanding until it is set |

*Set Image of the Day* waits for a running check and asks for one only if the feed is overdue. It picks from
images already published, never from one that starts later.

## What a check does

`FeedSchedule` turns the history, the settings, the recorded checks and the time into one step:

| | Newest image set, or not wanted | Newest image outstanding |
|---|---|---|
| **Feed not due** | nothing; a forced check fetches | set the image; a check by the user fetches |
| **Feed due** | fetch | fetch |

```mermaid
flowchart LR
    Ask["check requested"] --> Step{"FeedSchedule"}
    Step -->|nothing due| Done["done"]
    Step -->|feed due| Fetch["fetch, merge,<br/>save history"]
    Step -->|image outstanding| Set["set newest image"]
    Fetch --> Want{"newest wanted<br/>and not yet set?"}
    Want -->|no| Done
    Want -->|yes| Set
    Set --> Done
```

Every check, due or not, also retries lists that couldn't be saved.

**The feed is due when**

| Source | Condition |
|---|---|
| Bing | the next image should be out, and the last check was before that or at least 30 minutes ago |
| Bing without a publication time | the last check was an hour ago |
| Spotlight | the last check was on another day |
| both | never checked, the clock was set back, or the loaded history isn't the one last checked (`checkedImages`, per feed) |

"Should be out" is the earlier of the newest start plus 24 hours and the next plausible future start.

**Pauses.** After an attempt, automatic checks wait 10 minutes. Forced checks ignore that. An attempt interrupted by sleep
(which also ends an earlier pause) or made without a network doesn't count, so waking up or the network coming back makes up for it.

**The daily image is handled once.** `handledImages` remembers it for the feed, also when a successful choice for all
displays took its place. A failed attempt leaves it outstanding; retrying doesn't fetch other Spotlight images.

**Switching source or region is for trying out.** The first check of the new feed, or the first look at its list if it
isn't due, marks what was there at the time of the switch as handled, so the desktop only changes with the next image,
and a due rotation starts its interval again. Spotlight has other images for every request, so only the first check of
a day brings a new one. Switching back to it the same day shows its stored list without a request. What *Refresh now*
fetches later that day is there to browse and leaves the desktop alone. A feed left just now goes on where it was: an
image still outstanding there isn't lost. Once an image of another feed was handled, it counts as new again. If no
daily image was ever set, as on the first launch, the newest is set.

## One check at a time

`RefreshQueue` runs the check. Its phase is the only record of what the check is doing. The progress in the menu
follows *working*:

```mermaid
stateDiagram-v2
    [*] --> idle
    idle --> deciding: check requested
    deciding --> working: feed due or image outstanding
    deciding --> idle: nothing due or cancelled
    working --> idle: finished or cancelled
    idle --> deciding: a request was waiting
```

- **Waiting requests** are merged into one follow-up check. It is automatic only if all of them were, and forced if
  one of them was. It runs even if the first check made another fetch unnecessary, because rotation, favorites
  and network events may be waiting for it.
- **Cancelling:** a caller that gives up no longer counts. Only when the last one leaves does the work stop,
  including a rotation that would have followed. A new request never revives an abandoned one.
- **Joining and leaving use a lock**, because Shortcuts cancel from outside the main actor.
- **Each request gets its own result**, or that of the check that replaced it when the feed was switched. *Check for New Images* doesn't read the shared error text, which a later
  rotation may clear.

Tests: `RefreshQueueTests`, `cancellingTheLastShortcutReleasesTheMenuBeforeTheTransferReturns`,
`aCancelledRefreshShortcutCannotStartAnAutomaticApply`, `aRefreshCancelledDuringItsRotationCannotChangeTheDesktop`.

## Sleep

Wallglobe never keeps the Mac awake, never wakes it and has no timers. It uses `NSBackgroundActivityScheduler`,
which runs when it suits macOS and not while the Mac sleeps.

- System sleep, display sleep and an inactive user session are tracked separately. Automatic work resumes only
  when none of them holds.
- Each of them cancels an automatic check and its downloads. A check or download by the user keeps running.
- A check by the user that waits behind an automatic one starts right away on sleep, but is dropped when switching
  to another user.
- On return the store reads the displays before rotating, because sleep can interrupt a display change.
- A new image whose download was interrupted is retried at the next opportunity, not the next day.
- A replaced schedule can still call back once. Each schedule has an identity, so that call does nothing.

## Without a network

- **Automatic requests** don't wait for a connection and fail quietly, so they never block *Set as Wallpaper*.
- **Automatic image downloads** skip Low Data Mode, hotspots and cellular. Feeds are only a few KB and don't.
- **A check without a network** doesn't count as an attempt. It is repeated when `NWPathMonitor` reports a
  connection, which right after waking often takes a moment, or with the next wake or schedule.
- **When the network is back** and allows background downloads, missing favorites are fetched and an outstanding
  image skips the pause. If a check is still running, this happens right after it.
- **Requests by the user** may wait up to 5 minutes for a connection. Checks do so only without a history to show.
- **HD instead of 4K** is downloaded only if the 4K file is missing or unusable, never because of a network error. An HD
  copy that is already there is used, though.
