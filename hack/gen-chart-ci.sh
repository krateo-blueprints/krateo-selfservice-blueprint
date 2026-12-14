#!/usr/bin/env bash
# Generates the cluster-side inputs the release image gate applies before it renders chart/ (chart/ci/crds/*.yaml first, then
# chart/ci/*-objects.yaml, then `helm template --dry-run=server`), from the child-platform-profile-crd and child-platform-profile charts, so they cannot drift from it:
#   chart/ci/crds/childplatformprofile.yaml   the CRD, byte-identical to the one the child-platform-profile-crd chart renders
#   chart/ci/profile-objects.yaml             the platform for the render: the profile `default` with every switch that gates an
#                                              image-bearing component on, and what the chart reads around it (platform ConfigMap,
#                                              rollout ConfigMap, a default StorageClass and a VolumeSnapshotClass of the same driver)
# Usage: hack/gen-chart-ci.sh [--check]     Run from the repository root. Needs helm. --check fails when a file differs.
set -euo pipefail
root="$PWD"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
cp -R child-platform-profile "$tmp/profile"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' "$tmp/profile/Chart.yaml"; rm -f "$tmp/profile/Chart.yaml.bak"

# The CRD is a static template (generated from the schema by hack/gen-child-platform-profile-crd.py): the file itself, minus its
# generated-file header, is what the chart renders, whatever the helm version.
cp child-platform-profile-crd/templates/crd.yaml "$tmp/crd.yaml"
# The profile is rendered by helm and written back canonically (parsed, sorted, dumped), so the helm version cannot change a byte.
# The switches: each gates an image-bearing component of the chart (docs/child-platform-profile.md, "The image union").
helm template child-platform-profile "$tmp/profile" -s templates/profile.yaml \
  --set childKrateo.gatedActions.enabled=true \
  --set childKrateo.blueprintRollout.enabled=true \
  --set childKrateo.telemetryGateway.enabled=true \
  --set childKrateo.platformStatus.enabled=true \
  --set childAccess.enabled=false > "$tmp/profile.raw.yaml"
python3 -I - "$tmp/profile.raw.yaml" "$tmp/profile.yaml" <<'PY'
import sys, yaml
doc = next(d for d in yaml.safe_load_all(open(sys.argv[1])) if d)
doc["metadata"].get("labels", {}).pop("app.kubernetes.io/managed-by", None)
yaml.safe_dump(doc, open(sys.argv[2], "w"), sort_keys=True, width=120)
PY

{
  cat <<'HDR'
# Cluster-side inputs for the release image gate's render of chart/ (hack/gen-chart-ci.sh generates the ChildPlatformProfile document,
# --check keeps it in step): the platform it renders against. One platform reaches every image the chart can emit, see
# docs/child-platform-profile.md. Applied after chart/ci/crds/*.yaml, before `helm template --dry-run=server`. Kept out of the package.
apiVersion: v1
kind: Namespace
metadata: {name: krateo-system}
---
apiVersion: v1
kind: Namespace
metadata: {name: krateo-blueprint-records}
---
# The platform: its presence is what makes this a platform, so the platform keys (not the composition) decide agents, SSO federation,
# the tenant edge, etcd snapshots and the telemetry gateway.
apiVersion: v1
kind: ConfigMap
metadata: {name: selfservice-platform, namespace: krateo-system}
data:
  ingress-domain: ci.example.test
  cluster-issuer: ci-issuer
  gateway-class: agentgateway
  llm-gateway-url: https://llm.ci.example.test/v1
  agents-enabled: "true"
  sso-federation: "true"
  etcd-snapshot-class: ci-snapshots
  telemetry-gateway: "true"
  telemetry-gateway-dns-ip: 10.96.0.10
---
# The blueprint-rollout ConfigMap the rollout switch reads (no blueprint exposed: the render needs it to exist).
apiVersion: v1
kind: ConfigMap
metadata: {name: blueprint-rollout, namespace: krateo-system}
data: {}
---
# etcd snapshots: a default StorageClass and a VolumeSnapshotClass of the same driver with deletionPolicy Delete. The chart takes the last
# default class it lists (by name), and a cluster may already have one (kind has `standard`), so this one is named to sort after any.
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: zzz-ci-default
  annotations: {storageclass.kubernetes.io/is-default-class: "true"}
provisioner: ci.csi.example.test
---
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshotClass
metadata: {name: ci-snapshots}
driver: ci.csi.example.test
deletionPolicy: Delete
---
HDR
  cat "$tmp/profile.yaml"
} > "$tmp/objects.yaml"

if [ "${1:-}" = "--check" ]; then
  fail=0
  cmp -s "$tmp/crd.yaml" chart/ci/crds/childplatformprofile.yaml || { echo "::error::chart/ci/crds/childplatformprofile.yaml is not the CRD the child-platform-profile-crd chart renders: run hack/gen-chart-ci.sh"; fail=1; }
  cmp -s "$tmp/objects.yaml" chart/ci/profile-objects.yaml || { echo "::error::chart/ci/profile-objects.yaml is not what hack/gen-chart-ci.sh generates: run it"; fail=1; }
  [ "$fail" = 0 ] && echo "chart/ci matches the child-platform-profile chart"
  exit "$fail"
fi
mkdir -p chart/ci/crds
cp "$tmp/crd.yaml" chart/ci/crds/childplatformprofile.yaml
cp "$tmp/objects.yaml" chart/ci/profile-objects.yaml
