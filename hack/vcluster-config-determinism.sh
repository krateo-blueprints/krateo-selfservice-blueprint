#!/usr/bin/env bash
# The vcluster config must be a pure function of the composition's spec, the ChildPlatformProfile and stable platform settings.
#
# The vcluster chart hashes the Vcluster spec this chart renders into the vClusterConfigHash annotation, so anything runtime in it
# rolls the child's control plane (a credit state that changed used to). This renders the spec twice, with different runtime state in
# the faked cluster (chart/tests/vcluster_config_determinism_{a,b}_test.yaml: different llm-credit-state, different unrelated
# StatefulSets), and fails unless the two snapshots of the spec are byte-identical.
#
# `helm template` disables `lookup`, so a plain render could not tell. helm-unittest's kubernetesProvider fakes the cluster instead
# (the same harness as hack/unittest-chart.sh, whose preparation this repeats).
#
# The trial facts (deadline, plan) are data too: sides c (another trial length) and d (the standard plan, so no trial at all) must give the
# SAME spec as side a. Arm 5 puts the old init-manifest ConfigMap tenant-trial back and requires sides a/c and a/d to differ.
#
# The test must be able to fail, so it also runs, on throwaway copies of the chart:
#   control 1  a NON-lookup volatile value planted in the config (randAlphaNum): sides a and b MUST differ;
#   control 2  the old behaviour put back (llm-credit-state written into the config): sides a and b MUST differ;
#   detection  an ordinary spec field changed (childAdmin.username): the spec MUST change;
#   control 3  the trial ConfigMap put back into the init manifests (the defect this arm closes): a/c and a/d MUST differ;
#   control 4  the tag-properties wiring tied to the published list again (the old template): a/e MUST differ.
# The tag-properties wiring (sync mapping, RepoCustomPropertyValue kind and its Configuration) must not depend on whether the parent has
# published the key list: side e (list published) must give the SAME spec as side a (no list), so that publishing or taking back the list
# never re-rolls a tenant's control plane. Arm 6 puts the old gating back (wiring only with the list) and requires a/e to differ.
# Every render must be non-empty (a vacuous empty==empty would pass), and stderr is never discarded.
#
# Usage: hack/vcluster-config-determinism.sh        Run from the repository root. Needs helm, the unittest plugin, PyYAML.
set -euo pipefail
root="$PWD"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
cp -R chart "$tmp/chart"; cp -R child-platform-profile "$tmp/profile"
find "$tmp" -name Chart.yaml -exec sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' {} + ; find "$tmp" -name '*.bak' -delete
helm template child-platform-profile "$tmp/profile" -s templates/profile.yaml > "$tmp/profile-cr.yaml"
python3 -I "$root/hack/unittest-chart-profile.py" "$tmp/profile-cr.yaml" "$tmp/chart/tests"

fail() { echo "FAIL: $*" >&2; exit 1; }

# render <chart dir> <side a|b|c> -> echoes the snapshot file path; the snapshot is written by helm-unittest into the chart copy.
render() {
  local dir="$1" side="$2" suite="tests/vcluster_config_determinism_$2_test.yaml"
  rm -rf "$dir/tests/__snapshot__"
  helm unittest -u -f "$suite" "$dir" > "$dir/unittest-$side.log" 2>&1 || { cat "$dir/unittest-$side.log" >&2; fail "render $side did not run"; }
  local snap="$dir/tests/__snapshot__/vcluster_config_determinism_${side}_test.yaml.snap"
  [ -s "$snap" ] || fail "render $side produced no snapshot ($snap)"
  # A real render carries the child's sync mappings; an empty or error render does not.
  grep -q 'tenant-credit' "$snap" || fail "render $side has no tenant-credit mapping: not a real render"
  [ "$(wc -c < "$snap")" -gt 5000 ] || fail "render $side is suspiciously small"
  cp "$snap" "$dir/side-$side.snap"; echo "$dir/side-$side.snap"
}
strip() { grep -v '^exports\[' "$1"; }   # the snapshot key carries the suite name (a or b); the content must be compared

echo "== arm 1: runtime state differs, the config must not"
A="$(render "$tmp/chart" a)"; B="$(render "$tmp/chart" b)"
diff <(strip "$A") <(strip "$B") > "$tmp/diff.txt" || { cat "$tmp/diff.txt" >&2; fail "the vcluster config differs when only runtime state differs"; }
echo "identical ($(wc -c < "$A") bytes)"

echo "== arm 1b: the trial length, then the plan, change; the config must not"
Cc="$(render "$tmp/chart" c)"; Dd="$(render "$tmp/chart" d)"
diff <(strip "$A") <(strip "$Cc") > "$tmp/diff.txt" || { cat "$tmp/diff.txt" >&2; fail "the vcluster config differs when only the trial length differs"; }
echo "trial length 48h -> 72h: identical"
diff <(strip "$A") <(strip "$Dd") > "$tmp/diff.txt" || { cat "$tmp/diff.txt" >&2; fail "the vcluster config differs when only the plan differs (trial -> standard)"; }
echo "plan trial -> standard: identical"

echo "== arm 1c: the parent publishes the tag-key list, the config must not change"
Ee="$(render "$tmp/chart" e)"
diff <(strip "$A") <(strip "$Ee") > "$tmp/diff.txt" || { cat "$tmp/diff.txt" >&2; fail "the vcluster config differs when only the tag-key list is published"; }
for needle in '/acme-tag-properties' 'RepoCustomPropertyValue' 'github-provider-kog-config'; do
  grep -q "$needle" "$A" || fail "side a has no '$needle': the wiring is not rendered for an installer at or above the floor, the comparison would be vacuous"
done
echo "no list -> list published: identical"
echo "== arm 1d: the parent also publishes the display names, the config must not change"
Ff="$(render "$tmp/chart" f)"
diff <(strip "$A") <(strip "$Ff") > "$tmp/diff.txt" || { cat "$tmp/diff.txt" >&2; fail "the vcluster config differs when the display names are published"; }
echo "no list -> list and names published: identical"

echo "== arm 2: detection, an ordinary spec field changes the config"
cp -R "$tmp/chart" "$tmp/detect"; sed -i.bak 's/childAdmin.username: a$/childAdmin.username: changed-admin/' "$tmp/detect/tests/vcluster_config_determinism_a_test.yaml"; rm -f "$tmp/detect/tests/"*.bak
grep -q 'changed-admin' "$tmp/detect/tests/vcluster_config_determinism_a_test.yaml" || fail "detection arm: the mutation did not apply"
D="$(render "$tmp/detect" a)"
if diff <(strip "$A") <(strip "$D") > /dev/null; then fail "detection arm: changing childAdmin.username did not change the config, the comparison cannot detect a change"; fi
echo "changed, as it must"

echo "== arm 3: control 1, a volatile NON-lookup value planted in the config"
cp -R "$tmp/chart" "$tmp/ctl1"
python3 -I - "$tmp/ctl1/templates/vcluster.yaml" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
marker = "{{/* Child access (docs/child-access.md)"
assert s.count(marker) == 1, "control 1: marker not found"
s = s.replace(marker, '{{- $manifests = printf "%s---\\napiVersion: v1\\nkind: ConfigMap\\nmetadata:\\n  name: planted\\n  namespace: %s\\ndata:\\n  v: %s\\n" $manifests $childNs (randAlphaNum 16) -}}\n' + marker)
open(p, "w").write(s)
PY
C1A="$(render "$tmp/ctl1" a)"; C1B="$(render "$tmp/ctl1" b)"
if diff <(strip "$C1A") <(strip "$C1B") > /dev/null; then fail "control 1: a planted random value did not make the two renders differ, the test cannot fail"; fi
echo "differs, as it must"

echo "== arm 4: control 2, the credit view put back into the config"
cp -R "$tmp/chart" "$tmp/ctl2"
python3 -I - "$tmp/ctl2/templates/vcluster.yaml" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
marker = "{{/* Child access (docs/child-access.md)"
assert s.count(marker) == 1, "control 2: marker not found"
plant = '''{{- $cs := dict -}}{{- with (lookup "v1" "ConfigMap" $brokerNs "llm-credit-state") -}}{{- $cs = (index (.data | default dict) $.Release.Namespace | default "{}" | fromJson) -}}{{- end -}}
{{- $manifests = printf "%s---\\napiVersion: v1\\nkind: ConfigMap\\nmetadata:\\n  name: tenant-trial\\n  namespace: %s\\ndata:\\n  creditState: %q\\n" $manifests $childNs (get $cs "state" | default "") -}}
'''
s = s.replace(marker, plant + marker)
open(p, "w").write(s)
PY
C2A="$(render "$tmp/ctl2" a)"; C2B="$(render "$tmp/ctl2" b)"
if diff <(strip "$C2A") <(strip "$C2B") > /dev/null; then fail "control 2: reintroducing the credit state did not change the config, the test cannot catch the original defect"; fi
echo "differs, as it must"
echo "== arm 5: control 3, the trial ConfigMap put back into the init manifests"
cp -R "$tmp/chart" "$tmp/ctl3"
python3 -I - "$tmp/ctl3/templates/vcluster.yaml" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
marker = "{{/* Child access (docs/child-access.md)"
assert s.count(marker) == 1, "control 3: marker not found"
plant = '''{{- if $trialExpires -}}
{{-   $manifests = printf "%s---\\napiVersion: v1\\nkind: ConfigMap\\nmetadata:\\n  name: tenant-trial\\n  namespace: %s\\ndata:\\n  expiresAt: %q\\n  plan: %q\\n" $manifests $childNs $trialExpires $plan -}}
{{- end -}}
'''
open(p, "w").write(s.replace(marker, plant + marker))
PY
C3A="$(render "$tmp/ctl3" a)"; C3C="$(render "$tmp/ctl3" c)"; C3D="$(render "$tmp/ctl3" d)"
grep -q 'name: tenant-trial' "$C3A" || fail "control 3: the planted ConfigMap is not in the render"
if diff <(strip "$C3A") <(strip "$C3C") > /dev/null; then fail "control 3: with the trial ConfigMap back in the config, a changed trial length did not change it: the test cannot catch this defect"; fi
if diff <(strip "$C3A") <(strip "$C3D") > /dev/null; then fail "control 3: with the trial ConfigMap back in the config, a changed plan did not change it: the test cannot catch this defect"; fi
echo "differs for both, as it must"
echo "== arm 6: control 4, the tag-properties wiring tied to the published list again (the old template)"
cp -R "$tmp/chart" "$tmp/ctl4"
python3 -I - "$tmp/ctl4/templates/vcluster.yaml" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
marker = '{{- $tagPropsKind := "" -}}'
assert s.count(marker) == 1, "control 4: marker not found"
open(p, "w").write(s.replace(marker, '{{- if not $tagPropsKeys -}}{{- $tagPropsWiring = false -}}{{- end -}}\n' + marker))
PY
C4A="$(render "$tmp/ctl4" a)"; C4E="$(render "$tmp/ctl4" e)"
if diff <(strip "$C4A") <(strip "$C4E") > /dev/null; then fail "control 4: with the wiring tied to the list again, publishing the list did not change the config: the test cannot catch this defect"; fi
echo "differs, as it must"
echo "OK: the vcluster config is independent of runtime state, and the test can fail"
