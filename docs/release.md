---
type: Runbook
title: krateo-selfservice-blueprint — release
description: How a release ships — one plain-semver tag stamps every chart, pushes each to GHCR, and publishes the cleared ones to the krateo-blueprints Marketplace index with the same bytes.
resource: oci://ghcr.io/krateo-blueprints/charts/selfservice-krateo
tags: [release, oci, ghcr, helm, marketplace]
timestamp: 2026-11-07T00:00:00Z
---

# Release

One plain-semver tag (`X.Y.Z`, **no** `v` prefix) releases every chart in this repository. The tag
push triggers `.github/workflows/release.yaml`, which calls the organisation's shared `release-oci`
workflow (krateo-platformops/.github), the one release path every Krateo repository uses
(krateo-blueprints/charts `PUBLISHING.md`, rule R5). The version is the tag: every `Chart.yaml` and
`chart/compositiondefinition.yaml` carry the `CHART_VERSION` placeholder, which the release stamps,
and no version is written anywhere else.

## Before the tag: assemble the changelog

Pull requests do not edit `CHANGELOG.md`; each adds `changelog.d/<slug>.md` (format: `changelog.d/README.md`). The
changelog for a version is assembled **before** its tag is cut, because the tag is pushed from `main` and nothing can
commit to `main` afterwards:

1. On a branch off `main`: `hack/changelog-assemble.sh X.Y.Z` (the version the tag will carry, no `v`). It moves every
   fragment under a new `## X.Y.Z` heading, in file-name order (uncategorised first, then Breaking, Added, Changed, Fixed,
   Removed, Security), leaves an empty `## Unreleased` above it, and deletes the fragments. Commit its output unedited.
   (Text still in the Unreleased section from before fragments existed is carried into the section under
   "Carried over from Unreleased".)
2. Open and merge that pull request. The `changelog` job of `lint.yaml` accepts a change to the Unreleased section only if
   `CHANGELOG.md` is exactly what the script produces from the base branch and `changelog.d/` holds no fragment; any
   hand edit fails it. If another pull request merged a fragment meanwhile, rebase and run the script again.
3. Tag the merge commit on `main`. `release.yaml` runs `hack/changelog-assemble.sh --verify-release <tag>` before anything is
   built or pushed (job `changelog-assembled`): it fails if `CHANGELOG.md` has no `## <tag>` heading or `changelog.d/` still
   holds a fragment. A failed run published nothing; merge the assembly, delete the tag and tag again.

The shared `release-notes` workflow does not read `CHANGELOG.md` (its per-repo changelog commit is retired; the release body
and the feed are generated from the tag's commits), so it needs nothing from this step.

## What a tag ships

1. **preflight.** The tagged commit must have a successful `lint` run (rule 10; `lint.yaml` also
   runs on pushes to `main` for this reason). If not, nothing is packaged or pushed.
2. **image.** The three images the charts here reference, `ghcr.io/krateo-blueprints/blueprint-sandbox-runner`
   (`blueprint-sandbox-runner/`, the runner `blueprint-sandbox` runs), `ghcr.io/krateo-blueprints/backup-copier`
   (`backup-copier/`, the copier `backup-copy` runs) and `ghcr.io/krateo-blueprints/platform-writers` (`platform-writers/`, the program `gate-writer` runs), are built for `linux/amd64` and `linux/arm64` by
   the organisation's shared `component-image-build` workflow and pushed with the tag as their tag. They run before
   `release-oci`, which refuses a chart that references an image that does not exist yet. `blueprint-sandbox` and `backup-copy` render
   their Job's image from `.Chart.Version`, so the chart and its image always have the same version. The first push of each creates the
   package private; it is made public once, in the package's settings (the copier image holds no secret).
3. **release-oci.** Before anything is pushed it checks that every image the charts reference exists,
   that the version is a plain `X.Y.Z`, that `PACKAGES_TOKEN` is present, and that each indexed
   archive passes the index's own content gate: channel, version, `sources`, and for
   `selfservice-krateo` its `values.schema.json`, its CompositionDefinition, `icon` and `keywords`
   (rules 2 and 3). Then every chart is pushed to
   `oci://ghcr.io/krateo-blueprints/charts/<name>:<tag>` (a published version is never replaced with
   different contents), the charts are resolved anonymously, and the indexed ones are pulled back from
   GHCR and published to the Marketplace index with the same bytes (rules 1 and 8), once per channel.
4. **packages-are-our-charts.** The packages release-oci built are exactly the thirty-seven charts below at
   the tag's version.
5. **release-assets.** The stamped CompositionDefinition (`chart/compositiondefinition.yaml`) is
   attached to this repository's release as `compositiondefinition.yaml`, after the charts are
   published.

## Which charts reach the Marketplace index

The `index_charts` input in `release.yaml` is the only place this is decided. Indexing makes a chart
public, so a chart is listed only once someone has cleared that. The channel of each indexed chart is
derived from its content (`index_channel: auto`): a chart with a CompositionDefinition in its own
directory is a `blueprints` chart, one without is an `operators` chart.

| Chart | GHCR | Index channel |
|---|---|---|
| `selfservice-krateo` (`chart/`) | yes | `blueprints` |
| `selfservice-status` | yes | `operators` |
| `child-parent-sso` | yes | `operators` |
| `child-platform-status` | yes | `operators` |
| `composition-images` | yes | `operators` |
| `fixture-valid-blueprint`, `fixture-invalid-defaults` (test fixtures for the portal's blueprint onboarding pages; top-level because the release prunes any directory named `test`) | yes | not indexed (channel none) |
| `fixture-sandbox-values-oversize`, `fixture-sandbox-values-not-a-map` (test fixtures for the blueprint sandbox's sandbox-values preflight: a root `sandbox-values.yaml` over the runner's size cap, and one that is a list) | yes | not indexed (channel none) |
| `contract-fixture-conforming`, `contract-fixture-bad-contract`, `contract-fixture-not-ready`, `contract-fixture-metered` (test fixtures for blueprint-contract and blueprint-sandbox conformance; a sandbox run pulls its chart anonymously, so these packages must be public) | yes, public (see below) | not indexed (channel none) |
| `announcements`, `backup-copy`, `blueprint-close`, `blueprint-contract`, `blueprint-rollout`, `blueprint-sandbox`, `break-glass`, `child-platform-profile`, `child-platform-profile-crd`, `clean-up-check`, `gate-writer`, `gate-writer-crd`, `git-connection`, `git-provider-token`, `github-property-definitions`, `restore-check`, `tenant`, `tenant-access`, `tenant-admission`, `tenant-capacity`, `tenant-onboarding`, `tenant-placement`, `trial-reaper`, `user-layouts` | yes, public (see below) | not indexed |

The release log names the channel and the evidence for every chart (`derive: chart=... channel=...`).
A chart added to the repository is pushed to GHCR automatically but is not indexed until it is added
to `index_charts`; add it to the list in `packages-are-our-charts` too (`hack/check-release-list.sh`, run by lint, refuses a missing one). If the GHCR package of a
new chart is created private, the release's anonymous-resolve check fails for it until a maintainer makes it public in the package settings and re-runs the
failed jobs of the release; the push is idempotent. (`backup-copy`, `gate-writer` and `git-connection` were public from their first push.) While a release is red
after the push, it is incomplete: every chart is in GHCR, but the Marketplace index and the release's assets are missing, so don't pin the version before a re-run is green. Test fixtures live under
`test/` (for example `test/charts/host-name-test`), which the release never discovers.

Version 0.2.87 was skipped: the release image gate refused `fixture-invalid-defaults` (its defaults fail its schema, so it did not render) and nothing was published. The chart now ships `ci/render-values.yaml` for the gate, kept out of the package.

The root chart (`chart/`) also ships `render-values.yaml`, named by the `krateo.io/render-values` annotation in its `Chart.yaml`. core-provider renders the chart with that file as user values (as `helm template -f` would, still validated by `values.schema.json`) to record the chart's images, because `instanceName` is required and has no default, so a render with the defaults alone fails. The file holds only a preview `instanceName` and a placeholder child admin, no secret, and is separate from `ci/render-values.yaml` (which stays out of the package). `hack/check-render-values.sh`, run by the lint workflow, packages the chart and refuses when the annotation is missing, names a file the package lacks, or the file does not render, or when the defaults alone render.

## Steps

```console
$ git tag 0.2.6 && git push origin 0.2.6
```

Then verify the artifact exists:

```console
$ helm show chart oci://ghcr.io/krateo-blueprints/charts/selfservice-krateo --version 0.2.6 | head -3
```

The `SelfserviceKrateo` CRD version is derived from the chart's own version, which is the tag;
`templates/vcluster.yaml` emits `composition.krateo.io/v0-37-9` for the vcluster substrate
independently.

> The child installer version in `child-platform-profile/values.yaml` is **not** rewritten by
> the release workflow. It must already point at a released installer version (≥ 0.3.25)
> that honours `registerOnly`/`tier` before this blueprint can provision a working child.

## PR-time checks

`lint.yaml` runs on every PR to `main`: `helm lint`, a two-render determinism gate, a
hook-free gate, a zero-Job gate, and assertions that the `Vcluster` CR renders with its
`experimental.deploy` block carrying the child installer, the tenant-admin
`KrateoAuthBasic` CR / `admin-password` Secret, and `registerOnly` catalog blueprints —
with placeholder versions substituted (`0.0.0-ci`). The shared `lint-docs` job runs on
the same PRs, enforcing the Krateo Documentation Standard over `docs/**` and `README.md`.

## Version pinning downstream

Consumers register the blueprint by explicit `spec.chart.version`
([usage](./usage.md)); nothing tracks `latest`.
