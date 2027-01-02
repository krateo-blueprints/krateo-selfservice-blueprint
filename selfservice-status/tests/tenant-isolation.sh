#!/usr/bin/env bash
# status.tenantIsolation: a namespace of a running customer platform that is neither on the list of platform namespaces nor a TENANT's is
# treated as a tenant by the host rules anyway (cut off from the platform) and is reported as `unknown`. A tenant is recognised by the label
# the syncer copies from its virtual namespace onto EVERY host pod of it, never by the namespace's name. The host key of that label contains the
# platform's name and is cut and hashed above 63 characters (SafeConcatName), which a RESTAction cannot do, so selfservice-krateo computes it at
# render and writes it as the annotation krateo.io/mark-label-key on the host rule <instance>-tenant-isolation-tenants, which the stage
# tenantPolicy finds in the list of the composition's NetworkPolicies. No annotation = nobody is recognised = everything off the list shows as unknown: reported as unknown, never as fine.
# The test computes the host key INDEPENDENTLY (python3 hashlib, the rule of vcluster v0.37.9 translate.go SafeConcatName), for a short and a
# 40-character platform name. Needs helm, jq, yq (mikefarah v4), python3. No cluster.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1"; echo "     want: $3"; echo "     got:  $2"; fail=1; fi; }
cp -R "$repo/selfservice-status" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"; rm -f "$work/chart/Chart.yaml.bak"
helm template selfservice-status "$work/chart" --namespace krateo-system > "$work/rendered.yaml"
stage_filter() { yq ".spec.api[] | select(.name == \"$1\") | .filter" "$work/rendered.yaml"; }
policy_filter=$(stage_filter tenantPolicy); fleet_filter=$(stage_filter childFleet); rules_filter=$(stage_filter tenantRules)
[ -n "$rules_filter" ] && [ "$rules_filter" != null ] || { echo "FAIL: no tenantRules stage rendered"; exit 1; }
[ -n "$policy_filter" ] && [ "$policy_filter" != null ] || { echo "FAIL: no tenantPolicy stage rendered"; exit 1; }
expr=$(cat "$here/tenant-isolation-expression.jq")
hostkey() { # <platform name> <label key>: vcluster v0.37.9 SafeConcatName("vcluster.loft.sh/ns-label", name, "x", sha256(key)[:10])
  python3 -I -c '
import hashlib, sys
name, key = sys.argv[1], sys.argv[2]
full = "-".join(["vcluster.loft.sh/ns-label", name, "x", hashlib.sha256(key.encode()).hexdigest()[:10]])
if len(full) > 63:
    full = (full[:52] + "-" + hashlib.sha256(full.encode()).hexdigest()[:10]).replace(".-", "-")
print(full)' "$1" "$2"
}
short=c1; long=aaaaaaaaaabbbbbbbbbbccccccccccdddddddddd   # 40 characters
check "the short name's host key is the one measured on a real platform" "$(hostkey $short krateo.io/tenant)" "vcluster.loft.sh/ns-label-c1-x-c7cb23e091"
check "the 40-character name's host key is cut and hashed to 63 characters" "$(hostkey $long krateo.io/tenant | awk '{print length($0)}')" "63"
rule() { # <name> <host key> <NotIn values json>: one NetworkPolicy as the API lists it
  jq -cn --arg n "$1" --arg k "$2" --argjson v "$3" '{metadata:{name:$n,annotations:{"krateo.io/mark-label-key":$k,"krateo.io/mark-label-value":"true"}},spec:{podSelector:{matchExpressions:[{key:"vcluster.loft.sh/namespace",operator:"Exists"},{key:"vcluster.loft.sh/namespace",operator:"NotIn",values:$v}]}}}'
}
listed() { jq -cs '{tenantPolicy:{items:.}}'; }
# the composition's other NetworkPolicies are in the same list; one of them has a NotIn list of its own and must not be read
other() { rule x-tenant-isolation "not-the-key" '["other-list"]'; }
policy() { # <host key>: the list with the host rule among the composition's other policies
  { other; rule x-tenant-isolation-tenants "$1" '["krateo-system","kube-system","kyverno"]'; } | listed
}
pod() { # <inner namespace> [<extra labels json>]
  jq -cn --arg n "$1" --argjson x "${2:-{\}}" '{metadata:({labels:({"vcluster.loft.sh/managed-by":"p","vcluster.loft.sh/namespace":$n} + $x)}),status:{phase:"Running"}}'
}
fleet() { jq -cs '{childFleet:{items:.}}'; }
run() { jq -c "$expr" <<<"$1"; }
for name in "$short" "$long"; do
  k=$(hostkey "$name" krateo.io/tenant); lab=$(jq -cn --arg k "$k" '{($k):"true"}')
  pol=$(jq -c "$policy_filter" <<<"$(policy "$k")")
  check "[$name] stage tenantPolicy: list, host key and value are read from the enforced rule" "$pol" "$(jq -cn --arg k "$k" '{on:true,read:true,notes:{},labelKey:$k,labelValue:"true",list:["krateo-system","kube-system","kyverno"]}')"
  # pods: alice (a cleaned user name, NOT tenant-*) has two pods that both carry the copied label; krateo-system none;
  # unlisted-x has two pods, and ONE of them sets the very key itself; solo has one pod that sets it itself
  nsl=$( { pod alice "$lab"; pod alice "$lab"; pod krateo-system; pod unlisted-x "$lab"; pod unlisted-x; pod tenant-extra; } | fleet | jq -c "$fleet_filter | .nsLabels")
  check "[$name] childFleet.nsLabels: only what ALL pods of a namespace carry; a pod setting the key itself does not make its namespace a tenant" "$nsl" "$(jq -cn --arg k "$k" '{alice:{($k):"true"}}')"
  inner=$( { pod alice "$lab"; pod krateo-system; pod unlisted-x; pod tenant-extra; } | fleet | jq -c "$fleet_filter | .innerNamespaces")
  check "[$name] childFleet.innerNamespaces" "$inner" '["alice","krateo-system","tenant-extra","unlisted-x"]'
  mk() { jq -cn --argjson p "$pol" --argjson nl "$nsl" --argjson ns "$1" '{api:{vcluster:{name:"c1"},tenantPolicy:$p,childFleet:{innerNamespaces:$ns,nsLabels:$nl}}}'; }
  check "[$name] ok: platform namespaces and a namespace that carries the tenant label on all its pods (no tenant- prefix needed)" "$(run "$(mk '["krateo-system","kyverno","alice"]')" | jq -c '[.ok,.unknown]')" '[true,[]]'
  check "[$name] negative control: a forgotten namespace is named, ok is false" "$(run "$(mk '["krateo-system","alice","unlisted-x"]')" | jq -c '[.ok,.unknown]')" '[false,["unlisted-x"]]'
  check "[$name] a forgotten namespace stays unknown although ONE of its pods sets the key itself" "$(run "$(mk '["unlisted-x"]')" | jq -c '.unknown')" '["unlisted-x"]'
  check "[$name] the name tenant-* is not trusted: tenant-extra without the label is unknown" "$(run "$(mk '["tenant-extra","alice"]')" | jq -c '.unknown')" '["tenant-extra"]'
  check "[$name] closed is always empty and never changes ok" "$(run "$(mk '["unlisted-x"]')" | jq -c '[.ok,.closed]')" '[false,[]]'
  noann=$(jq -c "$policy_filter" <<<"$(policy "" | jq -c 'del(.tenantPolicy.items[1].metadata.annotations)')")
  check "[$name] stage tenantPolicy without the annotation: empty key" "$(jq -c '[.on,.labelKey]' <<<"$noann")" '[true,""]'
  check "[$name] no annotation = nobody recognised: alice shows as unknown too (reported as unknown, never as fine)" \
    "$(run "$(jq -cn --argjson p "$noann" --argjson nl "$nsl" '{api:{vcluster:{name:"c1"},tenantPolicy:$p,childFleet:{innerNamespaces:["krateo-system","alice"],nsLabels:$nl}}}')" | jq -c '.unknown')" '["alice"]'
  rules=$(jq -c "$rules_filter" <<<'{"tenantRules":{"items":[{"spec":{"podSelector":{"matchLabels":{"vcluster.loft.sh/namespace":"alice","vcluster.loft.sh/managed-by":"p"}}}},{"spec":{"podSelector":{"matchLabels":{"vcluster.loft.sh/namespace":"bob"}}}}]}}')
  check "[$name] stage tenantRules: the namespaces the per-tenant rules cover" "$rules" '{"covered":["alice","bob"]}'
  mk2() { jq -cn --argjson p "$pol" --argjson nl "$nsl" --argjson ns "$1" --argjson c "$2" '{api:{vcluster:{name:"c1"},tenantPolicy:$p,tenantRules:$c,childFleet:{innerNamespaces:$ns,nsLabels:$nl}}}'; }
  check "[$name] a tenant with its rule is ok" "$(run "$(mk2 '["krateo-system","alice"]' '{"covered":["alice"]}')" | jq -c '[.ok,.unknown,.missingRule]')" '[true,[],[]]'
  check "[$name] negative control: a tenant without its rule is named, ok is false, the message says so" "$(run "$(mk2 '["krateo-system","alice"]' '{"covered":[]}')" | jq -c '[.ok,.unknown,.missingRule,(.message | contains("own namespace is missing"))]')" '[false,[],["alice"],true]'
  check "[$name] the rule stage failed (null): nothing is said about missing rules" "$(run "$(mk2 '["alice"]' 'null')" | jq -c '[.ok,.missingRule]')" '[true,[]]'
  check "[$name] an unknown namespace and a missing rule are both named" "$(run "$(mk2 '["alice","unlisted-x"]' '{"covered":[]}')" | jq -c '[.ok,.unknown,.missingRule]')" '[false,["unlisted-x"],["alice"]]'
done
off='{"on":false,"read":true,"list":["krateo-system","kube-system","kyverno","cert-manager","krateo-incident-checks","krateo-incident-records"],"labelKey":"","labelValue":""}'
check "stage tenantPolicy: an empty list (no rule: tenancy off) -> tenancy off" "$(jq -c "$policy_filter" <<<'{"tenantPolicy":{"items":[]}}')" "$off"
check "stage tenantPolicy: only the composition's other policies -> tenancy off" "$(jq -c "$policy_filter" <<<"$(other | listed)")" "$off"
check "stage tenantPolicy: a read that failed leaves the stage empty -> as before" "$(jq -c "$policy_filter" <<<'{}')" "${off/true/false}"
two=$( { rule a-tenant-isolation-tenants k1 '["krateo-system","kube-system","only-a"]'; rule b-tenant-isolation-tenants k2 '["kube-system","krateo-system","only-b"]'; } | listed)
check "stage tenantPolicy, two rules: only what both call the platform's, and no label they disagree on" "$(jq -c "$policy_filter" <<<"$two")" '{"on":true,"read":true,"notes":{},"labelKey":"","labelValue":"true","list":["krateo-system","kube-system"]}'
check "tenancy off (no host rule): nothing is published" "$(run '{"api":{"tenantPolicy":{"on":false,"list":[]},"childFleet":{"innerNamespaces":["unlisted-x"]}}}')" ''
check "the tenantPolicy stage failed (null): nothing is published" "$(run '{"api":{"tenantPolicy":null,"childFleet":{"innerNamespaces":["unlisted-x"]}}}')" ''
check "the fleet is unreadable: nothing is published" "$(run '{"api":{"tenantPolicy":{"on":true,"list":["krateo-system"]},"childFleet":null}}')" ''

# status.tenantSeparation: off, on or kept, read from the same stage; the annotations are the ones selfservice-krateo writes on the rule (its unit tests hold their names)
sep=$(cat "$here/tenant-separation-expression.jq")
sepof() { # <annotations json>: the status for a rule with these annotations
  local p; p=$(rule c1-tenant-isolation-tenants k '["krateo-system"]' | jq -c --argjson a "$1" '.metadata.annotations += $a' | listed | jq -c "$policy_filter")
  jq -cn --argjson p "$p" '{api:{tenantPolicy:$p}}' | jq -c "$sep"; }
E=owner.up/0b0d7a52-3f1e-4c1c-9c55-6f7a8b9c0d1e
kept='{"krateo.io/separation":"kept","krateo.io/separation-end-entry":"'$E'"}'
check "separation: no rule -> off, without words" "$(jq -cn --argjson p "$off" '{api:{tenantPolicy:$p}}' | jq -c "$sep")" '{"state":"off","endEntry":"","wouldBeTenants":[],"message":""}'
check "separation: off -> the namespaces that aren't the platform's own are named" "$(jq -cn --argjson p "$off" '{api:{tenantPolicy:$p,childFleet:{innerNamespaces:["krateo-system","kyverno","shop","books"]}}}' | jq -c "$sep" | jq -c .wouldBeTenants)" '["shop","books"]'
check "separation: on -> none is named here (status.tenantIsolation does it)" "$(jq -cn '{api:{tenantPolicy:{on:true,read:true,notes:{},list:["krateo-system"]},childFleet:{innerNamespaces:["shop"]}}}' | jq -c "$sep" | jq -c .wouldBeTenants)" '[]'
check "separation: a read that failed -> nothing is published" "$(jq -cn --argjson p "${off/true/false}" '{api:{tenantPolicy:$p}}' | jq -c "$sep")" ''
check "separation: the rule without notes -> on, without words" "$(sepof '{}')" '{"state":"on","endEntry":"","wouldBeTenants":[],"message":""}'
check "separation: kept -> says it is still on and gives the entry that ends it" "$(sepof "$kept" | jq -c --arg e "$E" '[.state,.endEntry==$e,(.message|contains("still on")),(.message|endswith("child-tenancy-ended: "+$e))]')" '["kept",true,true,true]'
check "separation: kept with an entry that isn't used -> named, with the reason" "$(sepof "$(jq -c '. + {"krateo.io/separation-ignored-entries":"owner.up/old"}' <<<"$kept")" | jq -c '[(.message|contains("The entry owner.up/old of child-tenancy-ended is not used: it isn\u0027t the entry for this separation"))]')" '[true]'
check "separation: on with an entry that isn't used -> the key wins and says so" "$(sepof '{"krateo.io/separation-ignored-entries":"owner.up/old"}' | jq -c '[.state,(.message|contains("names this platform"))]')" '["on",true]'
named='{"krateo.io/separation":"kept","krateo.io/separation-key":"set","krateo.io/separation-internet":"off","krateo.io/separation-ignored-entries":"'$E'"}'
check "separation: the key names the platform but the switch isn't complete -> says so, never that the key is gone; no entry ends it" "$(sepof "$named" | jq -c '[.state,.endEntry,(.message|contains("names this platform, but its tenant isolation isn\u0027t complete")),(.message|contains("any more")),(.message|contains("no internet access")),(.message|endswith("the platform key child-tenancy-tenants names this platform"))]')" '["kept","",true,false,true,true]'
check "separation: the key names the platform but the parent sign-in is off -> that is said" "$(sepof "$(jq -c 'del(.["krateo.io/separation-internet"])' <<<"$named")" | jq -c '.message|contains("the parent sign-in is off") and (contains("internet")|not)')" 'true'
check "separation: kept with complete isolation -> nothing about the internet" "$(sepof "$kept" | jq -c '.message|contains("internet")')" 'false'
check "separation: entries that can't be read are counted, not shown" "$(sepof "$(jq -c '. + {"krateo.io/separation-unreadable-entries":"2"}' <<<"$kept")" | jq -c '[(.message|contains("not used: 2."))]')" '[true]'
check "separation: a namespace that isn't used is named, one that can't be read is counted" "$(sepof '{"krateo.io/separation-ignored-namespaces":"owner.up/team-x","krateo.io/separation-unreadable-namespaces":"1"}' | jq -c '[.state,(.message|contains("Not used in child-tenancy-own-namespaces: owner.up/team-x.") and contains("are not used: 1."))]')" '["on",true]'
check "separation: a setting without effect is named" "$(sepof "$(jq -c '. + {"krateo.io/separation-setting-off":"x.y.enabled"}' <<<"$kept")" | jq -c '[(.message|contains("The setting x.y.enabled has no effect"))]')" '[true]'

# The objects the stage tenantRules reads are the ones Kyverno generated, selected by a label SELECTOR on the server. The fixture holds two REAL generated objects
# (Kyverno 1.19.2: it writes app.kubernetes.io/managed-by=kyverno itself and generate.kyverno.io/policy-name=<policy>) and a planted one that carries only the label of the
# template, as it was before. The selector is taken from the rendered stage and applied to the fixture, so it cannot drift from the stage.
rules_path=$(yq '.spec.api[] | select(.name == "tenantRules") | .path' "$work/rendered.yaml")
policy_path=$(yq '.spec.api[] | select(.name == "tenantPolicy") | .path' "$work/rendered.yaml")
case "$policy_path" in *'/networkpolicies?labelSelector=krateo.io%2Fcomposition-id%3D" + (.compositionId'*) r=list ;; *) r=$policy_path ;; esac
check "stage tenantPolicy reads a list by the composition id, never one object by name" "$r" list
selector=$(python3 -I -c 'import sys,urllib.parse as u; print(u.unquote(sys.argv[1].split("labelSelector=")[1].rstrip("\" }'"'"'")))' "$rules_path")
selected() { # <key=value>: the namespaces of the fixture objects that carry that label
  jq -c --arg s "$1" '($s | split("=")) as $kv | {tenantRules:{items:[.items[] | select(.metadata.labels[$kv[0]] == $kv[1])]}}' "$here/fixtures/tenant-rules-generated-by-kyverno.json" | jq -c "$rules_filter"
}
check "the selector of the stage tenantRules is the policy-name label Kyverno writes" "$selector" "generate.kyverno.io/policy-name=krateo-tenant-network-isolation"
check "stage tenantRules on REAL generated objects: both namespaces are covered, the planted object with only the old label is not" "$(selected "$selector")" '{"covered":["app-of-alice","tenant-alice"]}'
check "negative control: the old selector (managed-by=krateo-tenant-network-isolation) finds none of the real objects, only the planted one" "$(selected "app.kubernetes.io/managed-by=krateo-tenant-network-isolation")" '{"covered":["planted"]}'
check "the real objects carry managed-by=kyverno, not the template's label" "$(jq -c '[.items[0:2][].metadata.labels["app.kubernetes.io/managed-by"]] | unique' "$here/fixtures/tenant-rules-generated-by-kyverno.json")" '["kyverno"]'
exit $fail
