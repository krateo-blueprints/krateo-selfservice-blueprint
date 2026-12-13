#!/usr/bin/env bash
# Runs the RESTAction's two jq filters, extracted from the rendered chart, against fixtures: the page's figures and
# its not-Ready list are the same for the same compositions in any order, sorted, bounded, and never read a spec.
# Needs helm, jq and yq (mikefarah v4). snowplow evaluates filters with gojq; jq 1.7 is the closest available stand-in.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail=0

cp -R "$repo/child-platform-status" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
helm template child-platform-status "$work/chart" --namespace krateo-system > "$work/rendered.yaml"
final=$(yq 'select(.kind == "RESTAction") | .spec.filter' "$work/rendered.yaml")
stage=$(yq 'select(.kind == "RESTAction") | .spec.api[] | select(.name == "allCompositions") | .filter' "$work/rendered.yaml")
[ -n "$final" ] && [ "$final" != null ] || { echo "FAIL: no final filter rendered"; exit 1; }
[ -n "$stage" ] && [ "$stage" != null ] || { echo "FAIL: no allCompositions stage filter rendered"; exit 1; }

check() { # description, actual, expected
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1"; echo "     want: $3"; echo "     got:  $2"; fail=1; fi
}
run() { jq -c "$final" "$here/fixtures/$1.json"; }
q() { run "$1" | jq -c "$2"; }

check "installer version and Ready come from the Installer composition" \
  "$(q mixed-a '.installer')" \
  '{"found":true,"name":"installer","namespace":"krateo-system","version":"0.3.806","ready":true,"reason":"","message":""}'
check "counts cover everything read" "$(q mixed-a '.counts')" '{"total":7,"ready":3,"notReady":4,"shown":4,"more":0}'
check "not-Ready rows sort by kind, namespace, name; a missing Ready condition is NoReadyCondition; messages are cut to 120" \
  "$(q mixed-a '.notReady | map(.kind + "/" + .namespace + "/" + .name + ":" + .reason + ":" + (.message | length | tostring))')" \
  '["Alpha/another/a:NoReadyCondition:0","Alpha/team/a:ReconcileError:0","Alpha/team/b:ObserveFailed:120","Zeta/team/z1:Creating:21"]'
check "the same compositions in another order give byte-identical output" "$(run mixed-a)" "$(run mixed-b)"
check "the four figures, in order" "$(q mixed-a '.stats | map(.title + "=" + .value)')" '["Installer=0.3.806","Compositions=7","Ready=3","Not ready=4"]'
check "a Ready installer is neutral; not Ready compositions are red and highlighted" \
  "$(q mixed-a '[.stats[0].color, .stats[0].highlight, .stats[3].color, .stats[3].highlight]')" '["",false,"red",true]'
check "all Ready: no rows, the sentence says so, the figures are neutral" \
  "$(q all-ready '[.counts.notReady, (.notReady | length), .emptyTitle, .stats[3].color, .failed]')" '[0,0,"Every composition is Ready.","",false]'
check "an Installer that is not Ready names its reason in the figure and is orange" \
  "$(q installer-not-ready '[.installer.ready, .installer.reason, .installer.message, .stats[0].caption, .stats[0].color]')" \
  '[false,"Upgrading","helm upgrade in progress","Not ready: Upgrading","orange"]'
check "no Installer readable is said, never read as Ready" \
  "$(q no-installer '[.installer.found, .installer.ready, .stats[0].value, .stats[0].color]')" '[false,false,"not found","orange"]'
check "with two Installers the first by namespace and name is shown" "$(q two-installers '.installer.version')" '"0.3.806"'
check "a failed read with nothing read is failed, with the error" \
  "$(q read-failed '[.failed, .error, .counts.total, .emptyTitle]')" '[true,"compositiondefinitions is forbidden",0,"No compositions are readable by you."]'
check "a failed read of one kind with others read is not failed, and the error is kept" \
  "$(q partial '[.failed, .error, .counts.total]')" '[false,"one kind failed",1]'
check "an empty result has no installer and no rows" "$(echo '{}' | jq -c "$final" | jq -c '[.installer.found, .counts.total, (.notReady | length)]')" '[false,0,0]'

# The list is cut at maxNotReady (50) after sorting; the counts stay the full ones.
many=$(jq -nc '{allCompositions: [range(0;60) | {kind:"K", name:("n" + (. | tostring | if length < 2 then "0" + . else . end)), ns:"team", version:"", conditions:[{type:"Ready",status:"False",reason:"Creating"}]}]}')
check "the list is cut at maxNotReady and the counts are not" \
  "$(echo "$many" | jq -c "$final" | jq -c '[(.notReady | length), .counts.notReady, .counts.more, .notReady[0].name, .notReady[49].name, .stats[3].caption]')" \
  '[50,60,10,"n00","n49","first 50 listed below"]'

# The stage projection reads status and metadata only: never a spec, and a composition with no status is kept.
check "the stage keeps kind, name, namespace, chart version and conditions only" \
  "$(jq -c "$stage" "$here/fixtures/raw-list.json")" \
  '[{"kind":"Alpha","name":"a","ns":"team","version":"1.0.0","conditions":[{"type":"Ready","status":"True"}]},{"kind":"Beta","name":"nostatus","ns":"team","version":"","conditions":[]}]'
check "the stage never reads a spec" "$(printf '%s' "$stage" | grep -c '\.spec')" '0'
exit $fail
