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
push triggers `.github/workflows/release-tag.yaml`, which follows the organisation's publishing
standard, krateo-blueprints/charts `PUBLISHING.md`.

## What a tag ships

1. **preflight.** The tagged commit must have a successful `lint` run (rule 10; `lint.yaml` also
   runs on pushes to `main` for this reason), and the `CHARTS_PUBLISH_TOKEN` org secret must be able
   to write to krateo-blueprints/charts (rule 7). If either fails, nothing is packaged or pushed.
2. **package-and-push.** The `CHART_VERSION` placeholder is stamped from the tag in every `Chart.yaml`
   and in the root `compositiondefinition.yaml` (rule 4; git always keeps the placeholder). The
   stamped CompositionDefinition is copied into `chart/`, every chart is packaged once, and the
   archives of the indexed charts are checked before anything is pushed: channel, version,
   `sources`, and for `selfservice-krateo` its `values.schema.json`, its CompositionDefinition, `icon`
   and `keywords` (rules 2 and 3). Then every chart is pushed to
   `oci://ghcr.io/krateo-blueprints/charts/<name>:<tag>`, and the stamped CompositionDefinition is
   attached to this repository's release.
3. **publish-blueprints / publish-operators.** The same tarballs are handed to the organisation's
   publisher, once per channel, which stores them, merges the Marketplace index and installs each
   one anonymously before it succeeds (rules 1 and 8).

## Which charts reach the Marketplace index

The `INDEXED_CHARTS` list in `release-tag.yaml` is the only place this is decided. Indexing makes a
chart public, so a chart is listed only once someone has cleared that.

| Chart | GHCR | Index channel |
|---|---|---|
| `selfservice-krateo` (`chart/`) | yes | `blueprints` |
| `selfservice-status` | yes | `operators` |
| `child-parent-sso` | yes | `operators` |
| `tenant-access`, `tenant-admission`, `tenant-capacity`, `tenant-placement`, `trial-reaper` | yes, private package | not indexed |

The release log names every chart it leaves out of the index.

## Steps

```console
$ git tag 0.2.6 && git push origin 0.2.6
```

Then verify the artifact exists:

```console
$ helm show chart oci://ghcr.io/krateo-blueprints/charts/selfservice-krateo --version 0.2.6 | head -3
```

The `SelfServiceKrateo` CRD version is derived from the chart's own version, which is the tag;
`templates/vcluster.yaml` emits `composition.krateo.io/v0-36-0` for the vcluster substrate
independently.

> The child installer version placeholder in `chart/values.yaml` is **not** rewritten by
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
