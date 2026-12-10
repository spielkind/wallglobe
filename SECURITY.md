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
every request and every redirect to another host is checked against it, image URLs from the
Spotlight feed included. Requests carry no cookies, no cache and no identifiers apart from the
chosen region.

The feed is checked automatically at most hourly (Spotlight: once a day), on wake and on unlock
– after a failed attempt not again for 10 minutes. *Refresh now* and changing source or region
check right away. Images are only downloaded when they are new or you look at them.
"Learn more" only accepts `https` links and opens them in your browser – Wallglobe itself never
loads web pages. There is no analytics, crash reporting, update check or account.

**Your wallpaper.** Wallglobe only sets the wallpaper when you click *Set as Wallpaper*, or – with
*Change wallpaper automatically* on – once when a new image is published. While that option is
on it also puts the image on new Spaces and newly connected displays, but only where macOS's own
default picture or an earlier Wallglobe image is shown; a picture you chose in System Settings is
left alone.

**Sandbox.** The app runs in the macOS App Sandbox with these entitlements only
([Wallglobe.entitlements](Resources/Wallglobe.entitlements)):

- `network.client` – outgoing connections (no server)
- `assets.pictures.read-write` – the default image folder `~/Pictures/Wallglobe`
- `files.user-selected.read-write`, `files.bookmarks.app-scope` – *Save a copy* and a custom
  folder, only where you pick it in a dialog

It only deletes files it downloaded itself – it records each one when saving it – and only when
*Keep downloaded images* is off, the image is in no history any more and not on the desktop.
Folders, links and files with other names are never deleted.

**Code.** No third-party code: only Apple frameworks. The whole app is a few hundred lines in
[Sources/Wallglobe](Sources/Wallglobe) – easy to review.

## Verifying releases

Releases are built by the [release workflow](.github/workflows/release.yml) on GitHub's macOS
runners. It only runs for tags on `main` whose signature GitHub has verified. The zip has a signed
build provenance attestation; check that it was built by this repository's release workflow:

```sh
gh attestation verify Wallglobe-X.Y.Z.zip --repo spielkind/wallglobe \
  --signer-workflow spielkind/wallglobe/.github/workflows/release.yml
shasum -a 256 -c Wallglobe-X.Y.Z.zip.sha256
```

The Sigstore bundle (`Wallglobe-X.Y.Z.sigstore.json`) is attached for offline verification.

The app is signed ad hoc with the hardened runtime, not with an Apple Developer ID, so it is
not notarized. Its designated requirement is pinned to the bundle identifier, so macOS keeps
treating updates as the same app (sandbox container, folder access, login item). The Homebrew
cask removes the quarantine flag so that the app starts without a Gatekeeper prompt – it does not
check the attestation; run the command above if you want to. Or build it yourself from source
(see the README).

## Supply chain

- All GitHub Actions are pinned to commit SHAs (enforced by the repository settings); updates come
  from Dependabot after a 7-day cooldown.
- Every push and pull request is scanned for secrets with [gitleaks](https://github.com/gitleaks/gitleaks);
  workflows are checked with [zizmor](https://github.com/zizmorcore/zizmor) and actionlint.
- GitHub secret scanning with push protection, Dependabot alerts and security updates and CodeQL
  code scanning (Swift and GitHub Actions) are enabled.
- `main` only changes through pull requests with passing checks and signed commits; release tags
  must be signed and can't be moved or deleted.
