#!/usr/bin/env bash
# The age of the child access token is read from a stored time that ends in Z ("2026-12-01T00:00:00Z"). It must be read as UTC whatever
# time zone the process that renders the chart runs in. This writes a suite whose stored time is "a day minus 30 minutes ago" (not due) and
# "a day plus 30 minutes ago" (due) with rotationDays 1, runs it with TZ set to a zone east of UTC and one west of it, and requires the
# same answer in both: not due -> generation 3 stays, due -> generation 4. Run from the repository root: needs helm, the unittest plugin, PyYAML.
set -euo pipefail
cd "$(dirname "$0")/.."
src=chart/tests/child_access_rotation_epoch_test.yaml
out=chart/tests/zz_timezone_generated_test.yaml
trap 'rm -f "$out"' EXIT
mk() { # $1 = file, $2 = seconds ago, $3 = expected token name
python3 -I - "$src" "$1" "$2" "$3" <<'PY'
import re, sys, datetime
src, dst, ago, want = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
s = open(src).read()
t = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(seconds=ago)).strftime("%Y-%m-%dT%H:%M:%SZ")
s = s.replace('rotatedAt: "2999-01-01T00:00:00Z"', 'rotatedAt: "%s"' % t)
s = s.replace("  childAccess.rotationEpoch: 1.0\n", "  childAccess.rotationDays: 1\n  childAccess.rotationEpoch: 0\n")
head = s[:s.index("tests:\n")]
head = head.replace("suite: child access rotation, raising the epoch rotates at once", "suite: child access rotation by age, in any time zone")
body = """tests:
  - it: stored %ds ago with rotationDays 1 -> %s
    documentSelector: {path: kind, value: Vcluster}
    template: templates/vcluster.yaml
    asserts:
      - matchRegex: {path: 'spec.experimental.deploy.vcluster.manifests', pattern: 'name: %s\\n'}
""" % (ago, want, want)
open(dst, "w").write(head + body)
PY
}
fail=0
for tz in Europe/Rome America/New_York Pacific/Auckland UTC; do
  for case in "84600 showback-reader-token-3" "88200 showback-reader-token-4"; do
    set -- $case
    mk "$out" "$1" "$2"
    if TZ="$tz" bash hack/unittest-chart.sh -f 'tests/zz_timezone_generated_test.yaml' >/tmp/tz-ut.log 2>&1; then echo "PASS  TZ=$tz  stored $1 s ago -> $2"; else echo "FAIL  TZ=$tz  stored $1 s ago -> $2"; tail -15 /tmp/tz-ut.log; fail=1; fi
  done
done
exit $fail
