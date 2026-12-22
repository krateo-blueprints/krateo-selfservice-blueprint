#!/usr/bin/env bash
# Self-test of hack/crdcheck-official.sh with a stubbed docker (no docker needed): the real run is in CI only.
# The stub behaves like crdcheck on what it is given: a chart file that is not there exits 2; the planted chart (backup-copy without
# jobs.maxItems) exits 1 unless the mode is "blind"; every other chart exits as the mode says. It also checks that the packaged chart
# carries a real version, never CHART_VERSION, and that the CompositionDefinition is passed.
set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/docker" <<'S'
#!/usr/bin/env bash
# docker run --rm -v DIR:/w:ro IMAGE crdcheck --chart /w/X [--definition /w/Y] --output json
mount="" chart="" def=""
while [ $# -gt 0 ]; do case "$1" in -v) mount="${2%%:*}"; shift;; --chart) chart="${2#/w/}"; shift;; --definition) def="${2#/w/}"; shift;; esac; shift; done
[ -f "$mount/$chart" ] || { echo "chart unreadable" >&2; exit 2; }
if tar -xzOf "$mount/$chart" --wildcards '*/Chart.yaml' | grep -q CHART_VERSION; then echo "CHART_VERSION left in the package" >&2; exit 2; fi
case "$chart" in planted.tgz) [ "$STUB_MODE" = blind ] && exit 0 || exit 1;; esac
[ -n "$def" ] && [ ! -f "$mount/$def" ] && exit 2
case "$STUB_MODE" in good|blind) exit 0;; refuse) exit 1;; usage) exit 2;; esac
S
chmod +x "$tmp/docker"
fails=0
run() { # mode, want (0 pass / 1 fail)
  STUB_MODE="$1" CRDCHECK_DOCKER="$tmp/docker" bash "$here/crdcheck-official.sh" > "$tmp/out" 2>&1; rc=$?
  if { [ "$2" = 0 ] && [ "$rc" -eq 0 ]; } || { [ "$2" = 1 ] && [ "$rc" -ne 0 ]; }; then echo "ok: mode $1 -> exit $rc"; else echo "FAIL: mode $1 -> exit $rc"; sed 's/^/   /' "$tmp/out" | tail -8; fails=$((fails+1)); fi
}
run good 0
run refuse 1      # a chart whose CRD would be refused fails the step
run usage 1       # exit 2 on a real chart is not valid either
run blind 1       # the planted control exiting 0 means the check is blind: fail
# the list: every chart but the fixtures, so a real run covers many charts (the stub passes them all)
STUB_MODE=good CRDCHECK_DOCKER="$tmp/docker" bash "$here/crdcheck-official.sh" > "$tmp/out" 2>&1
n=$(grep -c '^ok  ' "$tmp/out"); if [ "$n" -ge 20 ] && ! grep -q 'fixture' "$tmp/out"; then echo "ok: $n charts checked, no fixture"; else echo "FAIL: $n charts checked or a fixture listed"; fails=$((fails+1)); fi
# a new chart with no schema and no exception fails; named in no-schema.txt it is skipped; an empty tree is vacuous
root="$tmp/root"; mkdir -p "$root/hack/crdgen" "$root/newchart"; cp "$here/crdgen/crdcheck.image" "$root/hack/crdgen/"
cp -R "$here/../backup-copy" "$root/backup-copy"; printf 'apiVersion: v2\nname: newchart\nversion: CHART_VERSION\n' > "$root/newchart/Chart.yaml"
CRDCHECK_ROOT="$root" STUB_MODE=good CRDCHECK_DOCKER="$tmp/docker" bash "$here/crdcheck-official.sh" > "$tmp/out" 2>&1; rc=$?
if [ "$rc" -ne 0 ] && grep -q "newchart has a Chart.yaml and no values.schema.json" "$tmp/out"; then echo "ok: an unlisted chart without a schema fails"; else echo "FAIL: unlisted chart rc=$rc"; fails=$((fails+1)); fi
echo "newchart  no schema yet" > "$root/hack/crdgen/no-schema.txt"
CRDCHECK_ROOT="$root" STUB_MODE=good CRDCHECK_DOCKER="$tmp/docker" bash "$here/crdcheck-official.sh" > "$tmp/out" 2>&1; rc=$?
if [ "$rc" -eq 0 ] && grep -q "skip  newchart" "$tmp/out"; then echo "ok: a named exception is skipped"; else echo "FAIL: exception rc=$rc"; fails=$((fails+1)); fi
rm -rf "$root/backup-copy" "$root/newchart"
CRDCHECK_ROOT="$root" STUB_MODE=good CRDCHECK_NO_CONTROL=1 CRDCHECK_DOCKER="$tmp/docker" bash "$here/crdcheck-official.sh" > "$tmp/out" 2>&1; rc=$?
if [ "$rc" -ne 0 ] && grep -q "vacuous" "$tmp/out"; then echo "ok: an empty list fails"; else echo "FAIL: empty list rc=$rc"; fails=$((fails+1)); fi
[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
