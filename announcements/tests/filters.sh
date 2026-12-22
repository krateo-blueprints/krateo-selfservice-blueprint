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
blp_stage=$(get announcements-blueprint '.spec.api[0].filter'); blp_final=$(get announcements-blueprint '.spec.filter')
svc_stage=$(get announcements-service '.spec.api[0].filter'); svc_final=$(get announcements-service '.spec.filter')
derive_it=$(get announcements-service '.spec.api[2].dependsOn.iterator'); disc_it=$(get announcements-service '.spec.api[1].dependsOn.iterator')
for v in "$home_stage" "$home_final" "$svc_stage" "$svc_final" "$blp_stage" "$blp_final"; do
  [ -n "$v" ] && [ "$v" != null ] || { echo "FAIL: a filter did not render"; exit 1; }
done

check() { # description, actual, expected
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1"; echo "     want: $3"; echo "     got:  $2"; fail=1; fi
}
iso() { date -u -d "@$(( $(date -u +%s) + $1 ))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$(( $(date -u +%s) + $1 ))" +%Y-%m-%dT%H:%M:%SZ; }
past=$(iso -7200); soon=$(iso 7200); farpast=$(iso -86400); justpast=$(iso -60); now_=$(iso 0)

# item <name> <namespace> <severity> <startsAt> <endsAt> [blueprint] [withkeys]  -> a raw Announcement as the API returns it
item() {
  jq -nc --arg bpns "${8:-}" --arg n "$1" --arg ns "$2" --arg sev "$3" --arg s "$4" --arg e "$5" --arg bp "${6:-}" --arg key "${7:-}" \
    '{metadata:{name:$n,namespace:$ns,managedFields:[{x:1}]},spec:({severity:$sev,title:("T "+$n),text:("body "+$n),startsAt:$s,endsAt:$e}
      + (if $bp != "" then {blueprint:$bp} else {} end)
      + (if $bpns != "" then {blueprintNamespace:$bpns} else {} end)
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

# The blueprint derived from the composition's identity (the two stages disc and composition, then the final filter). The
# iterators are the chart's own jq; here the discovery document and the composition are stand-ins.
disc_doc='{"resources":[{"kind":"Shop","name":"shops"},{"kind":"Shop","name":"shops/status"},{"kind":"Other","name":"others"}]}'
disc_flt=$(get announcements-service '.spec.api[1].filter'); comp_flt=$(get announcements-service '.spec.api[2].filter')
derive_run() { # <extras json> <composition cd label or empty> -> names (the chart's own stage filters over stand-in answers)
  local ex="$1" cd="$2" cdns="${3:-}" disc comp
  disc=$(jq -c '{disc: .}' <<<"$disc_doc" | jq -c "$disc_flt")
  comp=$(jq -nc --arg cd "$cd" --arg cdns "$cdns" 'if $cd == "" then {composition: {}} else {composition: {metadata: {labels: ({"krateo.io/composition-definition-name": $cd} + (if $cdns == "" then {} else {"krateo.io/composition-definition-namespace": $cdns} end))}}} end' | jq -c "$comp_flt")
  fixture | jq -c "$svc_stage" | jq -c --argjson ex "$ex" --argjson disc "$disc" --argjson comp "$comp" '({announcements: .} + $ex + {disc: $disc, composition: $comp})' | jq -c "$svc_final" | names
}
good='{"apiVersion":"composition.krateo.io/v1-0-0","kind":"Shop","name":"s1","namespace":"tenant-a"}'
check "derived: the composition's blueprint label picks that blueprint's notices beside the wide ones" \
  "$(derive_run "$good" shop)" "$(fixture | run service shop | names)"
check "derived: another blueprint's notices are not shown" "$(derive_run "$good" shop | jq 'any(. == "svc-b")')" false
check "derived: an unreadable composition (no label) gives the home list" "$(derive_run "$good" '')" "$(fixture | run home '' | names)"
check "derived: an explicit blueprint extra overrides the derived one" \
  "$(derive_run "$(jq -c '. + {blueprint:"other"}' <<<"$good")" shop)" "$(fixture | run service other | names)"
check "the disc stage keeps kind and plural and drops sub-resources" "$(jq -c '{disc: .}' <<<"$disc_doc" | jq -c "$disc_flt")" '{"resources":[{"kind":"Shop","name":"shops"},{"kind":"Other","name":"others"}]}'
check "derived: a label that is not a DNS-1123 name is ignored" "$(derive_run "$good" 'a/b')" "$(fixture | run home '' | names)"
iter() { jq -c "$1" <<<"$2"; }
dres='{"disc":{"resources":[{"kind":"Shop","name":"shops"}]}}'
check "disc iterator: valid identity yields the group and version to read" "$(iter "$disc_it" "$good")" '[{"group":"composition.krateo.io","version":"v1-0-0"}]'
check "composition iterator: valid identity yields the plural from discovery" \
  "$(iter "$derive_it" "$(jq -c '. + '"$dres" <<<"$good")")" '[{"group":"composition.krateo.io","version":"v1-0-0","plural":"shops","ns":"tenant-a","name":"s1"}]'
for bad in '../../x' 'a/b' 'a b' 'A' 'x?y=1' '..' '%2e%2e' '-a'; do
  check "iterators refuse a malformed name ($bad)" \
    "$(iter "$derive_it" "$(jq -c --arg n "$bad" '. + {name:$n} + '"$dres" <<<"$good")")/$(iter "$disc_it" "$(jq -c --arg n "$bad" '. + {name:$n}' <<<"$good")")" '[]/[]'
done
check "iterators refuse a malformed namespace" "$(iter "$derive_it" "$(jq -c '. + {namespace:"t/../x"} + '"$dres" <<<"$good")")" '[]'
check "iterators refuse a malformed apiVersion" "$(iter "$disc_it" "$(jq -c '. + {apiVersion:"a/b/c"}' <<<"$good")")/$(iter "$disc_it" "$(jq -c '. + {apiVersion:"v1"}' <<<"$good")")" '[]/[]'
check "iterators refuse non-string extras" "$(iter "$disc_it" '{"apiVersion":5,"kind":{},"name":[],"namespace":null}')" '[]'
check "a kind with no plural in discovery makes no call" "$(iter "$derive_it" "$(jq -c '. + {kind:"Nope"} + '"$dres" <<<"$good")")" '[]'
check "the sub-resource entry (shops/status) is never taken as the plural" \
  "$(iter "$derive_it" "$(jq -c '. + {disc:{resources:[{kind:"Shop",name:"shops/status"}]}}' <<<"$good")")" '[]'

# Blueprints that share a name: a notice that names a namespace shows only for that namespace, one that does not shows for the name anywhere.
nsfix() {
  {
    item plat-info krateo-system info "$past" "$soon"
    item shop-any krateo-system warning "$past" "$soon" shop
    item shop-a krateo-system warning "$past" "$soon" shop "" team-a
    item shop-b krateo-system warning "$past" "$soon" shop "" team-b
    item other-a krateo-system error "$past" "$soon" other "" team-a
  } | list
}
page() { # <extras json> -> names, through the blueprint-page action's own stage and final filter
  nsfix | jq -c "$blp_stage" | jq -c --argjson ex "$1" '{announcements: .} + $ex' | jq -c "$blp_final" | names
}
check "page: same name in team-a, a notice for team-a and one for any namespace, not team-b's" \
  "$(page '{"name":"shop","namespace":"team-a"}')" '["shop-a","shop-any","plat-info"]'
check "page: same name in team-b" "$(page '{"name":"shop","namespace":"team-b"}')" '["shop-any","shop-b","plat-info"]'
check "page: a blueprint of another namespace sees no notice of this name that names another namespace" \
  "$(page '{"name":"shop","namespace":"team-c"}')" '["shop-any","plat-info"]'
check "page: another blueprint's notices are not shown" "$(page '{"name":"shop","namespace":"team-a"}' | jq 'any(. == "other-a")')" false
check "page: no namespace extra shows only the notices that name none" "$(page '{"name":"shop"}')" '["shop-any","plat-info"]'
check "page: an invalid namespace is taken as absent" "$(page '{"name":"shop","namespace":"a/b"}')" '["shop-any","plat-info"]'
for ex in '{}' '{"namespace":"team-a"}' '{"name":"a/b","namespace":"team-a"}' '{"name":"../x"}' '{"name":5}' '{"name":"UPPER"}'; do
  check "page: a missing or invalid name ($ex) gives the home list" "$(page "$ex")" "$(nsfix | jq -c "$home_stage" | jq -c '{announcements: .}' | jq -c "$home_final" | names)"
done
check "page: same output as the service action for the same blueprint (shape, order)" \
  "$(nsfix | jq -c "$blp_stage" | jq -c '{announcements: ., name: "shop", namespace: "team-a"}' | jq -c "$blp_final")" \
  "$(nsfix | jq -c "$svc_stage" | jq -c '{announcements: ., blueprint: "shop"}' | jq -c "$svc_final" | jq -c '.items |= map(select(.name != "shop-b")) | .count = (.items | length)')"
check "page: a notice that names a namespace carries no extra field" "$(page '{"name":"shop","namespace":"team-a"}' >/dev/null; nsfix | jq -c "$blp_stage" | jq -c '{announcements: ., name: "shop", namespace: "team-a"}' | jq -c "$blp_final" | jq -c '[.items[] | has("blueprintNamespace")] | any')" false
check "page: the name is only compared, never spliced into a path" "$(get announcements-blueprint '.spec.api | length')/$(get announcements-blueprint '.spec.api[0].path')" "1//apis/selfservice.krateo.io/v1alpha1/announcements"

# the same rule on the composition page: the composition's own namespace label
check "derived: a composition of team-a gets team-a's notice and the any-namespace one" \
  "$(nsfix | jq -c "$svc_stage" | jq -c --argjson ex "$good" '({announcements: .} + $ex + {disc: '"$(jq -c '{disc: .}' <<<"$disc_doc" | jq -c "$disc_flt" | jq -c .)"', composition: {cd: "shop", cdns: "team-a"}})' | jq -c "$svc_final" | names)" '["shop-a","shop-any","plat-info"]'
nsderive() { # <cd> <cdns> -> names for the nsfix list
  local disc comp
  disc=$(jq -c '{disc: .}' <<<"$disc_doc" | jq -c "$disc_flt")
  comp=$(jq -nc --arg cd "$1" --arg ns "$2" '{composition: {metadata: {labels: ({"krateo.io/composition-definition-name": $cd} + (if $ns == "" then {} else {"krateo.io/composition-definition-namespace": $ns} end))}}}' | jq -c "$comp_flt")
  nsfix | jq -c "$svc_stage" | jq -c --argjson ex "$good" --argjson disc "$disc" --argjson comp "$comp" '({announcements: .} + $ex + {disc: $disc, composition: $comp})' | jq -c "$svc_final" | names
}
check "derived: a composition of team-a: its notice and the any-namespace one, not team-b's" "$(nsderive shop team-a)" '["shop-a","shop-any","plat-info"]'
check "derived: a composition of team-b" "$(nsderive shop team-b)" '["shop-any","shop-b","plat-info"]'
check "derived: a composition with no namespace label matches no notice that names a namespace" "$(nsderive shop '')" '["shop-any","plat-info"]'
check "derived: the plain blueprint override matches on the name only" \
  "$(nsfix | jq -c "$svc_stage" | jq -c '{announcements: ., blueprint: "shop"}' | jq -c "$svc_final" | names)" '["shop-a","shop-any","shop-b","plat-info"]'
check "home: never shows a notice that has a blueprint, whatever its namespace" "$(nsfix | jq -c "$home_stage" | jq -c '{announcements: .}' | jq -c "$home_final" | names)" '["plat-info"]'

# The create form's schema (announcements-admin-form): the tenant namespace is required and has no preset, the times have no
# preset, and every field carries its translation keys. Run over a stand-in namespace list; each check has a planted fault
# (the filter text altered the way a regression would) that it must catch.
form_final=$(get announcements-admin-form '.spec.filter')
[ -n "$form_final" ] && [ "$form_final" != null ] || { echo "FAIL: the admin form filter did not render"; exit 1; }
form() { # <filter> <namespaces json> -> the answer
  jq -nc --argjson ns "$2" '{namespaces: $ns}' | jq -c "$1"
}
schema_of() { jq -c '.stringSchema | fromjson'; }
two='["tenant-a","tenant-b"]'
check "form: with tenants the tenant namespace is a required field" \
  "$(form "$form_final" "$two" | schema_of | jq -c '.required | index("__namespace__") != null')" true
check "form: the tenant namespace has no preset value (no default)" \
  "$(form "$form_final" "$two" | schema_of | jq -c '.properties.__namespace__ | has("default")')" false
check "form: the tenant namespace offers exactly the namespaces it was given" \
  "$(form "$form_final" "$two" | schema_of | jq -c '.properties.__namespace__.enum')" "$two"
check "form: with no tenants there is no namespace field and it is not required" \
  "$(form "$form_final" '[]' | schema_of | jq -c '[(.properties | has("__namespace__")), (.required | index("__namespace__") != null)]')" '[false,false]'
check "form: scope stays preset to the platform, severity to info" \
  "$(form "$form_final" "$two" | jq -c '[.initialValues.__scope__, .initialValues.severity]')" '["platform","info"]'
check "form: the start and the end have no preset time" \
  "$(form "$form_final" "$two" | jq -c '.initialValues | [has("startsAt"), has("endsAt")]')" '[false,false]'
check "form: every field carries a title and a description key in the catalog's area, and the keys are unique" \
  "$(form "$form_final" "$two" | schema_of | jq -c '[.properties[] | .titleKey, .descriptionKey] | [all(test("^app\\.announcements\\.form\\.[a-z-]+-(title|description)$")), (length == (unique | length))]')" '[true,true]'
check "form: the start and end formats name an example" \
  "$(form "$form_final" "$two" | schema_of | jq -c '[.properties.startsAt.description, .properties.endsAt.description] | all(test("for example [0-9]{4}-"))')" true

planted() { # <description> <sed expression applied to the filter> <check jq over the answer> <namespaces> : the check must now be false
  local broken; broken=$(printf '%s' "$form_final" | sed -e "$2")
  [ "$broken" != "$form_final" ] || { echo "FAIL planted: $1 (the planted edit changed nothing)"; fail=1; return; }
  check "planted fault is caught: $1" "$(form "$broken" "$4" | jq -c "$3" 2>/dev/null || echo false)" false
}
planted "the namespace dropped from required" 's/ + (if (\$ns | length) > 0 then \[ "__namespace__" \] else \[\] end)//' \
  '.stringSchema | fromjson | .required | index("__namespace__") != null' "$two"
planted "a preset first tenant" 's/{ type: "string", enum: \$ns }/{ type: "string", enum: $ns, default: $ns[0] }/' \
  '.stringSchema | fromjson | .properties.__namespace__ | has("default") | not' "$two"
planted "a preset start time" 's/initialValues: { severity: "info", __scope__: "platform" }/initialValues: { severity: "info", __scope__: "platform", startsAt: (now | floor | strftime("%Y-%m-%dT%H:%M:%SZ")) }/' \
  '.initialValues | has("startsAt") | not' "$two"
planted "a field without its description key" 's/, descriptionKey: ("app.announcements.form." + \$k + "-description")//' \
  '.stringSchema | fromjson | [.properties[] | has("descriptionKey")] | all' "$two"

# The translation keys of the page and both forms: every key the chart renders is in tests/translation-keys.txt, and the other way round.
# Adding text to the page without a key (or a key without a catalog entry) changes this list and fails here.
rendered_keys=$({
  # (a key the jq assembles from a prefix, "app.announcements.form." + name, shows up as the bare prefix: those end in a dot and are taken out)
  grep -oE 'app\.announcements\.[a-z0-9.-]+' "$work/rendered.yaml" | grep -v '\.$'
  # the keys the table builds in jq: one per value of severity, scope and active
  for v in info warning error; do echo "app.announcements.severity.$v"; done
  for v in platform tenant service; do echo "app.announcements.scope.$v"; done
  for v in yes no; do echo "app.announcements.active.$v"; done
  # the form fields' keys, from the schema
  form "$form_final" "$two" | schema_of | jq -r '.properties[] | .titleKey, .descriptionKey'
} | sort -u)
check "the keys the chart renders are exactly tests/translation-keys.txt" "$rendered_keys" "$(sort -u "$here/translation-keys.txt")"
check "no key ends in a dot or has an empty part" "$(printf '%s\n' "$rendered_keys" | grep -cE '\.$|\.\.|\.-')" 0
# The word "organization" (tenancy.word): the five sentences that name the owner of a namespace get their own second key (the first
# stays), the other keys do not change, and the English text of the second key says "organization" and never "tenant".
bases="app.announcements.form.namespace-description app.announcements.form.namespace-title app.announcements.form.scope-description app.announcements.form.scope-tenant app.announcements.scope.tenant"
helm template announcements "$work/chart" --namespace krateo-system --set tenancy.word=organization > "$work/rendered-org.yaml"
form_org=$(yq 'select(.kind == "RESTAction" and .metadata.name == "announcements-admin-form") | .spec.filter' "$work/rendered-org.yaml")
org_schema() { form "$1" "$two" | schema_of; }
check "organization: the scope and namespace sentences carry the second key and say organization" \
  "$(org_schema "$form_org" | jq -c '[.properties.__scope__.descriptionKey, .properties.__namespace__.titleKey, .properties.__namespace__.descriptionKey, .properties.__namespace__.title, (.properties.__scope__.description | test("Organization: shown to one organization only")), ([.properties.__scope__.description, .properties.__namespace__.title, .properties.__namespace__.description] | any(test("[Tt]enant")) | not)]')" \
  '["app.announcements.form.scope-description-organization","app.announcements.form.namespace-title-organization","app.announcements.form.namespace-description-organization","Organization namespace",true,true]'
check "organization: the default word keeps the first keys and the tenant sentences" \
  "$(form "$form_final" "$two" | schema_of | jq -c '[.properties.__scope__.descriptionKey, .properties.__namespace__.titleKey, .properties.__namespace__.title]')" \
  '["app.announcements.form.scope-description","app.announcements.form.namespace-title","Tenant namespace"]'
org_keys=$({
  grep -oE 'app\.announcements\.[a-z0-9.-]+' "$work/rendered-org.yaml" | grep -v '\.$'
  for v in info warning error; do echo "app.announcements.severity.$v"; done
  for v in platform service; do echo "app.announcements.scope.$v"; done
  echo "app.announcements.scope.tenant-organization"
  for v in yes no; do echo "app.announcements.active.$v"; done
  org_schema "$form_org" | jq -r '.properties[] | .titleKey, .descriptionKey'
} | sort -u)
want_org=$(sort -u "$here/translation-keys.txt" | while read -r k; do
  case " $bases " in *" $k "*) echo "$k-organization" ;; *) echo "$k" ;; esac
done | sort -u)
check "organization: the keys are the default keys with exactly the five sentences swapped for their second key" "$org_keys" "$want_org"
check "organization: the table and the scope choice use the second keys" \
  "$(grep -c 'scope-tenant-organization\|scope\."+\.scope+(if \.scope == "tenant" then "-organization"' "$work/rendered-org.yaml")" 2
broken_org=$(printf '%s' "$form_org" | sed -e 's/namespace-title-organization/namespace-title/')
[ "$broken_org" != "$form_org" ] || { echo "FAIL planted: the second key dropped (the planted edit changed nothing)"; fail=1; }
check "planted fault is caught: a second key dropped from the organization form" \
  "$(org_schema "$broken_org" | jq -c '.properties.__namespace__.titleKey == "app.announcements.form.namespace-title-organization"' 2>/dev/null || echo false)" false
if helm template announcements "$work/chart" --namespace krateo-system --set tenancy.word=org --skip-schema-validation > /dev/null 2> "$work/word.err"; then
  echo "FAIL an unknown tenancy.word rendered"; fail=1
else
  check "an unknown tenancy.word is refused at render, also without the schema" "$(grep -c 'tenancy.word must be' "$work/word.err")" 1
fi
check "the namespace list is selected by tenancy.label (a bare key means key=true, key=value as written)" \
  "$(helm template announcements "$work/chart" --namespace krateo-system --set tenancy.label=example.test/team | grep -c 'labelSelector=example.test%2Fteam%3Dtrue'),$(helm template announcements "$work/chart" --namespace krateo-system --set tenancy.label=app.kubernetes.io/name=team-environment | grep -c 'labelSelector=app.kubernetes.io%2Fname%3Dteam-environment$'),$(grep -c 'labelSelector=krateo.io%2Ftenant%3Dtrue$' "$work/rendered.yaml")" "1,1,1"
exit $fail
