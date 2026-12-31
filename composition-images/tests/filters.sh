#!/usr/bin/env bash
# Runs the RESTAction's jq filter, extracted from the rendered chart, against fixture pod lists: the output is a sorted,
# de-duplicated list of imageIDs, the same for the same pods in any order, and bounded.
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
# The statusDataTemplate expressions a catalog entry declares, taken from chart/templates/_helpers.tpl: a stage that failed leaves no value, and
# then the expression must have NO output (core-provider keeps the old value), not null (it would drop the field); an empty answer is written.
expression() { grep -A1 -- "- forPath: $1\$" "$repo/chart/templates/_helpers.tpl" | sed -n "s/^ *expression: '\${ \(.*\) }'\$/\1/p"; }
for case in 'runningImages|{"images":[]}|[]'; do
  IFS='|' read -r field empty expected <<<"$case"
  e=$(expression "$field"); [ -n "$e" ] || { echo "FAIL no expression for $field"; fail=1; continue; }
  check "$field: a failed read has no output" "$(jq -nc "{api: {}} | $e")$(jq -nc "{} | $e")" ''
  check "$field: a read that found nothing is written" "$(jq -nc "{api: $empty} | $e")" "$expected"
done
exit $fail
