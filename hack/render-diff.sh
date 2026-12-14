#!/usr/bin/env bash
# Render-diff: the platform-wide settings moved out of the selfservice-krateo values into the ChildPlatformProfile, and the
# rendered child must not change. Renders the chart as it was before the move (the base ref) with its own values, and the chart as
# it is now with the `default` profile the child-platform-profile chart ships, for each tenant values file under hack/render-diff/,
# and requires the two renders to be byte-identical. Planted controls must FAIL: a profile that differs by one platform value must
# produce a diff, and the chart must refuse to render with no profile at all.
#
# `helm template` has no cluster, so the profile is stubbed with hack/profile-shim.sh (the lookup is the only thing replaced).
#
# Usage: BASE_REF=origin/main hack/render-diff.sh      Run from the repository root. Needs helm, git, python3 with PyYAML.
set -euo pipefail
base_ref="${BASE_REF:-origin/main}"
root="$PWD"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
stamp() { find "$1" -name Chart.yaml -exec sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' {} + ; find "$1" -name '*.bak' -delete; }

# The chart as it was: only its own values hold the platform settings.
mkdir "$tmp/old" && git archive "$base_ref" chart | tar -x -C "$tmp/old"
git -C "$root" cat-file -e "$base_ref:chart/templates/vcluster.yaml"
if git -C "$root" cat-file -e "$base_ref:chart/templates/_profile.tpl" 2>/dev/null; then
  echo "::error::$base_ref already reads the profile; there is nothing to compare the move against"; exit 1
fi
stamp "$tmp/old"

# The chart as it is.
cp -R chart "$tmp/new"; stamp "$tmp/new"
bash hack/profile-shim.sh "$tmp/new"

fail=0
for v in hack/render-diff/*.yaml; do
  n="$(basename "$v" .yaml)"
  helm template acme "$tmp/old/chart" -f "$v" > "$tmp/$n.old.yaml"
  helm template acme "$tmp/new" -f "$v" > "$tmp/$n.new.yaml"
  [ -s "$tmp/$n.old.yaml" ] && [ "$(grep -c '^kind: ' "$tmp/$n.old.yaml")" -ge 1 ] || { echo "::error::$n: the old render is empty, the comparison would pass on nothing"; fail=1; continue; }
  if diff -u "$tmp/$n.old.yaml" "$tmp/$n.new.yaml" > "$tmp/$n.diff"; then
    echo "ok: $n renders identically ($(grep -c '^kind: ' "$tmp/$n.new.yaml") objects, $(wc -l < "$tmp/$n.new.yaml") lines)"
  else
    echo "::error::$n: the render changed with the move"; head -80 "$tmp/$n.diff"; fail=1
  fi
done

# Variants: one platform value switched in the profile (the new chart) and in the old chart's values (the old one), on the full tenant set.
# Each must render identically too. This is what the unit suites cannot compare: the old chart's own output.
variant() { # name; then the platform --set args, once for the profile and once, unchanged, for the old chart
  local name="$1"; shift
  mkdir "$tmp/v-$name" && cp -R chart "$tmp/v-$name/chart"; stamp "$tmp/v-$name/chart"
  bash hack/profile-shim.sh "$tmp/v-$name/chart" "$@"
  helm template acme "$tmp/old/chart" -f hack/render-diff/full-child.yaml "$@" > "$tmp/v-$name.old.yaml"
  helm template acme "$tmp/v-$name/chart" -f hack/render-diff/full-child.yaml > "$tmp/v-$name.new.yaml"
  if diff -u "$tmp/v-$name.old.yaml" "$tmp/v-$name.new.yaml" > "$tmp/v-$name.diff"; then echo "ok: variant $name renders identically"
  else echo "::error::variant $name: the render changed with the move"; head -60 "$tmp/v-$name.diff"; fail=1; fi
  # The variant must differ from the plain render, or it proved nothing.
  if diff -q "$tmp/v-$name.new.yaml" "$tmp/full-child.new.yaml" > /dev/null; then echo "::error::variant $name renders like the default: the switch changed nothing"; fail=1; fi
}
variant gated-actions --set childKrateo.gatedActions.enabled=true
variant gated-actions-deny --set childKrateo.gatedActions.enabled=true --set 'childKrateo.gatedActions.entryValidationActions={Deny}'
variant blueprint-rollout-no-cluster --set childKrateo.blueprintRollout.enabled=true
variant platform-status-off --set childKrateo.platformStatus.enabled=false
variant node-mode-real --set childKrateo.nodes.mode=real
variant exposure-edge --set childKrateo.exposure.edgeType=NodePort
variant snowplow-and-core-provider --set childKrateo.snowplow.requests.cpu=300m --set childKrateo.coreProvider.requests.cpu=300m --set childKrateo.coreProvider.cdcPool.pages.workers=8
variant service-desk-queue --set childKrateo.serviceDesk.platform.queueFieldId=12345
variant vcluster-substrate --set vcluster.controlPlane.statefulSet.resources.limits.cpu=2

# Control 1: one platform value changed in the profile must show in the render, or the diff above cannot see a wrong profile.
mkdir "$tmp/c1" && cp -R chart "$tmp/c1/chart"; stamp "$tmp/c1/chart"
bash hack/profile-shim.sh "$tmp/c1/chart" --set childKrateo.snowplow.requests.cpu=999m
helm template acme "$tmp/c1/chart" -f hack/render-diff/default.yaml > "$tmp/c1.yaml"
if diff -q "$tmp/default.old.yaml" "$tmp/c1.yaml" > /dev/null; then echo "::error::planted control 1 NOT detected: a changed profile value left the render identical"; fail=1
else echo "control 1 ok: a profile that differs by one value produces a diff"; fi

# Control 2: no profile, no render, with the message that names the profile.
cp -R chart "$tmp/c2"; stamp "$tmp/c2"
if helm template acme "$tmp/c2" -f hack/render-diff/default.yaml > /dev/null 2> "$tmp/c2.err"; then
  echo "::error::planted control 2 NOT detected: the chart rendered with no ChildPlatformProfile"; fail=1
elif grep -q 'ChildPlatformProfile named "default"' "$tmp/c2.err"; then echo "control 2 ok: no profile, no render, and the message names it"
else echo "::error::the chart failed without a profile, but not with the profile message:"; head -c 400 "$tmp/c2.err"; fail=1; fi
exit "$fail"
