# Contributing

## The changelog

Do **not** edit `CHANGELOG.md` in a pull request. Add one file, `changelog.d/<short-slug>.md`, with your bullet(s) in the
changelog's style, and optionally a category line (`### Fixed`, `BREAKING`, ...). The format is in `changelog.d/README.md`;
check it with `hack/changelog-assemble.sh --check`.

Why: every pull request used to add a bullet at the top of the same "Unreleased" section, so each merge conflicted with every
other open pull request. Files with different names never conflict. CI (`hack/changelog-check.sh`) fails a pull request that
edits the "Unreleased" section; the only change it accepts there is a release assembly, which is the unedited output of
`hack/changelog-assemble.sh X.Y.Z` (see `docs/release.md`, "Before the tag").

A change that affects no chart, value, behaviour or documented contract (a typo, a test-only change) needs no fragment. A
breaking change (a removed or retyped value, a CRD field, a changed contract) always does, and says so: `### Breaking`.

## Tests

`hack/unittest-chart.sh` runs the chart's unit tests; `hack/test-changelog-assemble.sh` and `hack/test-changelog-check.sh` test the
changelog tooling. Every workflow under `.github/workflows` shows the rest of what CI runs.

## Charts

A delete hook promises nothing when the whole namespace is deleted.
