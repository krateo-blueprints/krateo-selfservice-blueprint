#!/usr/bin/env bash
# The two suites platform_owned_pull_namespace_{clean,other}_test render the same faked platform, one for a CR that names another
# pull namespace, Secret name, key and broker namespace. What they render must be the same documents.
# No snapshot is stored: the chart is copied to a temporary folder, a matchSnapshot is added to every test of the two suites there,
# helm-unittest writes both snapshot files, and they are compared (a file is keyed by the test names, the same in both suites).
# Needs helm, the unittest plugin, PyYAML. Run from the repository root.
set -euo pipefail
root="$PWD"
t="$(mktemp -d)"; trap 'rm -rf "$t"' EXIT
cp -R chart "$t/chart"; cp -R child-platform-profile "$t/profile"
find "$t" -name Chart.yaml -exec sed -i.bak 's/CHART_VERSION/0.0.0-ci/g' {} + ; find "$t" -name '*.bak' -delete
helm template child-platform-profile "$t/profile" -s templates/profile.yaml > "$t/profile-cr.yaml"
cp "$t"/chart/tests/fixtures/*.yaml "$t/chart/templates/"
for s in clean other; do
  f="$t/chart/tests/platform_owned_pull_namespace_${s}_test.yaml"
  rm -f "$t/chart/tests/__snapshot__/platform_owned_pull_namespace_${s}_test.yaml.snap"
  awk '{print} /^    asserts:$/ {print "      - matchSnapshot: {}"}' "$f" > "$f.new" && mv "$f.new" "$f"
  grep -q 'matchSnapshot' "$f" || { echo "FAIL no matchSnapshot could be added to the $s suite"; exit 1; }
done
python3 -I "$root/hack/unittest-chart-profile.py" "$t/profile-cr.yaml" "$t/chart/tests"
rc=0
helm unittest -f 'tests/platform_owned_pull_namespace_*_test.yaml' "$t/chart" || rc=1
compare() { # file file
  local f
  for f in "$1" "$2"; do
    [ -s "$f" ] || { echo "FAIL missing or empty snapshot: $(basename "$f")"; return 1; }
    grep -q 'kind: Vcluster$' "$f" || { echo "FAIL no Vcluster in the snapshot: $(basename "$f")"; return 1; }
  done
  cmp "$1" "$2"
}
d="$t/chart/tests/__snapshot__"
clean="$d/platform_owned_pull_namespace_clean_test.yaml.snap"; other="$d/platform_owned_pull_namespace_other_test.yaml.snap"
compare "$other" "$clean" || { echo "FAIL the two renders differ, or cannot be compared"; exit 1; }
echo "same: the CR's pull namespace, name, key and broker namespace change nothing"
# controls: a changed line, a missing file, an empty file and a file without the Vcluster must each be refused
cp "$clean" "$t/changed"; echo "planted: a changed line" >> "$t/changed"
: > "$t/empty"; echo "no documents" > "$t/novcluster"
for p in "$t/changed" "$t/missing" "$t/empty" "$t/novcluster"; do
  if compare "$p" "$clean" > /dev/null 2>&1; then echo "FAIL the check does not refuse: $(basename "$p")"; exit 1; fi
done
if compare "$t/novcluster" "$t/novcluster" > /dev/null 2>&1; then echo "FAIL two files without a Vcluster pass"; exit 1; fi
echo "control: planted files are refused"
if [ "$rc" != 0 ]; then echo "FAIL the two suites do not pass"; exit 1; fi
