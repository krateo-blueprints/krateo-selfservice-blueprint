#!/usr/bin/env bash
# The audit records of the controller against the audit library's own check, not only against this chart's own expectations.
#
#   usage: bash break-glass/tests/audit-schema.sh      (needs bash 4+, jq, go; reads the network once, for `go install`)
#
# Runs tests/audit.sh with KEEP_SENT, which keeps every OTLP request its fake collector received, then feeds each one to
# `auditschema check -writer controller` (github.com/krateo-platformops/audit, the version in AUDIT_VERSION below): the library's own
# audit.CheckRecord, the check a Go writer's tests use. Passes only when
#   1. every record sent, for every step the controller writes, passes the check (exit 0 and no violation line);
#   2. all five steps were really checked: request, approval, denial, withdrawal (revoke) and end (expiry);
#   3. a planted broken record (the same record with its outcome removed) FAILS the check (exit 1), so a pass above means something.
# Two cases of the suite send records that this check must refuse, on purpose, and tests/audit.sh does not keep them for it: a names file
# with scope_name switched off (a record without a key the library requires on every grant step), and a decision whose grant names nobody
# (the grant policy makes that state unreachable; the controller sends no acted_by, never a guess; the library offers no way to mark it on a
# denial). They are listed in the output below so that nobody reads "all passed" as "all of the suite's records".
# A violation line names a key and a reason, never a value, so printing it leaks nothing.
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
AUDIT_VERSION=${AUDIT_VERSION:-v0.32.0}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fails=$((fails+1)); }

command -v jq >/dev/null && command -v go >/dev/null || { echo "need jq and go"; exit 2; }
GOBIN="$T/bin" go install "github.com/krateo-platformops/audit/cmd/auditschema@${AUDIT_VERSION}" 2> "$T/go.err" \
  || { echo "cannot install auditschema ${AUDIT_VERSION}:"; sed -n 1,5p "$T/go.err"; exit 2; }
CHECK="$T/bin/auditschema"
echo "auditschema ${AUDIT_VERSION}"

KEEP_SENT="$T/sent" bash "$HERE/tests/audit.sh" > "$T/audit.out" 2>&1 \
  || { echo "tests/audit.sh itself failed:"; tail -5 "$T/audit.out"; exit 2; }
echo "not checked, on purpose: scope_name switched off in the names file; a denial whose grant names nobody (see the header of this script)"
n=$(find "$T/sent" -name '*.json' | wc -l | tr -d ' ')
[ "$n" -gt 0 ] && ok "$n OTLP requests kept from tests/audit.sh" || { bad "no OTLP request was kept"; exit 1; }

action_key=$(jq -r '.keys.action' "$HERE/files/audit-names.json")
outcome_key=$(jq -r '.keys.outcome' "$HERE/files/audit-names.json")
for f in "$T"/sent/*.json; do
  # a request the collector refused on purpose (a mode of the suite) is still a record the controller wrote: all must pass
  jq -r --arg k "$action_key" '[.. | objects | select(.key? == $k) | .value.stringValue] | .[]' "$f" >> "$T/actions.txt"
  out=$("$CHECK" check -writer controller "$f" 2>&1); rc=$?
  if [ "$rc" -ne 0 ]; then
    bad "$(basename "$f") breaks the schema (exit $rc): $(head -c 400 <<<"$out")"
    # which records of the request: the action, and the names (never the values) of the acted_by and grant keys each carries
    jq -c '[.resourceLogs[]?.scopeLogs[]?.logRecords[]? | {action: ([.attributes[]? | select(.key == "krateo.action") | .value.stringValue] | first), has: [.attributes[]?.key | select(startswith("krateo.audit.acted_by.") or startswith("krateo.audit.grant."))] }]' "$f" 2>&1 | head -c 700
    echo
    mkdir -p "${RESULTS:-/tmp/results}/failing-records" && cp "$f" "${RESULTS:-/tmp/results}/failing-records/"
  fi
done
[ "$fails" -eq 0 ] && ok "every record passes auditschema check -writer controller ($(wc -l < "$T/actions.txt" | tr -d ' ') records)"

for step in requested approved denied revoked expired; do
  a=$(jq -r --arg s "$step" '.actions[$s]' "$HERE/files/audit-names.json")
  if grep -qxF "$a" "$T/actions.txt"; then ok "step $step ($a) was checked"; else bad "step $step ($a) was never sent, so never checked"; fi
done

# the planted broken record: the first record's request with its outcome attribute removed
first=$(ls "$T"/sent/*.json | head -1)
jq --arg k "$outcome_key" 'walk(if type == "array" then map(select((type == "object" and .key? == $k) | not)) else . end)' "$first" > "$T/broken.json"
if cmp -s "$first" "$T/broken.json"; then bad "the planted record is the same as the original (no outcome attribute found under '$outcome_key')"
else
  out=$("$CHECK" check -writer controller "$T/broken.json" 2>&1); rc=$?
  if [ "$rc" -eq 1 ]; then ok "a record without its outcome FAILS the check (exit 1: $(head -c 200 <<<"$out"))"; else bad "a record without its outcome was not refused (exit $rc)"; fi
fi

echo; [ "$fails" -eq 0 ] && echo "audit schema check: all passed" || echo "audit schema check: $fails failed"
[ "$fails" -eq 0 ]
