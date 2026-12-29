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
    [--caption <text>] [--credit <text>]]…  # sample adds a gallery shot (menu-2-*.png, …; at most 8
                                         #  samples with Bing, 12 with Spotlight)
  -AppleLanguages '(en)' -AppleLocale en_US  # English texts and dates for the README screenshots
# e.g. the README screenshots, in one command:
#   mkdir -p snapshots && swift run Wallglobe --snapshot snapshots --source bing --market en-US --sample photo.jpg --title "A title" --caption "A caption" --credit "© Someone" -AppleLanguages '(en)' -AppleLocale en_US
swift run Wallglobe --ui-check           # debug builds: open the settings window, click each pull-down menu
                                         # and check it opens and stays open, and that the save panel comes
                                         # to the front and opens only once; exits 1 if not (CI runs it;
                                         # temporary settings, no menu bar item – with CI=true it also
                                         # clicks a menu bar item of its own: the gallery panel has to open
                                         # below the menu bar and close with Esc, a click on the icon and on
                                         # losing the keyboard, the right-click menu has to open and end
                                         # its click, and the share picker has to hold the
                                         # gallery until it closes; not on a Mac with a menu bar manager,
                                         # which would keep that item)
swift scripts/make-banner.swift <jpeg>   # README banner from a photo and the app icon
scripts/strings.sh                       # add new UI texts to Resources/Localizable.xcstrings
scripts/build.sh install                 # build the .app, sign ad hoc, install and start it
ARCHS="$(uname -m)" scripts/verify-app.sh build/app.noindex/Wallglobe.app  # local native build
scripts/verify-app.sh <release.zip>      # release zips must contain both architectures
uvx pre-commit@4.7.0 install             # gitleaks, typos, swift-format, actionlint, zizmor, shellcheck, …
```

Code style is checked with `swift format lint --strict --recursive Sources Tests Package.swift`
(`swift format --in-place --recursive Sources Tests` fixes most issues).

### Translations

Texts are in English in the code and translated in `Resources/Localizable.xcstrings`, the phrases for Siri in
`Resources/AppShortcuts.xcstrings`. The app follows the system language.

- **Correct a translation:** change it in one of these files, in Xcode's String Catalog editor or in the JSON, and open
  a pull request. An issue with the better text is just as welcome. Apart from English and German, no native speaker
  has checked the translations yet.
- **Add or change a text:** run `scripts/strings.sh`, then translate the text into every language. Add a comment if it is
  ambiguous on its own.
- **Add a language:** add it to `CFBundleLocalizations` in `Resources/Info.plist` and its plural forms to
  `scripts/check-translations.py`, then translate both files. Use Apple's own terms for macOS in that language.
- `scripts/check-translations.py` tells what is missing. It runs in CI and with the pre-commit hooks.

### Icon and website

The app icon is an Icon Composer document (`Resources/AppIcon.icon`, editable in Xcode's Icon
Composer); `scripts/build.sh` compiles it with `actool`, `scripts/make-icon.sh` renders
`docs/images/icon.png` for the README.

The website in `site/` is plain HTML and CSS with one small script for the language; change the English and the German page (`site/de/`) together.
Preview it with `python3 -m http.server -d site` at `http://localhost:8000`. After changing the icon or
screenshots in `docs/images`, run `scripts/site-images.sh` (needs `cwebp`). Pushes to `main` publish it.

## Tests

The tests (Swift Testing, `Tests/WallglobeTests`) cover the app's logic: feed parsing and hostile input,
the network client (allowlist, redirects, size limits, HD fallback, cancellation – answered by a
`URLProtocol` stub), URL and file rules, deleting only Wallglobe's own files, the check schedule, and
the store end to end – setting wallpapers per display, the daily image and a user's choice or a feed
switch superseding it, refresh failures with and without a network, sleep and wake, network changes,
re-applying on new Spaces and displays, rotation, random picks offline, favorites, folder changes,
dimming, previews, cleanup, data of earlier versions and the Shortcuts actions.

They must not change anything outside temporary folders and settings: no network, never the real
desktop (`TemporaryStoreTests` only reads the screens, as `WallpaperStore.temporary` does), no
`~/Pictures`, no `UserDefaults.standard`, no login items, no windows or menu bar items. Use
`TestSandbox` – its store runs on its own settings suite and folders, against made-up screens
(`FakeDesktop`) and system events and schedulers of its own (`TestSystem`) – with `StubService` or
`ScriptedService` for the network. The store gets these through `WallpaperStore.init` (`desktop`,
`system`); the Shortcuts actions do their work in a static `run(_:)` that tests call with such a store.
Tests that need volumes (exFAT and FAT drives, another drive mounted in the same place) are opt-in locally:
`WALLGLOBE_VOLUME_TESTS=<folder> swift test --filter VolumeTests` creates and mounts disk images of their
own in that folder (not browsable, removed afterwards). Normal local test runs never mount anything.
The disposable GitHub-hosted macOS runner runs them separately after coverage.
The exFAT/FAT code path (no `RENAME_EXCL`) is also tested without volumes: `FileTestSeams.withoutExclusiveRename`
(a task-local) makes the code take it on any drive.
A sandbox holds a lock on its folder until it is removed (like `WallpaperStore.temporary`), so a test run
only clears away the leftovers of runs that have ended.

CI measures line coverage and shows it per file and in total in the job summary; the covered lines
are uploaded as the `coverage-<commit>-<attempt>` artifact (7 days). The UI-only files – `MenuView`,
`MenuPanel`, `FilePanels`, `StatusItem`, `WallglobeApp`, `Snapshot` and `UICheck`, SwiftUI views and AppKit glue – are
left out. `--snapshot` and `--ui-check` cover rendering, pull-down menus, the panel opening and
closing, the save panel, the right-click menu and the share picker's hold. In addition, XCUITest clicks
the real menu bar button, browses two offline samples by mouse and keyboard, checks Esc, opens Settings
by Control-click and dismisses the share picker without sharing. The test host has its own bundle ID and
temporary data. It is not part of the Swift package. **Run only on a disposable Mac or VM**, not on a
desktop with a menu bar manager that remembers test items:

```sh
xcodebuild test -project Tests/UI/WallglobeUI.xcodeproj -scheme WallglobeUI \
  -destination 'platform=macOS' -parallel-testing-enabled NO
```

Real share services and integration with menu bar managers still need a separate check.
The build fails if the total line coverage of the rest drops below the minimum
in `.github/workflows/ci.yml` (`MIN`, currently 91 %). Keep it one to two points below the measured total
(92.09 % for 0.6.0), so that small changes in how lines are counted don't fail the build, and raise it
when coverage goes up. What stays uncovered is mostly what only works in the running app: opening Finder
or the browser, the system's network monitor and setting the real desktop.

For pull requests, the macOS runner also uploads `screenshots-<commit>-<attempt>` with light and dark
captures of the real panel and settings, made with two local NASA samples. Inspect these instead of running
a second copy on a Mac with a menu bar manager. With Swift 6.4 you can stress a specific Swift Testing
case locally, e.g. `swift test --filter onlyOverlappingDisplayPicks --maximum-repetitions 5 --repeat-until fail`.

Locally, with either build system (the test bundle is `.build/debug/WallglobePackageTests.xctest` with the
native one, `.build/out/Products/Debug/WallglobeTests.xctest` with Swift Build):

```sh
swift test --enable-code-coverage
xcrun llvm-cov report "$(find .build -path '*.xctest/Contents/MacOS/*' -type f -perm -u+x | head -1)" \
  -instr-profile "$(find .build -name default.profdata | head -1)" \
  -ignore-filename-regex='(\.build|Tests)/|(MenuView|MenuPanel|FilePanels|StatusItem|WallglobeApp|Snapshot|UICheck)\.swift$'
```

## Static analysis

Besides the pre-commit checks:

- **CodeQL** (`.github/workflows/codeql.yml`) analyzes the workflows on every pull request. The Swift analysis
  needs a macOS runner for about 20 minutes, so it runs weekly and by hand, not on pull requests:
  `gh workflow run codeql.yml` (add `--ref <branch>` for a branch).
- **Periphery** (unused code) runs in CI on the index the test build wrote, configured in `.periphery.yml`; a
  declaration only the system uses (e.g. an App Intent's `description`) gets a `// periphery:ignore - <why>`.
  Locally, with the [release binary](https://github.com/peripheryapp/periphery/releases) after `swift test`:
  `periphery scan --skip-build --index-store-path .build/out` (`.build/debug/index/store` with the native
  build system).
- **SonarQube Cloud** ([project](https://sonarcloud.io/project/overview?id=spielkind_wallglobe)): the CI job
  `sonar` analyzes `main` and pull requests with the line coverage of the test run (converted by
  `scripts/sonar-coverage.py`), configured in `sonar-project.properties`. It needs the `SONAR_TOKEN` secret, so
  it is skipped for pull requests from forks; the project's automatic analysis is off. A failing scan (an
  outage, an expired token) doesn't fail CI, so it can't hold up a release; the analysis has its own check.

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
tests on macOS. Pull requests that only change documentation (`*.md`) or the website skip the macOS build.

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
# Use the number of the final release PR, not a moving branch tip.
merge=$(gh pr view PR_NUMBER --repo spielkind/wallglobe --json state,mergeCommit \
  --jq 'select(.state == "MERGED") | .mergeCommit.oid')
git fetch origin main &&
  git merge-base --is-ancestor "$merge" origin/main &&
  git worktree add --detach ../wallglobe-release-check "$merge" &&
  cd ../wallglobe-release-check
# Perform the checks below in that clean worktree, then verify the main CI run before tagging.
test "$(git rev-parse HEAD)" = "$merge" && test -z "$(git status --porcelain)" &&
  GITHUB_REPOSITORY=spielkind/wallglobe GITHUB_SHA="$merge" bash scripts/require-ci.sh &&
  git tag -s vX.Y.Z -m "vX.Y.Z" "$merge" &&
  git push origin vX.Y.Z
```

Before tagging, check by hand on a Mac what the tests can't (the App Sandbox and real drives): with the
release build installed (`scripts/build.sh install`), choose a folder on an external drive – an APFS one and
an exFAT or FAT USB stick – in an isolated test account. With *Always* selected, download a favorite
that was never set and is no longer in any feed history. Remove its star and preview *Only current images*.
Check that applying that rule removes the candidate, not a favorite, a file on screen, one of the last
16 applied paths, or a file of your own with a Wallglobe name. Don't use personal files as test data.

Also analyze the Swift code of the release: run `gh workflow run codeql.yml` once the release pull request is
merged and look at the code scanning alerts when it is done. The release workflow doesn't check this.

The tag must be signed (`git tag -s`) and point to the merged commit on `main`; GitHub has to show
it as *Verified*. Release tags are protected by a ruleset: only the maintainer can create them, and
they can't be moved or deleted. The tag triggers the [release workflow](.github/workflows/release.yml):

1. **verify** – the tag is signed and on `main`, CI passed for that commit, the tag matches the app
   version and the changelog has a section for it;
2. **build** (no write permissions) – tests, a universal build, and a check of the zip exactly as
   it is shipped (`scripts/verify-app.sh`: architectures, signature, designated requirement,
   entitlements, resources, smoke test);
3. **release** – attests the build provenance, rechecks CI just before publication (also on partial
   reruns) and publishes an immutable GitHub release with the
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
