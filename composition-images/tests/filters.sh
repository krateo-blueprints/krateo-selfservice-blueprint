#!/usr/bin/env bash
# Runs the RESTAction's two jq filters, extracted from the rendered chart, against fixture lists. images: a sorted,
# de-duplicated list of imageIDs, the same for the same pods in any order, and bounded. reports: the bounded, cleaned
# reports of the fixture ConfigMaps, in a fixed order; the selector itself is proven live (hack/kind-composition-reports.sh).
# Needs helm, jq and yq (mikefarah v4). snowplow evaluates filters with gojq; jq 1.7 is the closest available stand-in.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail=0

cp -R "$repo/composition-images" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
helm template composition-images "$work/chart" --namespace krateo-system > "$work/rendered.yaml"
filter=$(yq '.spec.api[] | select(.name == "images") | .filter' "$work/rendered.yaml")
[ -n "$filter" ] && [ "$filter" != null ] || { echo "FAIL: no images stage filter rendered"; exit 1; }

check() { # description, actual, expected
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1"; echo "     want: $3"; echo "     got:  $2"; fail=1; fi
}
run() { jq -c "$filter" "$here/fixtures/$1.json"; }
D1=sha256:1111111111111111111111111111111111111111111111111111111111111111
D2=sha256:2222222222222222222222222222222222222222222222222222222222222222
D3=sha256:3333333333333333333333333333333333333333333333333333333333333333

check "no pods gives an empty list" "$(run pods-none)" '[]'
check "two replicas of one image give one entry" "$(run pods-two-replicas)" "[\"docker.io/library/nginx@$D2\"]"
check "containers and init containers are listed, sorted" "$(run pods-order-a)" "[\"r/a@$D1\",\"r/i@$D2\",\"r/z@$D3\"]"
check "the same pods in another order give byte-identical output" "$(run pods-order-a)" "$(run pods-order-b)"
check "terminating, Failed, Succeeded pods and unresolved imageIDs are ignored" "$(run pods-dead-and-unresolved)" "[\"r/live@$D1\"]"
check "the list is capped at maxImages (64)" "$(run pods-many | jq 'length')" '64'
check "an unresolved .images (stage failed) gives an empty list, not an error" "$(echo '{}' | jq -c "$filter")" '[]'
check "spec images are never read" "$(echo "{\"images\":{\"items\":[{\"metadata\":{},\"spec\":{\"containers\":[{\"image\":\"r/spec@$D1\"}]},\"status\":{\"phase\":\"Running\"}}]}}" | jq -c "$filter")" '[]'

filter=$(yq '.spec.api[] | select(.name == "reports") | .filter' "$work/rendered.yaml")
[ -n "$filter" ] && [ "$filter" != null ] || { echo "FAIL: no reports stage filter rendered"; exit 1; }
check "no report gives an empty list, not nothing: an earlier report must go away" "$(run reports-none)" '{"items":[],"omitted":0}'
check "the agreed keys are read, an unknown key is ignored, sorted by kind" "$(run reports-order-a | jq -cS .)" \
  '{"items":[{"kind":"quota","message":"","notHeld":[],"state":"none","truncated":false},{"kind":"tags","message":"The platform does not apply tags here.","notHeld":[{"key":"team","reason":"not on the platform'"'"'s key list"},{"key":"(all)","reason":"the platform'"'"'s key list was not found"}],"state":"not-served","truncated":false}],"omitted":0}'
check "the same reports in another order give byte-identical output" "$(run reports-order-a)" "$(run reports-order-b)"
check "a line splits on the first ': ' only, one without it is a reason, blank lines are dropped" "$(run reports-first-separator | jq -cS '.items[0].notHeld')" \
  '[{"key":"url","reason":"see https://x: y: z"},{"key":"","reason":"no separator here"}]'
check "control characters, line separators and bidirectional overrides go; markup, expressions, accents and emoji stay plain text" \
  "$(run reports-characters | jq -cS '.items[0]')" \
  '{"kind":"tags","message":"a b[31mred gnpx <b>${ .spec }</b> caffè 😀","notHeld":[{"key":"key","reason":"reason"},{"key":"foo","reason":"\"{}\\"}],"state":"requested","truncated":false}'
check "terminating, unlabelled and empty-kind ConfigMaps are skipped; one without data is an empty report" "$(run reports-skipped | jq -cS .)" \
  '{"items":[{"kind":"bare","message":"","notHeld":[],"state":"","truncated":false}],"omitted":0}'
check "five reports at most, the first by kind, the rest counted" "$(run reports-too-many | jq -c '[[.items[].kind], .omitted]')" '[["k1","k2","k3","k4","k5"],2]'
check "one character or entry too many is cut and said" "$(run reports-long | jq -c '.items[0] | [(.state | length), .state[39:], (.message | length), .message[299:], (.notHeld | length), .truncated]')" '[40,"…",300,"…",20,true]'
check "exactly the maximum is not cut" "$(run reports-long | jq -c '.items[1] | [(.state | length), (.message | length), .message[299:], (.notHeld | length), .truncated]')" '[40,300,"è",20,false]'
check "a long key and a long reason are cut and said" "$(run reports-long | jq -c '.items[2] | [(.notHeld[0].key | length), (.notHeld[0].reason | length), .truncated]')" '[100,200,true]'
big=$(python3 -I -c 'import json; t = "\u0001\n: x" * 200000; print(json.dumps({"reports": {"items": [{"metadata": {"name": str(i), "labels": {"krateo.io/composition-report": "big"}}, "data": {"state": t, "message": t, "notHeld": t}} for i in range(3)]}}))')
check "a report of several MB stays below 40 KB and says it was cut" "$(printf '%s' "$big" | jq -c "$filter" | jq -c '[(tostring | length) < 40000, (.items | all(.truncated)), (.items | length)]')" '[true,true,3]'
# The statusDataTemplate expressions a catalog entry declares, taken from chart/templates/_helpers.tpl: a stage that failed leaves no value, and
# then the expression must have NO output (core-provider keeps the old value), not null (it would drop the field); an empty answer is written.
expression() { grep -A1 -- "- forPath: $1\$" "$repo/chart/templates/_helpers.tpl" | sed -n "s/^ *expression: '\${ \(.*\) }'\$/\1/p"; }
for case in 'runningImages|{"images":[]}|[]' 'reports|{"reports":{"items":[],"omitted":0}}|[]' 'reportsOmitted|{"reports":{"items":[],"omitted":0}}|0'; do
  IFS='|' read -r field empty expected <<<"$case"
  e=$(expression "$field"); [ -n "$e" ] || { echo "FAIL no expression for $field"; fail=1; continue; }
  check "$field: a failed read has no output" "$(jq -nc "{api: {}} | $e")$(jq -nc "{} | $e")" ''
  check "$field: a read that found nothing is written" "$(jq -nc "{api: $empty} | $e")" "$expected"
done
exit $fail
