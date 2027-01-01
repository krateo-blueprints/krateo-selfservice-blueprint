#!/usr/bin/env bash
# childKrateo.serviceDesk.list switched on (hack/service-desk-list/on_test.yaml), who reads the list on the platforms of the existing
# suites (READERS in hack/service-desk-list/check.py), and one planted fault per rule: each must turn its own test red.
# The first inner installer that accepts the settings is one text in chart/templates/_profile.tpl; the run writes 0.3.2000 into a copy.
# Usage: hack/check-service-desk-list.sh      Run from the repository root. Needs helm, the unittest plugin, PyYAML.
set -euo pipefail
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
py=hack/service-desk-list/check.py
cp -R chart "$tmp/chart"; cp -R child-platform-profile "$tmp/profile"
find "$tmp" -name Chart.yaml -exec sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' {} + ; find "$tmp" -name '*.bak' -delete
helm template child-platform-profile "$tmp/profile" -s templates/profile.yaml > "$tmp/profile-cr.yaml"
rm -rf "$tmp/chart/tests"; mkdir "$tmp/chart/tests"
cp hack/service-desk-list/on_test.yaml "$tmp/chart/tests/"
python3 -I "$py" readers chart/tests "$tmp/chart/tests/readers_test.yaml"
python3 -I hack/unittest-chart-profile.py "$tmp/profile-cr.yaml" "$tmp/chart/tests"
python3 -I "$py" floor "$tmp/chart" 0.3.2000

helm unittest "$tmp/chart" "$tmp/profile"
red=0; n=0
for fault in $(python3 -I "$py" names); do
  n=$((n+1)); rm -rf "$tmp/bad"; mkdir "$tmp/bad"; cp -R "$tmp/chart" "$tmp/profile" "$tmp/bad/"
  want="$(python3 -I "$py" plant "$fault" "$tmp/bad/chart" "$tmp/bad/profile")"
  case "$fault" in schema-*) target="$tmp/bad/profile" ;; *) target="$tmp/bad/chart" ;; esac
  rc=0; helm unittest "$target" > "$tmp/log" 2>&1 || rc=$?
  # a failed test is printed as "- <name>" on a line of its own
  if [ "$rc" = 0 ]; then echo "FAIL  planted $fault: no test turns red"; red=1
  elif ! grep -qF -- "- $want" "$tmp/log"; then echo "FAIL  planted $fault: red, but not in \"$want\""; tail -30 "$tmp/log"; red=1
  else echo "PASS  planted $fault: red in \"$want\""; fi
done
[ "$n" -ge 15 ] || { echo "FAIL  only $n planted faults ran"; red=1; }
exit "$red"
