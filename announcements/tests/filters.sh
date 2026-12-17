#!/usr/bin/env bash
# Runs the two RESTActions' jq (the stage filter, then the final filter), extracted from the rendered chart, against
# announcement lists whose timestamps are built from the current time: only items active now (startsAt <= now < endsAt) are
# returned, the home action never returns service-scoped items, the service action returns the matching blueprint's items
# beside the wide ones, scope and optional fields are right, the order is stable, and the list is bounded.
# Needs helm, jq and yq (mikefarah v4). snowplow evaluates filters with gojq; jq 1.7 is the closest available stand-in.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail=0

cp -R "$repo/announcements" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
helm template announcements "$work/chart" --namespace krateo-system > "$work/rendered.yaml"
get() { yq "select(.kind == \"RESTAction\" and .metadata.name == \"$1\") | $2" "$work/rendered.yaml"; }
home_stage=$(get announcements-home '.spec.api[0].filter');   home_final=$(get announcements-home '.spec.filter')
svc_stage=$(get announcements-service '.spec.api[0].filter'); svc_final=$(get announcements-service '.spec.filter')
for v in "$home_stage" "$home_final" "$svc_stage" "$svc_final"; do
  [ -n "$v" ] && [ "$v" != null ] || { echo "FAIL: a filter did not render"; exit 1; }
done

check() { # description, actual, expected
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1"; echo "     want: $3"; echo "     got:  $2"; fail=1; fi
}
iso() { date -u -d "@$(( $(date -u +%s) + $1 ))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$(( $(date -u +%s) + $1 ))" +%Y-%m-%dT%H:%M:%SZ; }
past=$(iso -7200); soon=$(iso 7200); farpast=$(iso -86400); justpast=$(iso -60); now_=$(iso 0)

# item <name> <namespace> <severity> <startsAt> <endsAt> [blueprint] [withkeys]  -> a raw Announcement as the API returns it
item() {
  jq -nc --arg n "$1" --arg ns "$2" --arg sev "$3" --arg s "$4" --arg e "$5" --arg bp "${6:-}" --arg key "${7:-}" \
    '{metadata:{name:$n,namespace:$ns,managedFields:[{x:1}]},spec:({severity:$sev,title:("T "+$n),text:("body "+$n),startsAt:$s,endsAt:$e}
      + (if $bp != "" then {blueprint:$bp} else {} end)
      + (if $key != "" then {titleKey:($key+".t"),titleParams:{a:"b"},textKey:($key+".x"),textParams:{c:"d"}} else {} end))}'
}
list() { jq -sc '{announcements:{items:.}}'; } # stdin: items
# run <home|service> <blueprint or empty>  (stdin: the raw list)
run() {
  local stage final
  if [ "$1" = home ]; then stage=$home_stage final=$home_final; else stage=$svc_stage final=$svc_final; fi
  jq -c "$stage" | jq -c --arg bp "$2" '{announcements: ., blueprint: $bp}' | jq -c "$final"
}
names() { jq -c '[.items[].name]'; }

fixture() {
  {
    item plat-info krateo-system info "$past" "$soon"
    item plat-error krateo-system error "$past" "$soon"
    item plat-warn krateo-system warning "$past" "$soon" "" k.maint
    item tenant-a-1 tenant-a warning "$past" "$soon"
    item svc-a krateo-system warning "$past" "$soon" shop
    item svc-b krateo-system error "$past" "$soon" other
    item tenant-a-svc tenant-a info "$past" "$soon" shop
    item future krateo-system error "$soon" "$(iso 14400)"
    item expired krateo-system error "$farpast" "$justpast"
    item ends-exactly-now krateo-system error "$farpast" "$now_"
  } | list
}

check "home: only active items, no service-scoped ones, sorted error, warning, info" \
  "$(fixture | run home '' | names)" '["plat-error","plat-warn","tenant-a-1","plat-info"]'
check "service shop: the wide items plus the matching blueprint's, not another blueprint's" \
  "$(fixture | run service shop | names)" '["plat-error","plat-warn","svc-a","tenant-a-1","plat-info","tenant-a-svc"]'
check "service with no blueprint is the home list" "$(fixture | run service '' | names)" "$(fixture | run home '' | names)"
check "a future item is not shown" "$(fixture | run home '' | names | jq 'any(. == "future")')" false
check "an expired item and one that ends exactly now are not shown" \
  "$(fixture | run service shop | names | jq 'any(. == "expired" or . == "ends-exactly-now")')" false
check "scope: platform, tenant, service" \
  "$(fixture | run service shop | jq -c '[.items[] | {(.name): .scope}] | add')" \
  '{"plat-error":"platform","plat-warn":"platform","svc-a":"service","tenant-a-1":"tenant","plat-info":"platform","tenant-a-svc":"service"}'
check "an item carries severity, title, text, namespace and its times" \
  "$(fixture | run home '' | jq -c '.items[] | select(.name == "plat-info") | keys')" \
  '["endsAt","name","namespace","scope","severity","startsAt","text","title"]'
check "the four translation fields appear when set" \
  "$(fixture | run home '' | jq -c '.items[] | select(.name == "plat-warn") | [.titleKey, .titleParams, .textKey, .textParams]')" '["k.maint.t",{"a":"b"},"k.maint.x",{"c":"d"}]'
check "an item with none of them carries none, and no old key/params" \
  "$(fixture | run home '' | jq -c '.items[] | select(.name == "plat-info") | has("titleKey") or has("titleParams") or has("textKey") or has("textParams") or has("key") or has("params")')" false
check "an old spec.key / spec.params is not projected" \
  "$({ item old krateo-system info "$past" "$soon" | jq -c '.spec += {key:"x",params:{a:"b"}}'; } | list | run home '' | jq -c '.items[0] | has("key") or has("params")')" false
check "blueprint appears on service items" "$(fixture | run service shop | jq -c '[.items[] | select(.name == "svc-a") | .blueprint]')" '["shop"]'
check "count matches the list" "$(fixture | run home '' | jq -c '[.count, (.items | length)]')" '[4,4]'
check "the same list in another order gives byte-identical output" \
  "$(fixture | run service shop)" "$(fixture | jq -c '.announcements.items |= reverse' | run service shop)"
check "managed fields are not carried" "$(fixture | run home '' | jq -c 'tostring | test("managedFields")')" false
check "an item whose timestamp cannot be read is dropped, not shown" \
  "$({ item good krateo-system info "$past" "$soon"; item bad krateo-system info "not-a-time" "$soon"; } | list | run home '' | names)" '["good"]'
check "fractional seconds are read" \
  "$({ item frac krateo-system info "${past%Z}.250Z" "${soon%Z}.999Z"; } | list | run home '' | names)" '["frac"]'
check "a failed stage (nothing listed) gives an empty list, not an error" "$(echo '{}' | jq -c "$home_final")" '{"count":0,"items":[]}'
check "a non-string blueprint extra is ignored" \
  "$(fixture | jq -c "$svc_stage" | jq -c '{announcements: ., blueprint: 5}' | jq -c "$svc_final" | names)" '["plat-error","plat-warn","tenant-a-1","plat-info"]'
check "the list is cut at maxItems (50), after sorting" \
  "$(for i in $(seq 1 60); do item "n$(printf %02d "$i")" krateo-system info "$past" "$soon"; done | list | run home '' | jq -c '[.count, .items[0].name, .items[49].name]')" \
  '[50,"n01","n50"]'
exit $fail
