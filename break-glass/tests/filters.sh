#!/usr/bin/env bash
# Runs the admin page's list RESTAction jq (the stage filter, then the final filter), extracted from the rendered chart, against grant
# lists as the API returns them: one row per grant with the eight asked fields, a grant with no phase yet shown as Requested, the
# gateway-route line only on an Active grant, newest first, bounded by portal.maxRows, and nothing but what the table needs kept of
# an object. Needs helm, jq and yq (mikefarah v4). snowplow evaluates filters with gojq; jq 1.7 is the closest available stand-in.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail=0

cp -R "$repo/break-glass" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
render() { helm template break-glass "$work/chart" --namespace krateo-system --set pamHop.serviceAccount.name=gw-pam-hop --set portal.enabled=true "$@" > "$work/rendered.yaml"; }
get() { yq "select(.kind == \"RESTAction\" and .metadata.name == \"breakglass-admin-list\") | $1" "$work/rendered.yaml"; }
render
stage=$(get '.spec.api[0].filter'); final=$(get '.spec.filter')
for v in "$stage" "$final"; do [ -n "$v" ] && [ "$v" != null ] || { echo "FAIL: a filter did not render"; exit 1; }; done

check() { # description, actual, expected
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1"; echo "     want: $3"; echo "     got:  $2"; fail=1; fi
}
# grant <name> <created> <requester> <scope> <phase or empty> [approvedBy] [expiresAt]  -> a raw Grant as the API returns it
grant() {
  jq -nc --arg n "$1" --arg c "$2" --arg r "$3" --arg s "$4" --arg p "$5" --arg a "${6:-}" --arg e "${7:-}" \
    '{metadata:{name:$n,creationTimestamp:$c,managedFields:[{x:1}]},
      spec:{requester:$r,reason:("why " + $n),scope:$s,duration:"1h"},
      status:(({} + (if $p != "" then {phase:$p} else {} end) + (if $a != "" then {approvedBy:$a} else {} end) + (if $e != "" then {expiresAt:$e} else {} end)))}'
}
run() { jq -c "$stage" | jq -c '{grants: .}' | jq -c "$final"; }  # stdin: {"grants":{"items":[...]}}, what the stage sees
list() { jq -sc '{grants: {items: .}}'; }

fixture() {
  {
    grant old 2026-12-01T10:00:00Z alice view Expired bob 2026-12-01T11:00:00Z
    grant fresh 2026-12-03T10:00:00Z carol cluster-admin ""
    grant live 2026-12-02T10:00:00Z alice cluster-admin Active bob 2026-12-02T12:00:00Z
    grant nope 2026-12-02T09:00:00Z dave view Denied
  } | list
}
out=$(fixture | run)
check "newest first, one row per grant" "$(jq -c '[.rows[].name]' <<<"$out")" '["fresh","live","nope","old"]'
check "count" "$(jq -c .count <<<"$out")" 4
check "a grant with no phase yet is Requested" "$(jq -r '.rows[] | select(.name == "fresh") | .phase' <<<"$out")" Requested
check "the asked fields on a row" "$(jq -c '.rows[] | select(.name == "live") | del(.access)' <<<"$out")" \
  '{"name":"live","requester":"alice","scope":"cluster-admin","reason":"why live","duration":"1h","phase":"Active","approvedBy":"bob","expiresAt":"2026-12-02T12:00:00Z"}'
check "only an Active grant carries the gateway-route line" "$(jq -c '[.rows[] | {name, access}]' <<<"$out")" \
  '[{"name":"fresh","access":""},{"name":"live","access":"Through the PAM gateway route only"},{"name":"nope","access":""},{"name":"old","access":""}]'
check "no object internals survive (managedFields, created)" "$(jq -c '[.rows[] | keys] | add | unique' <<<"$out")" \
  '["access","approvedBy","duration","expiresAt","name","phase","reason","requester","scope"]'
check "an empty list is count 0" "$(echo '{"grants":{"items":[]}}' | run | jq -c .)" '{"count":0,"rows":[]}'
check "a failed read (no items) is count 0, never an error" "$(echo '{}' | jq -c "$stage" | jq -c '{grants: .}' | jq -c "$final")" '{"count":0,"rows":[]}'

render --set portal.maxRows=2
final=$(get '.spec.filter')
check "the list is cut at portal.maxRows, after sorting" "$(fixture | run | jq -c '[.rows[].name]')" '["fresh","live"]'

exit $fail
