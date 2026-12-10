# Contributing

Thanks for your interest! Bug reports, ideas and pull requests are welcome – please check the
open issues first. For security problems see [SECURITY.md](SECURITY.md). Please follow the
[Code of Conduct](CODE_OF_CONDUCT.md); how decisions are made is described in
[GOVERNANCE.md](GOVERNANCE.md), how the app works in
[docs/architecture.md](docs/architecture.md).

Wallglobe should stay **small, private and dependency-free**: no third-party packages, no new
network hosts or entitlements without a very good reason (and an update of SECURITY.md).

## Development setup

Requires macOS 26 and Xcode 26. Open `Package.swift` in Xcode, or use the command line:

```sh
swift build && swift test             # Xcode 26+ required
swift run Wallglobe                      # run without bundling (no sandbox)
swift run Wallglobe --snapshot docs      # debug builds: render the menu to docs/*.png and quit
scripts/build.sh install                # build the .app, sign ad hoc, install and start it
uvx pre-commit install                  # gitleaks, typos, swift-format, actionlint, zizmor, shellcheck, …
```

Code style is checked with `swift format lint --strict --recursive Sources Tests`
(`swift format --in-place --recursive Sources Tests` fixes most issues). The tests cover the
feed parsing and must not use the network.

The app icon is an Icon Composer document (`Resources/AppIcon.icon`, editable in Xcode's Icon
Composer); `scripts/make-icon.sh` renders the fallback `Resources/AppIcon.icns`
and `docs/images/icon.png`.

## Pull requests

- One topic per pull request; link the issue (`Closes #12`).
- Add tests for new behaviour.
- Add a line to `CHANGELOG.md` under *Unreleased* for user-visible changes.
- Sign off your commits (`git commit -s`) to certify the
  [Developer Certificate of Origin](https://developercertificate.org).
- Use a [Conventional Commits](https://www.conventionalcommits.org/) title
  (`feat: …`, `fix: …`, `docs: …`, `ci: …`, `chore: …`) – pull requests are squash-merged and
  the title becomes the commit message.

CI must pass before merging: secret scan, lint (pre-commit, swift-format) and the build and
tests on macOS.

## Dependency updates

There are no app dependencies. Dependabot proposes updates of the GitHub Actions (weekly) and
pre-commit hooks (monthly) after a 7-day cooldown; patch and minor updates are merged
automatically once all checks pass.

## Releasing

```sh
# Resources/Info.plist: set CFBundleShortVersionString to X.Y.Z
# CHANGELOG.md: rename "Unreleased" to "[X.Y.Z] - YYYY-MM-DD", add a new empty "Unreleased"
git commit -sam "chore(release): X.Y.Z"
git tag -s vX.Y.Z -m "vX.Y.Z"
git push --follow-tags
```

The tag must be signed (`git tag -s`) – GitHub has to show it as *Verified*. Protect `v*` tags with a
tag ruleset (no updates or deletions, only maintainers may create them). The tag triggers the
[release workflow](.github/workflows/release.yml): it checks that the tag is signed, is on `main`
and matches the app version, runs the tests, builds a universal app, attests its
provenance and publishes a GitHub release with the changelog section. Finally it updates the
cask in [spielkind/homebrew-tap](https://github.com/spielkind/homebrew-tap) (needs the
`HOMEBREW_TAP_TOKEN` secret in the `homebrew` environment: a fine-grained token with
*Contents: read and write* on that repository only).
