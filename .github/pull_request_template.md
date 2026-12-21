## What and why

<!-- Short description; link the issue, e.g. "Closes #12" -->

## Checklist

- [ ] `swift test` and `swift format lint --strict --recursive Sources Tests Package.swift` pass
- [ ] Tested the app (`scripts/build.sh install`)
- [ ] `CHANGELOG.md` updated under *Unreleased* (if user-visible)
- [ ] No new network hosts, entitlements or dependencies – or explained above and in `SECURITY.md`
- [ ] PR title follows [Conventional Commits](https://www.conventionalcommits.org/) (it becomes the squash commit message)
- [ ] Commits are signed off (`git commit -s`, [DCO](https://developercertificate.org))
