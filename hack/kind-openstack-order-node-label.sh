#!/usr/bin/env bash
# The admission policy of chart/templates/_openstack-node-label.tpl on a real API server: what a new Openstack order carries
# afterwards. A stand-in CRD carries the blueprint's scheduling schema with its default (openstack-control-plane=enabled), which the
# API server fills in before admission runs. The cluster lives and dies inside the script.
# Usage: hack/kind-openstack-order-node-label.sh     (KIND_NODE_IMAGE overrides the node image; TEMPLATE the template file under test)
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.36.1@sha256:3489c7674813ba5d8b1a9977baea8a6e553784dab7b84759d1014dbd78f7ebd5}"
template="${TEMPLATE:-$root/chart/templates/_openstack-node-label.tpl}"
cluster="os-node-label-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"
cleanup() { kind delete cluster --name "$cluster" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" "$@"; }
die() { echo "FAIL: $1"; exit 1; }
pass() { echo "PASS: $1"; }

mkdir -p "$work/c/templates"
printf 'apiVersion: v2\nname: c\nversion: 0.0.1\n' > "$work/c/Chart.yaml"
cp "$template" "$work/c/templates/_policy.tpl"
echo '{{ include "selfservice-krateo.openstackNodeLabel" (list "kubernetes.io/os" "linux") }}' > "$work/c/templates/policy.yaml"
helm template c "$work/c" > "$work/policy.yaml"

cat > "$work/crd.yaml" <<'CRD'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: openstacks.composition.krateo.io}
spec:
  group: composition.krateo.io
  scope: Namespaced
  names: {kind: Openstack, plural: openstacks, singular: openstack}
  versions:
    - name: v0-3-82
      served: true
      storage: true
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              properties:
                note: {type: string}
                scheduling:
                  type: object
                  nullable: true
                  properties:
                    controlPlaneNodeLabel:
                      type: object
                      required: [key, value]
                      properties:
                        key: {type: string, default: openstack-control-plane}
                        value: {type: string, default: enabled}
CRD

# order <name> [spec lines] : an Openstack manifest
order() { printf 'apiVersion: composition.krateo.io/v0-3-82\nkind: Openstack\nmetadata: {name: %s, namespace: default}\n%s\n' "$1" "${2:-}"; }
label() { K get openstack "$1" -o jsonpath='{.spec.scheduling.controlPlaneNodeLabel.key}={.spec.scheduling.controlPlaneNodeLabel.value}'; }

docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
K apply -f "$work/crd.yaml" >/dev/null
K wait --for=condition=Established crd/openstacks.composition.krateo.io --timeout=60s >/dev/null

# Before the policy: what the API server alone does, so the cases below are about the policy.
order before 'spec: {scheduling: {controlPlaneNodeLabel: {}}}' | K apply -f - >/dev/null
[ "$(label before)" = "openstack-control-plane=enabled" ] || die "the stand-in CRD does not fill the blueprint default: $(label before)"
pass "without the policy an order gets the blueprint default"

K apply -f "$work/policy.yaml" >/dev/null || die "the API server refuses the policy"
served=false
for _ in $(seq 1 60); do
  order probe | K apply --dry-run=server -o jsonpath='{.spec.scheduling.controlPlaneNodeLabel.value}' -f - 2>/dev/null | grep -qx linux && { served=true; break; }
  sleep 1
done
$served || die "an order without a spec does not get the platform label within 60s"
pass "the policy is in force"

check() { # check <name> <expected> <case> [spec lines]
  order "$1" "${4:-}" | K apply -f - >/dev/null || die "$3: the order is refused"
  [ "$(label "$1")" = "$2" ] || die "$3: got $(label "$1"), want $2"
  pass "$3"
}
check no-spec kubernetes.io/os=linux "an order without a spec gets the platform label"
check no-scheduling kubernetes.io/os=linux "an order without scheduling gets the platform label" 'spec: {note: a}'
check null-scheduling kubernetes.io/os=linux "an order with null scheduling gets the platform label" 'spec: {scheduling: null}'
check empty-scheduling kubernetes.io/os=linux "an order with empty scheduling gets the platform label" 'spec: {scheduling: {}}'
check form-default kubernetes.io/os=linux "an order sending the blueprint default gets the platform label" 'spec: {note: b, scheduling: {controlPlaneNodeLabel: {key: openstack-control-plane, value: enabled}}}'
[ "$(K get openstack form-default -o jsonpath='{.spec.note}')" = b ] || die "another field of the order is lost"
pass "the order's other fields stay"
check own-key example.test/pool=yes "an order naming another label keeps it" 'spec: {scheduling: {controlPlaneNodeLabel: {key: example.test/pool, value: "yes"}}}'
check own-value openstack-control-plane=other "an order naming another value of the default key keeps it" 'spec: {scheduling: {controlPlaneNodeLabel: {value: other}}}'
order before 'spec: {note: changed, scheduling: {controlPlaneNodeLabel: {key: openstack-control-plane, value: enabled}}}' | K apply -f - >/dev/null
[ "$(K get openstack before -o jsonpath='{.spec.note}')" = changed ] || die "the update of an existing order did not happen"
[ "$(label before)" = "openstack-control-plane=enabled" ] || die "an existing order is changed by an update: $(label before)"
pass "an existing order is not changed"

# The same file applied again, by client-side and server-side apply, with the blueprint default spelled out and left out.
named='spec: {note: a, scheduling: {controlPlaneNodeLabel: {key: openstack-control-plane, value: enabled}}}'
omitted='spec: {note: a}'
for mode in client server; do
  flags=(); [ "$mode" = server ] && flags=(--server-side)
  for how in named omitted; do
    n="again-$mode-$how"; body="$named"; [ "$how" = omitted ] && body="$omitted"
    for turn in 1 2 3; do
      order "$n" "$body" | K apply ${flags[@]+"${flags[@]}"} -f - >"$work/apply.log" 2>&1 || die "$mode-side apply number $turn of a file with the label $how is refused: $(tail -3 "$work/apply.log")"
      [ "$(label "$n")" = "kubernetes.io/os=linux" ] || die "re-apply keeps the platform label: $mode-side apply number $turn, label $how, got $(label "$n")"
    done
    order "$n" "${body/note: a/note: c}" | K apply ${flags[@]+"${flags[@]}"} -f - >"$work/apply.log" 2>&1 || die "$mode-side apply of the changed file is refused: $(tail -3 "$work/apply.log")"
    [ "$(K get openstack "$n" -o jsonpath='{.spec.note}') $(label "$n")" = "c kubernetes.io/os=linux" ] || die "re-apply keeps the platform label: $mode-side apply of a changed file, label $how, got $(label "$n")"
    pass "re-apply keeps the platform label: $mode-side, label $how"
  done
done
order no-spec 'spec: {note: z}' | K replace -f - >/dev/null || die "replace is refused"
[ "$(label no-spec)" = "kubernetes.io/os=linux" ] || die "re-apply keeps the platform label: replace, got $(label no-spec)"
pass "re-apply keeps the platform label: replace"
order again-client-named 'spec: {note: a, scheduling: {controlPlaneNodeLabel: {key: example.test/pool, value: "yes"}}}' | K apply -f - >/dev/null || die "naming another label later is refused"
[ "$(label again-client-named)" = "example.test/pool=yes" ] || die "naming another label later is not obeyed: $(label again-client-named)"
pass "a later change to another label is obeyed"

# Orders that exist from before the policy keep what they have, however they are applied again.
K delete mutatingadmissionpolicybinding krateo-openstack-order-node-label >/dev/null
gone=false; for _ in $(seq 1 60); do order probe | K apply --dry-run=server -o jsonpath='{.spec}' -f - 2>/dev/null | grep -q linux || { gone=true; break; }; sleep 1; done
$gone || die "the policy stays in force after its binding is deleted"
order old-client "$named" | K apply -f - >/dev/null
order old-server "$named" | K apply --server-side -f - >/dev/null
K apply -f "$work/policy.yaml" >/dev/null
served=false; for _ in $(seq 1 60); do order probe | K apply --dry-run=server -o jsonpath='{.spec}' -f - 2>/dev/null | grep -q linux && { served=true; break; }; sleep 1; done
$served || die "the policy does not come back"
order old-client "$named" | K apply -f - >/dev/null
order old-client "${named/note: a/note: c}" | K apply -f - >/dev/null
order old-server "${named/note: a/note: c}" | K apply --server-side -f - >/dev/null
for n in old-client old-server; do
  [ "$(K get openstack "$n" -o jsonpath='{.spec.note}') $(label "$n")" = "c openstack-control-plane=enabled" ] || die "an order from before the policy is changed: $n $(label "$n")"
done
pass "orders from before the policy keep their label"
echo "RESULT: PASS"
