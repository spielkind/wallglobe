# Contributing

Thanks for your interest! Bug reports, ideas and pull requests are welcome – please check the
open issues first. For security problems see [SECURITY.md](SECURITY.md). Please follow the
[Code of Conduct](CODE_OF_CONDUCT.md); how decisions are made is described in
[GOVERNANCE.md](GOVERNANCE.md), how the app works in
[docs/architecture.md](docs/architecture.md).

Wallglobe should stay **small, private and dependency-free**: no third-party packages, no new
network hosts or entitlements without a very good reason (and an update of SECURITY.md).

## Development setup

Requires macOS 26 and Xcode 26 (CI and releases build with Xcode 26.6). Open `Package.swift` in
Xcode, or use the command line:

```sh
swift build && swift test                # Xcode 26+ required
swift run Wallglobe                      # run without bundling (no sandbox, no menu bar item: UI in a window)
swift run Wallglobe --snapshot <dir>     # debug builds: capture the menu and the settings window as PNG
                                         # files and quit (shows a few windows briefly; the terminal needs
                                         # Screen Recording permission)
  [--source spotlight] [--market en-US]  # (fetches the feed into temporary folders, never changes
                                         #  the wallpaper or the app's settings)
  [--sample <jpeg> [--title <text>]      # local images instead of the feed, no network; each further
    [--caption <text>] [--credit <text>]]…  # sample adds a gallery shot (menu-2-*.png, …)
  -AppleLanguages '(en)' -AppleLocale en_US  # English texts and dates for the README screenshots
swift scripts/make-banner.swift <jpeg>   # README banner from a photo and the app icon
scripts/strings.sh                       # add new UI texts to Resources/Localizable.xcstrings
scripts/build.sh install                 # build the .app, sign ad hoc, install and start it
scripts/verify-app.sh <app or zip>       # check a built app or release zip (build.sh runs it too)
uvx pre-commit@4.7.0 install             # gitleaks, typos, swift-format, actionlint, zizmor, shellcheck, …
```

Code style is checked with `swift format lint --strict --recursive Sources Tests`
(`swift format --in-place --recursive Sources Tests` fixes most issues). The tests cover feed
parsing, hostile input, URL and file rules, the check schedule, favorites, rotation and dimming; they
must not use the network, the real desktop or `~/Pictures` (use `TestSandbox` and `StubService`).

Texts are in English in the code and translated in `Resources/Localizable.xcstrings` (English,
German). After adding or changing UI texts, run `scripts/strings.sh` and add the German translation
(in Xcode's String Catalog editor or in the JSON). The app follows the system language.

The app icon is an Icon Composer document (`Resources/AppIcon.icon`, editable in Xcode's Icon
Composer); `scripts/build.sh` compiles it with `actool`, `scripts/make-icon.sh` renders
`docs/images/icon.png` for the README.

## Pull requests

- One topic per pull request; link the issue (`Closes #12`).
- Add tests for new behaviour.
- Add a line to `CHANGELOG.md` under *Unreleased* for user-visible changes.
- Sign off your commits (`git commit -s`) to certify the
  [Developer Certificate of Origin](https://developercertificate.org), and sign them
  (`git commit -S`, or `commit.gpgsign = true`) – `main` only accepts signed commits.
- Use a [Conventional Commits](https://www.conventionalcommits.org/) title
  (`feat: …`, `fix: …`, `docs: …`, `ci: …`, `chore: …`) – pull requests are squash-merged and
  the title becomes the commit message.

CI must pass before merging: secret scan, lint (pre-commit, swift-format) and the build and
tests on macOS.

## Dependency updates

There are no app dependencies. Dependabot proposes updates of the GitHub Actions (weekly) and
pre-commit hooks (monthly, pinned to commit SHAs with `pre-commit autoupdate --freeze`) after a
7-day cooldown. Patch and minor updates of GitHub Actions are merged automatically once all checks
pass; major updates and pre-commit hooks – which run on contributors' machines – are reviewed by hand.

## Releasing

`main` only changes through pull requests, so a release is a pull request plus a tag on the
merged commit:

```sh
git switch -c release/X.Y.Z
# Resources/Info.plist: set CFBundleShortVersionString to X.Y.Z
# CHANGELOG.md: rename "Unreleased" to "[X.Y.Z] - YYYY-MM-DD", add a new empty "Unreleased"
git commit -sS -am "chore(release): X.Y.Z"
git push -u origin release/X.Y.Z && gh pr create --fill
# after the squash merge and green CI on main:
git switch main && git pull
git tag -s vX.Y.Z -m "vX.Y.Z" origin/main
git push origin vX.Y.Z
```

The tag must be signed (`git tag -s`) and point to the merged commit on `main`; GitHub has to show
it as *Verified*. Release tags are protected by a ruleset: only the maintainer can create them, and
they can't be moved or deleted. The tag triggers the [release workflow](.github/workflows/release.yml):

1. **verify** – the tag is signed and on `main`, CI passed for that commit, the tag matches the app
   version and the changelog has a section for it;
2. **build** (no write permissions) – tests, a universal build, and a check of the zip exactly as
   it is shipped (`scripts/verify-app.sh`: architectures, signature, designated requirement,
   entitlements, resources, smoke test);
3. **release** – attests the build provenance and publishes an immutable GitHub release with the
   changelog section (a draft left by an interrupted run is replaced; an already published release
   is left alone, and the cask gets the checksum of the published zip);
4. **homebrew** – updates the cask in [spielkind/homebrew-tap](https://github.com/spielkind/homebrew-tap)
   using the `HOMEBREW_TAP_TOKEN` secret of the `homebrew` environment (a fine-grained token with
   *Contents: read and write* on that repository only; only `v*` tags can use the environment).
   If it fails, *Re-run failed jobs* repeats just this step.

If CI was still running when the tag was pushed, wait for it and re-run the workflow (the latest
completed run of the CI workflow on `main` for the tagged commit must have succeeded).

The Xcode version is pinned in `.github/workflows/ci.yml`, `release.yml` and `codeql.yml`
(`xcode-select`); update all three and this file together.
