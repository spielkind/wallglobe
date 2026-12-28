# Security policy

## Supported versions

Only the latest release (and the current `main` branch) receives fixes.

## Reporting a vulnerability

Please **do not open a public issue** for security problems. Report them privately via
[GitHub's private vulnerability reporting](https://github.com/spielkind/wallglobe/security/advisories/new).
You can expect a first answer within a week. Fixes are released as a patch version and
disclosed in a security advisory; reporters are credited unless they prefer otherwise.

## What Wallglobe does – and doesn't

**Network.** Wallglobe only makes HTTPS `GET` requests to:

| Host | Purpose |
|---|---|
| `www.bing.com` | Bing feed (`/HPImageArchive.aspx`) and images (`/th?id=…`) |
| `fd.api.iris.microsoft.com` | Windows Spotlight feed |
| `res.public.onecdn.static.microsoft` | Windows Spotlight images |

This list is enforced in code ([WallpaperClient.swift](Sources/Wallglobe/WallpaperClient.swift)):
every request and every redirect is checked against it (exact host, `https`, standard port, no user
name or password in the URL), image URLs from the Spotlight feed included. Responses are limited in
size while they are received (feeds 2 MB, images 30 MB), and images are only kept if they are
complete JPEGs of at most 10,000 pixels per side and 40 megapixels. Requests carry no cookies and no cache; the only
headers Wallglobe sets are a generic `User-Agent: Wallglobe` (no version, no OS) and `Accept-Language: en`;
besides the feeds' fixed parameters and the image's own identifier, the only value from you is the chosen
region.

**When it connects.** Bing publishes one image a day, at midnight in the chosen region. Wallglobe
reads that time from the feed and checks once shortly after it – and, if the image isn't there yet,
every 30 minutes until it is. In practice that is one or two feed requests a day plus one image.
Spotlight is checked once a day. Retrying a pending image uses the same image without another feed
request while the feed is current. The check runs when macOS schedules background work (about
hourly, coalesced with other work), on wake and on unlock – but only uses the network when a check
is due, and not again for at least 10 minutes after an attempt. An attempt without a network
connection doesn't count as a failure. Background checks and downloads don't wait for a network:
they stay quiet and try again on wake, at the next scheduled check or when the network returns. A
pending image from a current feed can be retried immediately. Automatic downloads only use a network
that is neither in Low Data Mode nor expensive (personal hotspot, cellular). *Refresh now*, changing
source or region (to Spotlight only if it wasn't checked that day) and browsing images that aren't cached
yet connect right away. Spotlight has no
small previews, so its 4K image (about 2 MB) is loaded, and kept in the image folder, once you stay on it
for a moment while browsing. Like automatic downloads, that doesn't happen on an expensive network or in
Low Data Mode; there it is only loaded when you click *Show Preview* or use the image.

**Sleep.** Wallglobe never keeps the Mac awake or wakes it: it takes no power assertion and uses no
timers. Background checks are scheduled by macOS and deferred when macOS asks for it; when the Mac
goes to sleep, the screens sleep or another user takes over, running background downloads are
cancelled and nothing new starts until the user is back – except a refresh you asked for that was
waiting behind a background check, which still runs when the Mac goes to sleep (it is dropped when another
user takes over).

"Learn more" only accepts `https` links and opens them in your browser – Wallglobe itself never
loads web pages. There is no analytics, crash reporting, update check or account.

**Your wallpaper.** Wallglobe only sets the wallpaper when you ask for it (*Set as Wallpaper*, *Random
Wallpaper*, the Shortcuts actions), for *New image of the day* (on by default: once when a new image is
published), for a setting you turned on (rotation; *Dim in Dark Mode* swaps its own images for their
variant), and when you change the image folder (its images on screen move along – not where you set another
picture meanwhile). macOS lets apps change only the active Space of each display, so with automatic changes
on Wallglobe also puts the image on other Spaces and newly connected displays when they become visible, but
only where the macOS default desktop, an earlier Wallglobe image (in its folder) or a picture that no longer
exists is shown – a missing picture on an external drive or share (anything under /Volumes, automounted
shares, also through a link) still counts as yours, as the drive may just not be mounted right now or
another one of the same name may be, and so does one whose folder can't be looked at. Anything else – your
own pictures, pictures from other folders and Apple pictures you picked – is left alone.

**Sandbox.** The app runs in the macOS App Sandbox with these entitlements only
([Wallglobe.entitlements](Resources/Wallglobe.entitlements)):

- `network.client` – outgoing connections (no server)
- `assets.pictures.read-write` – the Pictures folder, for the default image folder
  `~/Pictures/Wallglobe` (the entitlement covers the whole Pictures folder; Wallglobe only reads and
  writes its own subfolder)
- `files.user-selected.read-write`, `files.bookmarks.app-scope` – *Save a copy* and a custom
  folder, only where you pick it in a dialog

*Share* hands the image file to the macOS share service you pick (AirDrop, Mail, …); Wallglobe itself
sends it nowhere and needs no entitlement for it.

Downloads are written to a temporary file and moved into place only if no file of that name exists
(on exFAT and FAT drives: copied into a new file that is created only if the name is free) – Wallglobe
never overwrites a file on its own; *Save a copy* replaces a file only after you confirmed that in the save
dialog. It only deletes files it downloaded itself (and its own temporary `.<name>.<UUID>.partial` files
of an interrupted download, by name and once they are older than 10 minutes; in its own data folder also
`.<list>.json.<UUID>.tmp` files of an interrupted save and set-aside `.broken-*` copies beyond the newest three): it records each one with its file
identity (the drive's UUID, the file number and its creation time, all read from the open file itself) in a record
that is on disk before the file gets its name (on exFAT and FAT drives: as soon as the copy is complete),
so a file you put at the same path later is never deleted – also not on another drive mounted in the
same place. Files on a drive without a readable UUID, and files recorded by versions before 0.4.0 that
aren't on the startup disk, are never deleted automatically. While a history or the favorites can't be
read, or the record can't be read, nothing is deleted; images named in a damaged list or in one of its
newest 3 set-aside copies are kept. Before deleting, it moves the
file into a private folder next to it and checks it there; a file that took its place meanwhile is
put back untouched (under a "recovered" name if its name is taken again), and anything a crash left
in that folder is put back – never deleted – at the next launch, or once the drive is back, in the image
folder in use then (in another folder, e.g. the default one after switching to a custom folder, it stays
in the hidden `.wallglobe-trash` folder there).
Automatic cleanup is off by default. A duration (1, 3 or 12 calendar months) additionally requires an
image date strictly before the cutoff. *Only current images* has no minimum age. Both keep all
favorites, every feed history, current wallpapers and recent desktop paths. The preview is read-only;
cleanup checks eligibility again, including file identity. Folders, links, saved copies and files with other names are never
deleted. Everything read from the feeds or from the stored history is validated before it is used
in a file name or a URL.

**Code.** The app is a single SwiftPM executable target in [Sources/Wallglobe](Sources/Wallglobe)
with no third-party packages. The [architecture guide](docs/architecture.md) maps responsibilities
to the files that implement them.

## Verifying releases

Releases are built by the [release workflow](.github/workflows/release.yml) on GitHub's runners.
It only runs for a signed, annotated tag on `main` whose signature GitHub has verified, and only if
CI passed for that commit. Tests and the build run in a job without any write permission. Releases
are immutable once published.

Verify a download **before** you unzip it – that it was built from this tag by this repository's
release workflow, on GitHub's own runners:

```sh
gh attestation verify Wallglobe-X.Y.Z.zip --repo spielkind/wallglobe \
  --signer-workflow spielkind/wallglobe/.github/workflows/release.yml \
  --source-ref refs/tags/vX.Y.Z --deny-self-hosted-runners
```

The Sigstore bundle `Wallglobe-X.Y.Z.sigstore.json` is attached as well, so you can verify with
`--bundle Wallglobe-X.Y.Z.sigstore.json` without fetching the attestation from GitHub (fully offline
verification also needs Sigstore's trusted root, see `gh attestation trusted-root`). The
`.sha256` file is only a checksum, not a proof of origin.

The app is signed ad hoc with the hardened runtime, not with an Apple Developer ID, so it is
not notarized. Its designated requirement is pinned to the bundle identifier, so macOS keeps
treating updates as the same app (sandbox container, folder access, login item). The flip side:
this is not a publisher signature – another ad-hoc-signed program with the same identifier would be
treated as Wallglobe by macOS too (an attacker needs local access to install it).

The Homebrew cask removes the quarantine flag so that the app starts without a Gatekeeper prompt.
It checks the zip against the SHA-256 checksum in the cask, which the release workflow writes to
[spielkind/homebrew-tap](https://github.com/spielkind/homebrew-tap) (protected against deletion and
force pushes); it does not check the attestation – run the command above if you want to, or build
Wallglobe yourself from source (see the README).

## Supply chain

- All GitHub Actions are pinned to commit SHAs (enforced by the repository settings) and pre-commit
  hooks to commit SHAs. Dependabot proposes updates after a 7-day cooldown; only patch and minor
  updates of GitHub Actions are merged automatically after all checks passed, everything else is
  reviewed by hand.
- Every push and pull request is scanned for secrets with [gitleaks](https://github.com/gitleaks/gitleaks)
  (a pinned, checksum-verified release, whole history); workflows are checked with
  [zizmor](https://github.com/zizmorcore/zizmor) and actionlint.
- GitHub secret scanning with push protection, Dependabot alerts and security updates and CodeQL
  code scanning are enabled: GitHub Actions on every change, Swift weekly and before a release.
- `main` changes through pull requests with passing checks and signed commits; release tags must be
  signed, can only be created by the maintainer and can't be moved or deleted. As repository admin,
  the maintainer can bypass these rules.
- The Homebrew tap token is a fine-grained token for the tap only, stored in a deployment
  environment that only release tags (`v*`) can use.
