#!/usr/bin/env bash
# Live proof of the composition-tolerations admission policies of the tenant-placement chart
# (tenant-placement/templates/composition-tolerations.yaml) on a throw-away single-node kind cluster. Run by
# .github/workflows/composition-tolerations-kind.yaml. The cluster's life is inside this script (create, test, delete by exact name, trap).
#
# What is real: the Kubernetes 1.36 apiserver evaluating the MutatingAdmissionPolicy and the ValidatingAdmissionPolicy exactly as the
# chart renders them (helm install of tenant-placement, unmodified), against a stand-in CRD for the Openstack composition kind
# (composition.krateo.io, Kind Openstack, two served versions) shaped like the one core-provider generates from the blueprint's
# values.schema.json: spec.tolerations typed, spec.componentValues one preserve-unknown object per component.
# Not real: the OpenStack operator and a child DaemonSet. Whether the child's neutron-agent and openvswitch DaemonSets then reach
# DESIRED > 0 is the point-of-use check of the blueprint owner's networking rerun, and needs the OpenStack stack, which this job does not run.
#
# Every assertion prints PASS or FAIL; the script fails on the first FAIL and, at the end, if fewer than the expected number of
# assertions ran (no pass-on-absence).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.36.4@sha256:099e049362a1526b2db71494e1947aae99bd16290d7c895f2b7ea312e3cbfaed}"
EXPECTED_MIN_ASSERTIONS=25
cluster="comp-tol-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
tns=tenant-trusted     # designated in tenant-trust
ons=tenant-other       # a trusted-looking tenant that is NOT designated
npass=0
cleanup() { kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
pass() { npass=$((npass+1)); echo "PASS: $1"; }
die() { echo "FAIL: $1"; exit 1; }

docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 180s

crd_version() { # <name> <storage>
  cat <<YAML
    - name: $1
      served: true
      storage: $2
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              properties:
                profile: {type: string}
                tolerations:
                  type: array
                  nullable: true
                  items:
                    type: object
                    properties:
                      key: {type: string}
                      operator: {type: string, enum: [Exists, Equal]}
                      value: {type: string}
                      effect: {type: string}
                      tolerationSeconds: {type: integer}
                componentValues:
                  type: object
                  properties:
                    nova: {type: object, x-kubernetes-preserve-unknown-fields: true}
                    neutron: {type: object, x-kubernetes-preserve-unknown-fields: true}
YAML
}
{
  cat <<'YAML'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: openstacks.composition.krateo.io}
spec:
  group: composition.krateo.io
  names: {kind: Openstack, listKind: OpenstackList, plural: openstacks, singular: openstack}
  scope: Namespaced
  versions:
YAML
  crd_version v0-3-76 true
  crd_version v0-3-77 false
} | K apply -f - >/dev/null
K wait --for=condition=Established crd/openstacks.composition.krateo.io --timeout=60s >/dev/null
K create namespace krateo-system >/dev/null
K create namespace "$tns" >/dev/null; K create namespace "$ons" >/dev/null
K -n krateo-system create configmap tenant-trust --from-literal="$tns=" >/dev/null
cp -R "$root/tenant-placement" "$work/tenant-placement"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/tenant-placement/Chart.yaml"
H install tenant-placement "$work/tenant-placement" -n krateo-system >/dev/null || die "tenant-placement did not install"

POOL='{"key":"krateo.io/trusted-tenant","operator":"Equal","value":"'$tns'","effect":"NoSchedule"}'
# obj <apiVersion> <name> <namespace> <spec-json|-> : an Openstack object ("-" = no spec at all)
obj() {
  if [ "$4" = "-" ]; then echo '{"apiVersion":"composition.krateo.io/'"$1"'","kind":"Openstack","metadata":{"name":"'"$2"'","namespace":"'"$3"'"}}'
  else echo '{"apiVersion":"composition.krateo.io/'"$1"'","kind":"Openstack","metadata":{"name":"'"$2"'","namespace":"'"$3"'"},"spec":'"$4"'}'; fi
}
# stored <ns> <name> -> the stored spec.tolerations as compact JSON (read back from the apiserver)
stored() { K -n "$1" get openstacks.v0-3-76.composition.krateo.io "$2" -o json | python3 -I -c 'import json,sys; print(json.dumps(json.load(sys.stdin).get("spec",{}).get("tolerations","<absent>"),sort_keys=True,separators=(",",":")))'; }
# J <json> -> the same JSON, canonical (sorted keys, compact), the form stored() prints
J() { python3 -I -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1]),sort_keys=True,separators=(",",":")))' "$1"; }
# count <json-list> <pool-json> -> how many entries equal key/operator/value/effect of the pool toleration
count() { python3 -I -c 'import json,sys
l=json.loads(sys.argv[1]); p=json.loads(sys.argv[2])
print(sum(1 for t in l if all(t.get(k)==p[k] for k in ("key","operator","value","effect"))))' "$1" "$2"; }
# create <apiVersion> <ns> <name> <spec> -> prints "created" or "refused: <message>"
create() {
  local out
  if out="$(obj "$1" "$3" "$2" "$4" | K create -f - 2>&1)"; then echo created; else echo "refused: $out"; fi
}
# wait until the policies are live: an object in the designated namespace comes back with the toleration
live=""
for i in $(seq 1 60); do
  K -n "$tns" delete openstacks.v0-3-76.composition.krateo.io probe --ignore-not-found >/dev/null 2>&1
  if [ "$(create v0-3-76 "$tns" probe '{"profile":"identity"}')" = created ] && [ "$(count "$(stored "$tns" probe)" "$POOL")" = 1 ]; then live=1; break; fi
  sleep 2
done
[ -n "$live" ] || die "the composition-tolerations policies never mutated an Openstack in $tns"
pass "the composition-tolerations policies are live"

echo "MUTATE"
r="$(create v0-3-76 "$tns" m-absent '{"profile":"identity"}')"; [ "$r" = created ] || die "absent: $r"
s="$(stored "$tns" m-absent)"; echo "stored: $s"
[ "$s" = "$(J "[$POOL]")" ] || die "absent: spec.tolerations is not exactly the pool toleration: $s"
pass "no tolerations: the stored object carries the pool toleration exactly once"

r="$(create v0-3-76 "$tns" m-nospec -)"; [ "$r" = created ] || die "no spec: $r"
s="$(stored "$tns" m-nospec)"; echo "stored: $s"
[ "$s" = "$(J "[$POOL]")" ] || die "no spec: $s"
pass "no spec at all: the stored object gets spec.tolerations with the pool toleration once"

r="$(create v0-3-76 "$tns" m-null '{"tolerations":null}')"; [ "$r" = created ] || die "null list: $r"
s="$(stored "$tns" m-null)"; echo "stored: $s"
[ "$s" = "$(J "[$POOL]")" ] || die "null list: $s"
pass "tolerations: null: replaced by the pool toleration once"

r="$(create v0-3-76 "$tns" m-present '{"tolerations":['"$POOL"']}')"; [ "$r" = created ] || die "present: $r"
s="$(stored "$tns" m-present)"; echo "stored: $s"
[ "$s" = "$(J "[$POOL]")" ] || die "present once: $s"
pass "pool toleration already present once: nothing added"

EXTRA='{"key":"dedicated","operator":"Equal","value":"gpu","effect":"NoSchedule"}'
r="$(create v0-3-76 "$tns" m-extra '{"tolerations":['"$EXTRA"']}')"; [ "$r" = created ] || die "extra: $r"
s="$(stored "$tns" m-extra)"; echo "stored: $s"
[ "$(count "$s" "$POOL")" = 1 ] && [ "$(count "$s" "$EXTRA")" = 1 ] && [ "$(python3 -I -c 'import json,sys; print(len(json.loads(sys.argv[1])))' "$s")" = 2 ] || die "extra: $s"
pass "a tenant's own toleration is kept and the pool toleration is added once"

SECS='{"key":"krateo.io/trusted-tenant","operator":"Equal","value":"'$tns'","effect":"NoSchedule","tolerationSeconds":60}'
r="$(create v0-3-76 "$tns" m-secs '{"tolerations":['"$SECS"']}')"; [ "$r" = created ] || die "seconds: $r"
s="$(stored "$tns" m-secs)"; echo "stored: $s"
[ "$s" = "$(J "[$SECS]")" ] || die "tolerationSeconds: $s"
pass "pool toleration with a tolerationSeconds: kept as the tenant wrote it, no duplicate"

NOEX='{"key":"krateo.io/trusted-tenant","operator":"Equal","value":"'$tns'","effect":"NoExecute","tolerationSeconds":60}'
r="$(create v0-3-76 "$tns" m-noexec '{"tolerations":['"$NOEX"']}')"; [ "$r" = created ] || die "noexecute: $r"
s="$(stored "$tns" m-noexec)"; echo "stored: $s"
[ "$(count "$s" "$POOL")" = 1 ] && [ "$(count "$s" "$NOEX")" = 1 ] || die "NoExecute variant: $s"
pass "same key and value with another effect is a different toleration: kept, and the NoSchedule one is added once"

r="$(create v0-3-77 "$tns" m-v77 '{"profile":"identity"}')"; [ "$r" = created ] || die "other version: $r"
s="$(stored "$tns" m-v77)"; echo "stored: $s"
[ "$s" = "$(J "[$POOL]")" ] || die "other version: $s"
pass "another served version of the kind (v0-3-77) is mutated the same way"

K -n "$tns" patch openstacks.v0-3-76.composition.krateo.io m-extra --type merge -p '{"spec":{"tolerations":[]}}' >/dev/null || die "update to an empty list"
s="$(stored "$tns" m-extra)"; echo "stored after update to []: $s"
[ "$s" = "$(J "[$POOL]")" ] || die "update: $s"
pass "UPDATE that empties the list: the pool toleration is back, once"
K -n "$tns" patch openstacks.v0-3-76.composition.krateo.io m-extra --type merge -p '{"spec":{"profile":"full"}}' >/dev/null
[ "$(stored "$tns" m-extra)" = "$(J "[$POOL]")" ] || die "a second update duplicated the toleration"
pass "a further UPDATE is idempotent"

r="$(create v0-3-76 "$ons" u-absent '{"profile":"identity"}')"; [ "$r" = created ] || die "undesignated: $r"
[ "$(stored "$ons" u-absent)" = '"<absent>"' ] || die "undesignated: $(stored "$ons" u-absent)"
pass "a namespace that is not in tenant-trust is left alone (no toleration added)"

echo "COMPONENT VALUES"
NOVA='{"componentValues":{"nova":{"tolerations":['"$POOL"']}}}'
r="$(create v0-3-76 "$tns" c-ok "$NOVA")"; [ "$r" = created ] || die "componentValues with the pool toleration: $r"
[ "$(K -n "$tns" get openstacks.v0-3-76.composition.krateo.io c-ok -o json | python3 -I -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["spec"]["componentValues"]["nova"]["tolerations"],sort_keys=True,separators=(",",":")))')" = "$(J "[$POOL]")" ] || die "componentValues entry was changed"
pass "componentValues.nova.tolerations carrying the pool toleration is admitted and left as written"

echo "REFUSE"
refuse() { # <label> <ns> <name> <spec> <message fragment>
  local r; r="$(create v0-3-76 "$2" "$3" "$4")"
  case "$r" in "refused: "*) ;; *) die "$1: expected a refusal, got [$r]";; esac
  case "$r" in *"$5"*) ;; *) die "$1: refused, but not with [$5]: $r";; esac
  pass "$1: REFUSED: $(echo "$r" | head -1 | cut -c1-330)"
}
refuse "operator Exists with no key in spec.tolerations" "$tns" r1 '{"tolerations":[{"operator":"Exists"}]}' "operator Exists and no key"
refuse "operator Exists with an empty key in spec.tolerations" "$tns" r1b '{"tolerations":[{"key":"","operator":"Exists"}]}' "operator Exists and no key"
refuse "another tenant's pool in spec.tolerations" "$tns" r2 '{"tolerations":[{"key":"krateo.io/trusted-tenant","operator":"Equal","value":"tenant-else","effect":"NoSchedule"}]}' "whose value is not $tns"
refuse "krateo.io/trusted-tenant with operator Exists (every pool) in spec.tolerations" "$tns" r2b '{"tolerations":[{"key":"krateo.io/trusted-tenant","operator":"Exists"}]}' "whose value is not $tns"
refuse "componentValues.nova.tolerations without the pool toleration" "$tns" r3 '{"componentValues":{"nova":{"tolerations":[{"key":"dedicated","operator":"Equal","value":"gpu","effect":"NoSchedule"}]}}}' "missing in components: nova"
refuse "componentValues.neutron.tolerations empty" "$tns" r3b '{"componentValues":{"neutron":{"tolerations":[]}}}' "missing in components: neutron"
refuse "componentValues.nova.tolerations with operator Exists and no key" "$tns" r4 '{"componentValues":{"nova":{"tolerations":['"$POOL"',{"operator":"Exists"}]}}}' "offending components: nova"
refuse "componentValues.neutron.tolerations with another tenant's pool" "$tns" r5 '{"componentValues":{"neutron":{"tolerations":['"$POOL"',{"key":"krateo.io/trusted-tenant","operator":"Equal","value":"tenant-else","effect":"NoSchedule"}]}}}' "offending components: neutron"
K -n "$tns" patch openstacks.v0-3-76.composition.krateo.io m-present --type merge -p '{"spec":{"tolerations":[{"operator":"Exists"}]}}' >/dev/null 2>"$work/upd.err" && die "an UPDATE adding a blanket toleration was admitted"
grep -q "operator Exists and no key" "$work/upd.err" || die "update refused, but not by the policy: $(cat "$work/upd.err")"
pass "an UPDATE that sets a blanket toleration is REFUSED: $(head -1 "$work/upd.err" | cut -c1-330)"

echo "SCOPE"
r="$(create v0-3-76 "$ons" s-other '{"tolerations":[{"operator":"Exists"}]}')"
[ "$r" = created ] || die "undesignated namespace: the policies must not decide there: $r"
pass "the same blanket toleration in a namespace that is not designated is not decided by these policies"

echo "PLANTED CONTROL: without the bindings the refused cases are admitted"
K delete mutatingadmissionpolicybinding krateo-trusted-tenant-composition-tolerations >/dev/null
K delete validatingadmissionpolicybinding krateo-trusted-tenant-composition-tolerations-guard >/dev/null
ok=""
for i in $(seq 1 40); do
  K -n "$tns" delete openstacks.v0-3-76.composition.krateo.io ctl --ignore-not-found >/dev/null 2>&1
  if [ "$(create v0-3-76 "$tns" ctl '{"tolerations":[{"operator":"Exists"}]}')" = created ]; then ok=1; break; fi
  sleep 2
done
[ -n "$ok" ] || die "control: with the bindings removed the blanket toleration is still refused (the test would not see the policy)"
pass "control: with both bindings removed the blanket toleration IS admitted, so the refusals above are the policy's"
[ "$(stored "$tns" ctl)" = '[{"operator":"Exists"}]' ] || die "control: unexpected stored value $(stored "$tns" ctl)"
pass "control: and the object is stored without the pool toleration (no mutation either)"

echo "assertions run: $npass"
[ "$npass" -ge "$EXPECTED_MIN_ASSERTIONS" ] || { echo "FAIL: only $npass assertions ran, expected at least $EXPECTED_MIN_ASSERTIONS"; exit 1; }
echo "ALL $npass ASSERTIONS PASSED"
