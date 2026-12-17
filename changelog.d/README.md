# Changelog fragments

A pull request that changes what a user or an operator of these charts sees adds **one file here**. It does **not** edit
`CHANGELOG.md`: every pull request used to add a bullet at the top of its "Unreleased" section, so each merge made every
other open pull request conflict. Two pull requests that add two different files here never conflict.

## The file

- Name: `<short-slug>.md`, the slug being lowercase letters, digits and `-` (`trial-info-no-restart.md`). The pull request
  number is not needed (it is not known before the pull request is opened); pick a slug that no other open pull request
  would. A name already taken makes the second pull request conflict, which is the signal to rename it.
- Content: the bullet or bullets, written exactly as they would appear in `CHANGELOG.md` (same style: a `- ` bullet, bold
  lead sentence, the details after it; a long bullet continues on indented lines).
- Optional first line, a category: `### Added`, `### Changed`, `### Fixed`, `### Removed`, `### Security`, `### Breaking`
  (or the bare word `BREAKING`). A fragment without one is listed first, with no heading. One category per file.
- Nothing else: no heading other than that first line, no blank first bullet, UTF-8, LF line ends.

```markdown
### Fixed
- **A change of a tenant's trial length no longer restarts the child's control plane.** The trial's end now travels as data, ...
  a continuation line is indented.
```

## What happens to it

- CI (`changelog` job of `lint.yaml`, `hack/changelog-check.sh`) checks every fragment is well formed and that the pull request
  left the "Unreleased" section of `CHANGELOG.md` alone.
- At release time `hack/changelog-assemble.sh X.Y.Z` moves all fragments under a new `## X.Y.Z` heading in `CHANGELOG.md`
  (uncategorised bullets first in file-name order, then Breaking, Added, Changed, Fixed, Removed, Security) and deletes them.
  See `docs/release.md`, "Before the tag".
- `README.md` (this file) is never assembled.

Check a fragment locally: `hack/changelog-assemble.sh --check`.
