#!/bin/sh
# Lists the Kyverno DeletingPolicies and NamespacedDeletingPolicies and writes one JSON line per policy (evaluate.jq), then exactly one
# run line. Needs kubectl, jq and timeout. Read only: two LISTs and discovery documents, nothing written to the cluster.
#   KUBECTL          the kubectl command (default kubectl)
#   WORK_DIR         where to put the lists (default /tmp/work)
#   EVALUATE_JQ      the jq program (default /scripts/evaluate.jq); JQ_DIR holds it with access.jq and questions.jq (default: its folder)
#   CLEANUP_SA, CLEANUP_NS   the service account and namespace of Kyverno's clean-up controller: for every policy the check asks, with a
#                    SubjectAccessReview, whether that account may list AND delete what the policy matches (result not_permitted)
#   OVERDUE_RUNS     how many runs of a policy's own schedule it may miss (default 3)
#   KUBECTL_TIMEOUT  seconds each kubectl call may take (default 60). Applied from outside with timeout(1): never with kubectl's
#                    --request-timeout, which makes kubectl ignore the in-cluster configuration.
#   NOW_EPOCH        replaces the clock (tests)
# The run line says how the run went and is ALWAYS written, also when the program dies:
#   result success            at least one of the two kinds is served and every policy of it was judged: read = the policies listed
#                             = the policy lines written
#   result kinds_not_served   neither kind is served: no clean-up policies, which is an answer, not an error
#   result unknown            something could not be read; no policy line is written (read 0) and the run exits 1
# A bad policy is any result except ok and suspended; the exit status stays 0 for those: the Alert reads the lines. The exit status is
# not 0 only when the check itself did not work.
KUBECTL="${KUBECTL:-kubectl}"
WORK_DIR="${WORK_DIR:-/tmp/work}"
EVALUATE_JQ="${EVALUATE_JQ:-/scripts/evaluate.jq}"
JQ_DIR="${JQ_DIR:-$(dirname "${EVALUATE_JQ}")}"
CLEANUP_SA="${CLEANUP_SA:-}"
CLEANUP_NS="${CLEANUP_NS:-}"
OVERDUE_RUNS="${OVERDUE_RUNS:-3}"
KUBECTL_TIMEOUT="${KUBECTL_TIMEOUT:-60}"
mkdir -p "${WORK_DIR}" || exit 1
WRITTEN=""

run_line() { # result read bad detail
  WRITTEN=yes
  jq -nc --arg result "$1" --argjson read "$2" --argjson bad "$3" --arg detail "$4" \
    '{event:"krateo.cleanup.run",result:$result,read:$read,bad:$bad} + (if $detail != "" then {detail:$detail} else {} end)'
}
unknown() { run_line unknown 0 0 "$1"; exit 1; }
trap '[ -n "${WRITTEN}" ] || run_line unknown 0 0 "interrupted"' EXIT
k() { timeout "${KUBECTL_TIMEOUT}" "${KUBECTL}" "$@"; }

# Discovery by reading the API server's own documents: `kubectl api-resources` asks every group and fails when one unrelated
# aggregated API is down. A kind that is not served is an answer; an unreadable document is not.
groups_json="$(k get --raw /apis)" || unknown "api_discovery"
version="$(printf '%s' "${groups_json}" | jq -er '[.groups[]? | select(.name == "policies.kyverno.io") | .preferredVersion.version] | first // ""')" || unknown "api_discovery"
names=""
if [ -n "${version}" ]; then
  doc="$(k get --raw "/apis/policies.kyverno.io/${version}")" || unknown "api_discovery"
  names="$(printf '%s' "${doc}" | jq -er '[.resources[]?.name] | join("\n")')" || unknown "api_discovery"
fi
kinds=""
for kind in deletingpolicies namespaceddeletingpolicies; do
  printf '%s\n' "${names}" | grep -qx "${kind}" && kinds="${kinds} ${kind}"
done
if [ -z "${kinds}" ]; then run_line kinds_not_served 0 0 ""; exit 0; fi

: >"${WORK_DIR}/lists.json"
for kind in ${kinds}; do
  k get "${kind}.policies.kyverno.io" --all-namespaces -o json >"${WORK_DIR}/${kind}.json" || unknown "list_${kind}"
  jq -e '(.items | type) == "array"' "${WORK_DIR}/${kind}.json" >/dev/null 2>&1 || unknown "list_unreadable"
  [ -z "$(jq -r '.metadata.continue // ""' "${WORK_DIR}/${kind}.json")" ] || unknown "list_paged"
  jq -c . "${WORK_DIR}/${kind}.json" >>"${WORK_DIR}/lists.json"
done

# The rights questions: may the clean-up controller list AND delete what each policy matches? Kyverno skips a kind it may not list and
# counts the run as successful, so a policy that looks healthy can delete nothing. One SubjectAccessReview per distinct question; an
# (--validate=false: kubectl's own schema check would list CustomResourceDefinitions, a right the check does not have and does not need.) An answer that cannot be had is "error" and makes the policy unknown (evaluate.jq), never ok.
jq -nc -L "${JQ_DIR}" -f "${JQ_DIR}/questions.jq" --slurpfile lists "${WORK_DIR}/lists.json" | jq -sc 'unique_by(.key)[]' >"${WORK_DIR}/questions.json" || unknown "evaluate"
: >"${WORK_DIR}/answers.json"
while IFS= read -r q; do
  answer=error
  if [ -n "${CLEANUP_SA}" ] && [ -n "${CLEANUP_NS}" ]; then
    reply="$(printf '%s' "${q}" | jq -c --arg u "system:serviceaccount:${CLEANUP_NS}:${CLEANUP_SA}" --arg ns "${CLEANUP_NS}" \
      '{apiVersion:"authorization.k8s.io/v1",kind:"SubjectAccessReview",spec:{user:$u,groups:["system:serviceaccounts",("system:serviceaccounts:"+$ns),"system:authenticated"],
        resourceAttributes:{verb:.verb,group:.group,resource:.resource,subresource:.subresource,namespace:.namespace}}}' \
      | k create --validate=false -f - -o json 2>"${WORK_DIR}/sar.err")" \
      && answer="$(printf '%s' "${reply}" | jq -r 'if .status.allowed == true then "allowed" elif .status.allowed == false then "denied" else "error" end' 2>/dev/null)"
    [ -n "${answer}" ] || answer=error
    [ "${answer}" != error ] || { printf 'access review failed: %s\n' "$(head -c 300 "${WORK_DIR}/sar.err" 2>/dev/null | tr '\n' ' ')" >&2; }
  fi
  printf '%s' "${q}" | jq -c --arg a "${answer}" '{key: .key, answer: $a}' >>"${WORK_DIR}/answers.json"
done <"${WORK_DIR}/questions.json"

served_count="$(jq -s '[.[].items | length] | add // 0' "${WORK_DIR}/lists.json")"
NOW="${NOW_EPOCH:-$(date -u +%s)}"
jq -nc -L "${JQ_DIR}" -f "${EVALUATE_JQ}" --slurpfile lists "${WORK_DIR}/lists.json" --slurpfile answers "${WORK_DIR}/answers.json" --argjson runs "${OVERDUE_RUNS}" --argjson now "${NOW}" >"${WORK_DIR}/lines.json" || unknown "evaluate"
# The number of lines must be the number of policies served: fewer lines are never written without saying so.
lines="$(wc -l <"${WORK_DIR}/lines.json" | tr -d ' ')"
[ "${lines}" = "${served_count}" ] || unknown "line_count"
cat "${WORK_DIR}/lines.json"
bad="$(jq -sc '[.[] | select(.result | IN("ok","suspended") | not)] | length' "${WORK_DIR}/lines.json")" || unknown "evaluate"
run_line success "${served_count}" "${bad}" ""
exit 0
