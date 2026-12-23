#!/usr/bin/env bash
# Who a child's critical actions fire for, measured on a real API server (a throw-away kind cluster this script creates and deletes).
#
# What is real: the installer's own templates/gated-actions.yaml (INSTALLER_DIR, a checkout), fed the 15 entries of
# child-platform-profile/values.yaml exactly as the platform passes them (componentValues.gatedActions), applied to a cluster, and
# requests made as different callers (impersonation, server-side dry run, so the admission policy decides). What is a stand-in:
# the callers are impersonated identities; no authn runs.
#
# Asserts, each printing what it got and what it wanted:
#  0. PLANTED CONTROL: with the previous condition (only krateo:principal:human) a delegated credential WITHOUT the level group is admitted;
#     the same request below must differ.
#  1. all 15 policies carry the same matchCondition, naming both groups.
#  2. a person without the level group is refused, with the byte-exact denial text.
#  3. a delegated credential without the level group is refused.
#  4. a person with the level group passes.
#  5. a delegated credential WITH the level group passes: the gate checks the level group alone.
#  6. a service account, and a caller with no principal group, are untouched (no level needed).
#
# Needs kind, kubectl, helm (>= 3.13), jq, python3 with PyYAML. Run from the repository root. Env: INSTALLER_DIR (required), KIND_NODE_IMAGE (optional).
set -uo pipefail
export LC_ALL=C
inst="${INSTALLER_DIR:?set INSTALLER_DIR to a krateo-platformops/installer checkout}"
cluster="gatedprinc-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"
fails=0
trap 'kind delete cluster --name "$cluster" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fails=$((fails + 1)); }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got [$2], want [$3]"; fi; }
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" --request-timeout=60s "$@"; }
LOA=krateo:loa:2
HUMAN=krateo:principal:human
DELEG=krateo:principal:delegated

# The installer's template needs no cluster: render it from the profile's own values.
# The chart's subcharts are not needed to render this one template: drop the dependency list, so no registry is read.
cp -R "$inst/chart" "$work/installer"
python3 -I - "$work/installer/Chart.yaml" <<'PY'
import sys, yaml
p = sys.argv[1]
c = yaml.safe_load(open(p).read().replace("CHART_VERSION", "0.0.0-ci"))
c.pop("dependencies", None)
yaml.safe_dump(c, open(p, "w"))
PY
render() { # $1 values.yaml of child-platform-profile, $2 out
  python3 -I - "$1" "$work/vals.json" <<'PY'
import sys, json, yaml
v = yaml.safe_load(open(sys.argv[1]))["childKrateo"]["gatedActions"]
node = {"enabled": True, "readerGroup": v["readerGroup"], "actions": v["actions"]}
if v.get("validationActions"): node["validationActions"] = v["validationActions"]
json.dump({"componentValues": {"gatedActions": node}}, open(sys.argv[2], "w"))
PY
  helm template inst "$work/installer" --kube-version 1.37.0 -s templates/gated-actions.yaml --set bootstrap.coreProvider.enabled=false -f "$work/vals.json" > "$2" || { echo "FATAL: the installer template does not render"; exit 1; }
}
new="child-platform-profile/values.yaml"
# the previous condition, made from the current file, for the planted control
sed "s/g in \['$HUMAN', '$DELEG'\]/g == '$HUMAN'/" "$new" > "$work/old-values.yaml"
grep -q "g == '$HUMAN'" "$work/old-values.yaml" || { echo "FATAL: could not build the previous values"; exit 1; }
render "$work/old-values.yaml" "$work/old.yaml"; render "$new" "$work/new.yaml"
[ "$(grep -c '^kind: ValidatingAdmissionPolicy$' "$work/new.yaml")" -ge 15 ] || { echo "FATAL: fewer than 15 policies rendered"; exit 1; }

kind create cluster --name "$cluster" --kubeconfig "$kc" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --wait 120s >/dev/null || { echo "FATAL: kind"; exit 1; }
K create ns krateo-system >/dev/null
K create clusterrolebinding everyone-admin --clusterrole=cluster-admin --group=system:authenticated >/dev/null
K create ns victim >/dev/null

# as <user> <group,group,...|-> : a server-side dry-run delete of the namespace; prints the verdict and the message
as() {
  local u="$1" g="$2" args=(--as "$1")
  if [ "$g" != "-" ]; then local IFS=,; for x in $g; do args+=(--as-group "$x"); done; fi
  K delete ns victim --dry-run=server "${args[@]}" 2>&1
}
verdict() { if echo "$1" | grep -q 'krateo:step-up-required'; then echo refused; elif echo "$1" | grep -q 'deleted (server dry run)'; then echo admitted; else echo "other: $1"; fi; }
# a policy takes a moment to be enforced: wait until the person without the level is refused (or the time is up)
settle() { for _ in $(seq 1 40); do [ "$(verdict "$(as p "$HUMAN")")" = refused ] && return 0; sleep 3; done; return 1; }

# 0. the previous condition
K apply -f "$work/old.yaml" >/dev/null || { echo "FATAL: apply old"; exit 1; }
settle || bad "0. the previous policies never refused a person without the level"
chk "0. PLANTED CONTROL, previous condition: a delegated credential without the level is admitted (previous condition)" "$(verdict "$(as d "$DELEG")")" admitted
K delete -f "$work/old.yaml" --wait=true >/dev/null 2>&1
for _ in $(seq 1 40); do [ "$(verdict "$(as p "$HUMAN")")" = admitted ] && break; sleep 3; done

# the new condition
K apply -f "$work/new.yaml" >/dev/null || { echo "FATAL: apply new"; exit 1; }
settle || bad "policies never became enforcing"
# 1. every policy carries the one condition
want="request.userInfo.groups.exists(g, g in ['$HUMAN', '$DELEG'])"
K get validatingadmissionpolicy -o json | jq -r '.items[]|select(.metadata.name|startswith("krateo-gated-"))|.spec.matchConditions[0].expression' | sort | uniq -c > "$work/conds"
chk "1. 15 policies, one condition" "$(sed 's/^ *//' "$work/conds")" "15 $want"
# 2..6
out="$(as p "$HUMAN")"
chk "2. person without the level: refused" "$(verdict "$out")" refused
echo "$out" | grep -q 'krateo:step-up-required acr=gold capability=namespaces.delete; Deleting a namespace' && ok "2b. the denial text is byte-exact" || bad "2b. denial text: $out"
chk "3. delegated without the level: refused" "$(verdict "$(as d "$DELEG")")" refused
chk "4. person with the level: admitted" "$(verdict "$(as p "$HUMAN,$LOA")")" admitted
chk "5. delegated with the level: admitted (the gate checks the level group alone)" "$(verdict "$(as d "$DELEG,$LOA")")" admitted
chk "6a. a service account: admitted, no level needed" "$(verdict "$(as system:serviceaccount:ns:ctl -)")" admitted
chk "6b. a caller with no principal group: admitted" "$(verdict "$(as ctl other-group)")" admitted
echo "$fails failure(s)"
[ "$fails" = 0 ]
