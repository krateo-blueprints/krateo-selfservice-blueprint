#!/usr/bin/env bash
# Mutation test of templates/onboarding.yaml: every line below breaks ONE rule of the guard or of the foreign-ConfigMap handling in a
# copy of the chart, and `helm unittest` on that copy (tests/onboarding_test.yaml) must FAIL. A mutation that leaves the suite green means
# the suite cannot see that rule. The unmutated copy must pass first (the control).
# Run from the repository root: bash trial-reaper/hack/onboarding-mutations.sh   (needs helm and the unittest plugin)
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
stage() { rm -rf "$work/c"; cp -R "$here" "$work/c"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/c/Chart.yaml"; rm -f "$work/c/Chart.yaml.bak"; }
suite() { helm unittest "$work/c" -f tests/onboarding_test.yaml >"$work/out" 2>&1; }
stage; suite || { cat "$work/out"; echo "::error::control: the unmutated suite must pass"; exit 1; }
n=0; bad=0
mutate() { # <label> <python-literal old> <python-literal new>
  stage
  python3 -I - "$work/c/templates/onboarding.yaml" "$2" "$3" <<'PY'
import sys
p, old, new = sys.argv[1:4]
s = open(p).read()
if s.count(old) != 1: sys.exit("mutation anchor not found exactly once: %r (found %d)" % (old, s.count(old)))
open(p, "w").write(s.replace(old, new))
PY
  n=$((n+1))
  if suite; then echo "::error::mutation survived: $1"; bad=$((bad+1)); else echo "caught: $1"; fi
}
mutate "a longer length is read as a shortening"          'lt $hours $oldHours' 'gt $hours $oldHours'
mutate "the consent is not required"                       '(ne $consent $hours)' 'false'
mutate "standard to trial is not a start"                  '(ne $oldPlan "trial")' '(eq 1 2)'
mutate "an unreadable old length is not a start"           '(lt $oldHours 0.0)' 'false'
mutate "switching enforcement on is not a start"           'and $wasDry (not .Values.dryRun)' 'false'
mutate "the guard also applies to a dry reaper"            '$starts (not .Values.dryRun) (ne' '$starts (ne'
mutate "a foreign ConfigMap with other values is left alone" 'and (eq $oldPlan $plan) (eq $oldHours $hours)' 'true'
mutate "a foreign ConfigMap is always refused"             'and (eq $oldPlan $plan) (eq $oldHours $hours)' 'false'
mutate "our own ConfigMap is read as foreign"              '{{-     $mine = true -}}' '{{-     $mine = false -}}'
mutate "another release's ConfigMap is read as ours"       '(eq (index $ann "meta.helm.sh/release-name" | default "") $.Release.Name)' 'true'
mutate "the ConfigMap is deleted with the release"         '    helm.sh/resource-policy: keep' '    helm.sh/resource-policy: delete'
mutate "standard-plan tenants are counted"                 'ne (index $na "llm.krateo.io/plan" | default "") "standard"' 'ne "x" "standard"'
mutate "a render that cannot see the cluster is read as zero tenants" '(or $blind (gt $count 0))' '(gt $count 0)'
mutate "a render that cannot see the cluster is not told apart" '{{- $blind := not (len ($all.items | default list)) -}}' '{{- $blind := false -}}'
mutate "tenants found by the name prefix are not counted"  '(hasPrefix $.Values.tenantNamespacePrefix .metadata.name)' 'false'
echo "$n mutations, $bad survived"
[ "$bad" = 0 ]
