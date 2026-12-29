# Building and testing

[Architecture](../architecture.md) › Building and testing

**In short:** `scripts/build.sh` turns the SwiftPM build into an app, GitHub Actions tests every change and builds the
releases. The commands and the release steps are in [CONTRIBUTING.md](../../CONTRIBUTING.md).

## The app bundle

SwiftPM only builds a binary. The script does the rest:

```mermaid
flowchart LR
    A["swift build"] --> B["bundle,<br/>Info.plist"]
    B --> C["icon, texts,<br/>Shortcuts metadata"]
    C --> D["sign ad hoc,<br/>hardened runtime"]
    D --> E["install<br/>or zip"]
```

- **The signature** pins the designated requirement to the bundle identifier. Otherwise macOS would treat every update of
  an ad-hoc signed app as a new one, and the container, the folder bookmark and the login item would be lost.
- **Installing** swaps the app in `/Applications` and restores the old one if that fails.
- **The build folder** ends in `.noindex`, so Spotlight doesn't list the build next to the installed app.

## Releases

```mermaid
flowchart LR
    T["signed tag"] --> V["verify"]
    V --> B["build<br/>and test"]
    B --> R["GitHub<br/>release"]
    R --> H["Homebrew<br/>cask"]
```

| Step | Makes sure |
|---|---|
| verify | the tag is signed and on `main`, CI is green, version and changelog match |
| build | tests pass; runs without write permissions |
| release | the checksum matches, provenance is attested, the release can't be changed afterwards |
| homebrew | the cask is valid and never goes back a version |

## Tests

`swift test` needs neither the network nor the real desktop. Tests replace the outside world:

| Real | In tests |
|---|---|
| screens and wallpapers (`SystemDesktop`) | `FakeDesktop` |
| notifications, schedules, panels, Dock, login item (`SystemHooks`) | `TestSystem` |
| feeds and downloads (`WallpaperService`) | a stub; `ClientTests` use a `URLProtocol` stub |
| folders and settings | temporary ones (`TestSandbox`) |

| To check | Look in |
|---|---|
| one decision | the suite named after the type, such as `FeedScheduleTests` or `ApplyArbiterTests` |
| several parts together | `StoreTests`, `FeatureTests` |
| hostile feeds and damaged files | `RobustnessTests` |
| other drives: APFS, exFAT, FAT16, FAT32 | `VolumeTests`, with real disk images on the CI runner |
| network shares | only what differs, through `FileTestSeams` (no volume UUID, no exclusive rename); not a real share |

CI fails if the coverage of the logic drops below a [minimum](../../CONTRIBUTING.md#tests).

**The interface** is tested in two ways. `--ui-check` tries AppKit behavior, and
[`GalleryUITests`](../../Tests/UI/GalleryUITests.swift) use mouse and keyboard on the menu bar item, the gallery and the
settings. Their test app has its own bundle identifier, temporary data and two sample photos, none of which ship with
Wallglobe.

## Localization

Texts are in [`Localizable.xcstrings`](../../Resources/Localizable.xcstrings), in English with translations into German,
French, Spanish, Italian, Portuguese (Brazil), Japanese and Chinese (Simplified). The app follows the system language.
macOS picks the closest one, for example `pt-BR` for Portugal, and English if there is none.

- **`CFBundleLocalizations` in `Info.plist` is the list of languages.** `scripts/check-translations.py` checks that every
  text is translated into each of them, with the same placeholders and all plural forms; `scripts/verify-app.sh` checks
  that the app contains exactly these.

- `scripts/strings.sh` adds new texts from the code and marks removed ones.
- Texts with a number have plural variations, also in English (`1 file`, `2 files`). These put an `en.lproj` into the app,
  so the Siri phrases in `AppShortcuts.xcstrings` need an English entry as well.
- Outside SwiftUI views use `String(localized:)` or `LocalizedStringResource`.
