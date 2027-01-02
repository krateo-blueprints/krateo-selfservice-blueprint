#!/usr/bin/env bash
# The groups that may approve a blueprint version (approverGroups of the blueprint-rollout chart) and the groups that may read whether its critical actions are in force
# (approverGroups of the gate-writer-crd chart) have to be the same. Neither chart can see the other's list, so this compares them on a cluster. It only reads: the
# ConfigMap krateo-system/blueprint-rollout-settings and the RoleBindings of krateo-system. Ends 0 when the lists are equal, 1 when they differ, 2 when one was not read.
#   hack/check-approver-groups.sh [kubectl options, for example --kubeconfig F --context C]
#   hack/check-approver-groups.sh --self-test      planted lists; needs no cluster
set -uo pipefail
NS=krateo-system; ROLE=critical-action-report-reader
compare() { # <ConfigMap as JSON> <RoleBindings as JSON>
  local a r
  a="$(jq -ce '.data.approverGroups | fromjson | if type == "array" then unique else error("no list") end' <<< "$1" 2>/dev/null)" || { echo "UNKNOWN the approver groups of blueprint-rollout could not be read"; return 2; }
  r="$(jq -ce --arg r "$ROLE" 'if (.items | type) != "array" then error("no list") else [.items[] | select(.roleRef.kind == "Role" and .roleRef.name == $r) | .subjects[]? | select(.kind == "Group") | .name] | unique end' <<< "$2" 2>/dev/null)" \
    || { echo "UNKNOWN the bindings of $NS could not be read"; return 2; }
  [ "$a" = "$r" ] && { echo "SAME $(jq length <<< "$a") group(s) may approve, and the same may read the report"; return 0; }
  jq -nr --argjson a "$a" --argjson r "$r" '($a - $r)[] | "DIFFERENT \(.) may approve and not read the report"' ; jq -nr --argjson a "$a" --argjson r "$r" '($r - $a)[] | "DIFFERENT \(.) may read the report and not approve"'
  return 1
}
if [ "${1:-}" = --self-test ]; then
  cm() { jq -nc --arg g "$1" '{data: {approverGroups: $g}}'; }
  rb() { jq -nc --arg r "$ROLE" '{items: ([$ARGS.positional[] | {roleRef: {kind: "Role", name: $r}, subjects: [{kind: "Group", name: .}]}] + [{roleRef: {kind: "Role", name: "another"}, subjects: [{kind: "Group", name: "x"}]}])}' --args "$@"; }
  bad=0
  try() { local out rc; out="$(compare "$3" "$4")"; rc=$?; case "$rc $out" in "$2"*) echo "ok   $1";; *) echo "FAIL $1: $rc $out"; bad=1;; esac; }
  try "equal, in another order" "0 SAME 2" "$(cm '["b","a"]')" "$(rb a b)"
  try "a group that only approves" "1 DIFFERENT b may approve" "$(cm '["a","b"]')" "$(rb a)"
  try "a group that only reads" "1 DIFFERENT b may read" "$(cm '["a"]')" "$(rb a b)"
  try "nobody may read" "1 DIFFERENT a may approve" "$(cm '["a"]')" "$(rb)"
  try "settings that were not read" "2 UNKNOWN the approver" "" "$(rb a)"
  try "settings without the list" "2 UNKNOWN the approver" '{"data":{}}' "$(rb a)"
  try "bindings that were not read" "2 UNKNOWN the bindings" "$(cm '["a"]')" ""
  exit $bad
fi
compare "$(kubectl "$@" -n "$NS" get configmap blueprint-rollout-settings -o json 2>/dev/null)" "$(kubectl "$@" -n "$NS" get rolebindings -o json 2>/dev/null)"
