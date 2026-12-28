#!/usr/bin/env bash
# PROOF (test only, nothing here ships): can a Kyverno GeneratingPolicy build a ValidatingAdmissionPolicy plus its binding from JSON held in
# a ConfigMap, keep it up to date in place, and leave it alone when the ConfigMap is deleted?
#
# Run by .github/workflows/gated-generation-proof.yaml on a throw-away kind cluster with the real Kyverno the platform runs
# (chart 3.9.2 = v1.19.2). The cluster lives and dies inside this script (created by exact name, deleted by a trap). No Secret is read.
#
# The trigger is a ConfigMap `blueprint-record-<name>` whose key `approved.gate` holds JSON:
#   {"capability":"<id>","acr":"gold","label":"Deleting a widget","match":{"group":"...","resource":"...","verbs":["delete"]}}
# The policy under test generates, cluster-scoped, `krateo-gated-<name>-<capability>` (policy and binding, Deny).
#
# Asserted, on a real API server:
#   1. create: the policy and binding exist, with the rule, the level's group and the byte-exact denial text;
#   2. it denies as a policy: a person without the level's group is refused with that text, with the group is admitted;
#      a service account and the system: identities are exempt (the exemption is written the other way round: exempt what is provably
#      a machine, gate everyone else); a cluster administrator by certificate (group system:masters) keeps a way in;
#   3. change in place: the record changes (label, level) -> the SAME object (same uid) carries the new rule;
#   4. the record is deleted -> the policy STAYS (nothing is lifted silently);
#   5. negative controls: a record with no gate generates nothing; a record with an unknown level generates nothing (fail closed);
#      a planted copy of the policy with synchronize ON does lose the policy when its record is deleted (so step 4 can see a removal).
# Needs kind, kubectl, helm, docker, python3 on PATH. Env: KIND_NODE_IMAGE.
set -euo pipefail
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
kyverno_chart=3.9.2
cluster="gated-generation-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
cleanup() { kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
pass=0
ok() { pass=$((pass + 1)); echo "PASS: $1"; }
die() { echo "FAIL: $1"; K -n kyverno logs deploy/kyverno-background-controller --tail=80 2>/dev/null || true
        K get generatingpolicy -o yaml 2>/dev/null | head -80 || true
        K get validatingadmissionpolicy,validatingadmissionpolicybinding 2>/dev/null || true; exit 1; }
wait_for() { local t=$1; shift; local i; for i in $(seq 1 "$t"); do if eval "$*" >/dev/null 2>&1; then return 0; fi; sleep 2; done; die "timed out: $*"; }
gone_for() { # the object must stay for N seconds
  local t=$1; shift; local i; for i in $(seq 1 "$t"); do eval "$*" >/dev/null 2>&1 || return 1; sleep 2; done; return 0; }

NS=records
GROUP=gate.proof.example.test
LEVEL_GOLD=krateo:loa:2
LEVEL_SILVER=krateo:loa:1
MSG_PREFIX="krateo:step-up-required acr="

docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
H install kyverno kyverno --repo https://kyverno.github.io/kyverno --version "$kyverno_chart" -n kyverno --create-namespace --wait --timeout 6m \
  --set cleanupController.enabled=false --set admissionController.replicas=1
ok "Kyverno chart $kyverno_chart installed"

# What the background controller needs to write the generated objects (no delete verb: the proof must not depend on Kyverno deleting).
K apply -f - >/dev/null <<'YAML'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: gated-generation:kyverno-background
  labels:
    rbac.kyverno.io/aggregate-to-background-controller: "true"
rules:
  - apiGroups: [admissionregistration.k8s.io]
    resources: [validatingadmissionpolicies, validatingadmissionpolicybindings]
    verbs: [get, list, watch, create, update, patch]
  - apiGroups: [""]
    resources: [configmaps]
    verbs: [get, list, watch]
YAML
K create namespace "$NS" >/dev/null

# A resource to gate, and the RBAC the test callers need (RBAC runs before admission, so without it every caller is refused by RBAC).
K apply -f - >/dev/null <<YAML
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: widgets.$GROUP}
spec:
  group: $GROUP
  scope: Namespaced
  names: {kind: Widget, plural: widgets, singular: widget}
  versions:
    - name: v1
      served: true
      storage: true
      schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: widget-deleter}
rules:
  - {apiGroups: [$GROUP], resources: [widgets], verbs: [get, list, delete]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: widget-deleter}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: widget-deleter}
subjects:
  - {apiGroup: rbac.authorization.k8s.io, kind: Group, name: people}
  - {kind: ServiceAccount, name: controller, namespace: default}
YAML
K wait --for=condition=Established crd/widgets.$GROUP --timeout=60s >/dev/null
K -n default create serviceaccount controller >/dev/null 2>&1 || true

# The policy under test. `sync` is the planted control: the same policy with synchronize ON, generating under another prefix.
policy() { # name, prefix, synchronize (true|false), record-name-prefix
  cat <<YAML
apiVersion: policies.kyverno.io/v1
kind: GeneratingPolicy
metadata:
  name: $1
spec:
  useServerSideApply: true
  evaluation:
    generateExisting: {enabled: true}
    synchronize: {enabled: $3}
    orphanDownstreamOnPolicyDelete: {enabled: true}
  matchConstraints:
    resourceRules:
      - {apiGroups: [""], apiVersions: [v1], operations: [CREATE, UPDATE], resources: [configmaps]}
    namespaceSelector:
      matchLabels: {kubernetes.io/metadata.name: $NS}
  matchConditions:
    - name: is-a-record
      expression: object.metadata.name.startsWith("$4")
    - name: has-a-gate
      expression: >-
        object.?data[?"approved.gate"].orValue("") != ""
  variables:
    - name: gate
      expression: json.unmarshal(object.data["approved.gate"])
    # The platform's level map (the real one is one place of the platform; a level not in it fails the evaluation: nothing is generated).
    - name: levels
      expression: '{"gold": "$LEVEL_GOLD", "silver": "$LEVEL_SILVER"}'
    - name: level
      expression: variables.levels[string(variables.gate.acr)]
    - name: name
      expression: >-
        "$2-" + object.metadata.name.replace("$4", "") + "-" + string(variables.gate.capability)
    - name: ops
      expression: >-
        variables.gate.match.verbs.map(v, v == "create" ? "CREATE" : (v == "connect" ? "CONNECT" : ((v == "delete" || v == "deletecollection") ? "DELETE" : "UPDATE")))
    - name: objects
      expression: >-
        [
          {
            "apiVersion": dyn("admissionregistration.k8s.io/v1"),
            "kind": dyn("ValidatingAdmissionPolicy"),
            "metadata": dyn({"name": dyn(variables.name), "labels": dyn({"app.kubernetes.io/managed-by": "gated-generation-proof"})}),
            "spec": dyn({
              "failurePolicy": dyn("Fail"),
              "matchConstraints": dyn({"resourceRules": dyn([dyn({
                "apiGroups": dyn([string(variables.gate.match.group)]),
                "apiVersions": dyn(["*"]),
                "operations": dyn(variables.ops),
                "resources": dyn([string(variables.gate.match.resource)])})])}),
              "matchConditions": dyn([dyn({
                "name": dyn("not-a-machine"),
                "expression": dyn("!(request.userInfo.username.startsWith('system:') || (has(request.userInfo.groups) && request.userInfo.groups.exists(g, g == 'system:masters')))")})]),
              "validations": dyn([dyn({
                "expression": dyn("has(request.userInfo.groups) && request.userInfo.groups.exists(g, g == '" + variables.level + "')"),
                "message": dyn("$MSG_PREFIX" + string(variables.gate.acr) + " capability=" + string(variables.gate.capability) + "; " + string(variables.gate.label)),
                "reason": dyn("Forbidden")})])})
          },
          {
            "apiVersion": dyn("admissionregistration.k8s.io/v1"),
            "kind": dyn("ValidatingAdmissionPolicyBinding"),
            "metadata": dyn({"name": dyn(variables.name)}),
            "spec": dyn({"policyName": dyn(variables.name), "validationActions": dyn(["Deny"])})
          }
        ]
  generate:
    - expression: 'generator.Apply("", variables.objects)'
YAML
}
policy proof-gate krateo-gated false "blueprint-record-" | K apply -f - >/dev/null || die "cannot apply the GeneratingPolicy"
wait_for 60 "[ \"\$(K get generatingpolicy proof-gate -o jsonpath='{.status.conditionStatus.ready}')\" = true ]"
ok "the GeneratingPolicy is ready"

record() { # name, JSON of approved.gate ("" = no gate key)
  if [ -n "$2" ]; then
    K -n "$NS" create configmap "$1" --from-literal="approved.digest=sha256:0000" --from-literal="approved.gate=$2" --dry-run=client -o yaml | K apply -f - >/dev/null
  else
    K -n "$NS" create configmap "$1" --from-literal="approved.digest=sha256:0000" --dry-run=client -o yaml | K apply -f - >/dev/null
  fi
}
gate_json() { # label, acr
  printf '{"capability":"delete","acr":"%s","label":"%s","match":{"group":"%s","resource":"widgets","verbs":["delete"]}}' "$2" "$1" "$GROUP"; }
vap=krateo-gated-alpha-delete

# 1. create
record blueprint-record-alpha "$(gate_json 'Deleting a widget' gold)"
wait_for 60 "K get validatingadmissionpolicy $vap"
wait_for 30 "K get validatingadmissionpolicybinding $vap"
uid1="$(K get validatingadmissionpolicy $vap -o jsonpath='{.metadata.uid}')"
[ "$(K get validatingadmissionpolicy $vap -o jsonpath='{.spec.validations[0].message}')" = "${MSG_PREFIX}gold capability=delete; Deleting a widget" ] || die "the denial text is not the byte-exact contract"
K get validatingadmissionpolicy $vap -o jsonpath='{.spec.validations[0].expression}' | grep -qF "$LEVEL_GOLD" || die "the policy does not require the gold group"
[ "$(K get validatingadmissionpolicybinding $vap -o jsonpath='{.spec.validationActions[0]}')" = Deny ] || die "the binding is not Deny"
ok "create: policy and binding generated from the record, with the byte-exact denial text"

# 2. behaviour as a policy
mk() { K -n default apply -f - >/dev/null <<YAML
apiVersion: $GROUP/v1
kind: Widget
metadata: {name: $1}
YAML
}
sleep 5   # the API server needs a moment to start enforcing a new policy and binding
mk w1; mk w2; mk w3; mk w4; mk w5
out="$(K -n default delete widget w1 --as=alice --as-group=people --as-group=system:authenticated 2>&1 || true)"
echo "$out" | grep -qF "${MSG_PREFIX}gold capability=delete; Deleting a widget" || { echo "$out"; die "a person without the level was not refused with the contract text"; }
K -n default get widget w1 >/dev/null || die "the refused delete removed the widget"
ok "a person without the level is refused, with the exact text"
K -n default delete widget w2 --as=alice --as-group=people --as-group="$LEVEL_GOLD" --as-group=system:authenticated >/dev/null || die "a person with the level was refused"
ok "a person with the level is admitted"
K -n default delete widget w3 --as=system:serviceaccount:default:controller >/dev/null || die "a service account was refused (the machine exemption failed)"
ok "a service account is exempt"
K -n default delete widget w4 --as=break-glass --as-group=system:masters --as-group=system:authenticated >/dev/null || die "the certificate administrator group was refused"
ok "a cluster administrator by certificate (system:masters) keeps a way in"

# 3. change in place
record blueprint-record-alpha "$(gate_json 'Removing a widget' silver)"
wait_for 60 "[ \"\$(K get validatingadmissionpolicy $vap -o jsonpath='{.spec.validations[0].message}')\" = '${MSG_PREFIX}silver capability=delete; Removing a widget' ]"
uid2="$(K get validatingadmissionpolicy $vap -o jsonpath='{.metadata.uid}')"
[ "$uid1" = "$uid2" ] || die "the policy was recreated (uid $uid1 -> $uid2), not updated in place"
K get validatingadmissionpolicy $vap -o jsonpath='{.spec.validations[0].expression}' | grep -qF "$LEVEL_SILVER" || die "the level did not change"
K get validatingadmissionpolicy $vap -o jsonpath='{.spec.validations[0].expression}' | grep -qF "$LEVEL_GOLD" && die "the old level is still in the rule"
ok "change: the same object (same uid) carries the new level and label"

# 4. the record is deleted: the policy stays
K -n "$NS" delete configmap blueprint-record-alpha >/dev/null
if gone_for 15 "K get validatingadmissionpolicy $vap" ; then ok "the record deleted: the policy and its rule stay for 30 s"; else die "the policy disappeared with its record"; fi
K get validatingadmissionpolicybinding $vap >/dev/null || die "the binding disappeared with the record"
out="$(K -n default delete widget w1 --as=alice --as-group=people --as-group=system:authenticated 2>&1 || true)"
echo "$out" | grep -qF "${MSG_PREFIX}silver capability=delete" || { echo "$out"; die "after the record was deleted the gate no longer refuses"; }
ok "the record deleted: the gate still refuses"

# 5. negative controls
record blueprint-record-nogate ""
record blueprint-record-badlevel "$(gate_json 'Deleting a widget' platinum)"
sleep 20
K get validatingadmissionpolicy krateo-gated-nogate-delete >/dev/null 2>&1 && die "a record with no gate generated a policy"
K get validatingadmissionpolicy krateo-gated-badlevel-delete >/dev/null 2>&1 && die "a record with an unknown level generated a policy (it must fail closed)"
ok "control: a record with no gate, and one with an unknown level, generate nothing"
# Kyverno can only remove what its background controller may delete. The grant above has no delete verb on purpose, so the planted
# control needs its own, applied only now: without it Kyverno tries to delete the policy, is forbidden, and the policy survives for the wrong reason.
K apply -f - >/dev/null <<'YAML'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: gated-generation:kyverno-background-delete
  labels:
    rbac.kyverno.io/aggregate-to-background-controller: "true"
rules:
  - apiGroups: [admissionregistration.k8s.io]
    resources: [validatingadmissionpolicies, validatingadmissionpolicybindings]
    verbs: [delete]
YAML
# The planted copy: synchronize ON. Its record deleted must take the policy with it, or step 4 cannot see a removal.
policy proof-gate-sync krateo-gated-sync true "blueprint-sync-" | K apply -f - >/dev/null || die "cannot apply the planted policy"
wait_for 60 "[ \"\$(K get generatingpolicy proof-gate-sync -o jsonpath='{.status.conditionStatus.ready}')\" = true ]"
record blueprint-sync-beta "$(gate_json 'Deleting a widget' gold)"
wait_for 60 "K get validatingadmissionpolicy krateo-gated-sync-beta-delete"
K -n "$NS" delete configmap blueprint-sync-beta >/dev/null
wait_for 60 "! K get validatingadmissionpolicy krateo-gated-sync-beta-delete"
ok "planted control: with synchronize ON the policy is removed with its record, so the test can see a removal"

echo "ALL PASS: $pass checks"
