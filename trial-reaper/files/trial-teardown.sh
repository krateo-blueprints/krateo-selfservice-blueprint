#!/usr/bin/env bash
# Credential-first ordered teardown of ONE expired trial namespace.
#
# Order is load-bearing:
#   1. revoke every child's LLM client key (a copied key outlives the child);
#   2. delete every SelfserviceKrateo CR (its composition owns the Vcluster; deleting only the
#      Vcluster would be undone by that composition) and wait for CRs gone + 0 pods by label;
#   3. revoke the keys again (the composition may have reconciled one back meanwhile);
#   4. record the tenant's USER in krateo-system/trial-ledger, then delete that user's session
#      Secrets (<user>-clientconfig and friends): they are the tenant's portal login, and an
#      onboarding policy may generate a namespace from them;
#   5. retained PVCs, DNS, then the namespace.
# Every "is it gone?" check is BY LABEL (vcluster.loft.sh/managed-by), never by name: a name
# grep misses synced pods whose names are hash-truncated (proven live: 40 vs 103 on one child).
#
# The tenant's user is read from the namespace, never derived from its name: the namespace is
# tenant-<user> on some clusters, <user> on others, and a hashed name for long or dotted users
# (krateo-selfservice-blueprint tenant-onboarding). See resolve_user below.
#
# Env: HOSTNS (trial namespace); CHILDREN ("<cr>:<cluster> ..."; may be empty); CREDIT_NS
# (default krateo-system); TENANT_LABEL / TENANT_NS_PREFIX (as the reaper); DNS_ZONE
# (optional); KUBECONFIG (optional; in-cluster SA when unset).
set -uo pipefail
K=(kubectl); [ -n "${KUBECONFIG:-}" ] && K+=(--kubeconfig "$KUBECONFIG")
HOSTNS="${HOSTNS:?trial namespace}"
CHILDREN="${CHILDREN:-}"
CREDIT_NS="${CREDIT_NS:-krateo-system}"
PREFIX="${TENANT_NS_PREFIX:-tenant-}"
TL="${TENANT_LABEL:-krateo.io/tenant=true}"
DNS_ZONE="${DNS_ZONE:-}"
T="[t3 ns/${HOSTNS}]"
SSK=selfservicekrateoes.composition.krateo.io

# Never tear down a namespace that is not a tenant namespace.
case "$HOSTNS" in
  "$PREFIX"*) ;;
  # kubectl rejects a name together with a label selector, so list by label and match.
  *) "${K[@]}" get namespaces -l "$TL" -o name 2>/dev/null | grep -qx "namespace/${HOSTNS}" \
       || { echo "$T REFUSED: not a tenant namespace (${TL} or ${PREFIX}*)"; exit 2; } ;;
esac

TMPD="$(mktemp -d "${TMPDIR:-/tmp}/teardown.XXXXXX")" || { echo "$T ERROR: no temp dir"; exit 1; }
trap 'rm -rf "$TMPD"' EXIT

# Who the tenant is, resolved BEFORE anything is torn down (a namespace we cannot read is not
# torn down at all). In order:
#   1. annotation krateo.io/tenant-username: the exact username, written by tenant-onboarding;
#   2. label krateo.io/tenant-user: written by the legacy onboarding policies (the user, or for
#      a dotted user its rewritten name);
#   3. none (a namespace an admin created by hand): no session Secret is touched, and the
#      ledger records the namespace name, as before.
# TRIGGER_UID is the generate.kyverno.io/trigger-uid of the Secret that generated the namespace
# (when it was generated from a Secret in CREDIT_NS): proof of which Secret belongs to it.
if ! "${K[@]}" get namespace "$HOSTNS" -o json > "$TMPD/ns.json" 2> "$TMPD/err"; then
  echo "$T ERROR: cannot read namespace: $(cat "$TMPD/err")"; exit 1
fi
read -r TUSER TSRC TRIGGER_UID < <(CREDIT_NS="$CREDIT_NS" python3 - "$TMPD/ns.json" <<'PY'
import json, os, sys
m = json.load(open(sys.argv[1]))["metadata"]
a, l = m.get("annotations") or {}, m.get("labels") or {}
user, src = a.get("krateo.io/tenant-username", ""), "annotation"
if not user:
    user, src = l.get("krateo.io/tenant-user", ""), "label"
if not user:
    src = "none"
uid = ""
if l.get("generate.kyverno.io/trigger-kind") == "Secret" and l.get("generate.kyverno.io/trigger-namespace") == os.environ["CREDIT_NS"]:
    uid = l.get("generate.kyverno.io/trigger-uid", "")
print(user or "-", src, uid or "-")
PY
)
[ -n "${TSRC:-}" ] || { echo "$T ERROR: cannot resolve the tenant's user"; exit 1; }
[ "$TUSER" = "-" ] && TUSER=""
[ "$TRIGGER_UID" = "-" ] && TRIGGER_UID=""
LKEY="${TUSER:-$HOSTNS}"
echo "$T tenant user: ${TUSER:-<none>} (from ${TSRC}), ledger key: ${LKEY}"

clusters=(); crs=()
for p in $CHILDREN; do crs+=("${p%%:*}"); clusters+=("${p#*:}"); done
synced(){ local n=0 c; for c in ${clusters[@]+"${clusters[@]}"}; do
  n=$((n + $("${K[@]}" get pods -A -l "vcluster.loft.sh/managed-by=${c}" --no-headers 2>/dev/null | wc -l))); done; echo "$n"; }
revoke(){ local c; for c in ${clusters[@]+"${clusters[@]}"}; do
  "${K[@]}" delete secret "${c}-llm-client-key" "${c}-llm-client-key-b" -n "$CREDIT_NS" --ignore-not-found >/dev/null; done; }
keys_left(){ local n=0 c; for c in ${clusters[@]+"${clusters[@]}"}; do
  { "${K[@]}" get secret "${c}-llm-client-key" -n "$CREDIT_NS" >/dev/null 2>&1 || "${K[@]}" get secret "${c}-llm-client-key-b" -n "$CREDIT_NS" >/dev/null 2>&1; } && n=$((n+1)); done; echo "$n"; }

echo "$T START: ${#crs[@]} child(ren) [${CHILDREN:-none}], synced pods (by label) = $(synced)"

echo "$T STEP 1 credential-first: revoke the children's LLM client keys"
revoke
[ "$(keys_left)" = "0" ] || { echo "$T ERROR: client key(s) still present"; exit 1; }
echo "$T   revoked ${#clusters[@]} key(s): the gateway now answers 401 to them"

echo "$T STEP 2: delete the SelfserviceKrateo CRs (their compositions remove the Vclusters)"
for cr in ${crs[@]+"${crs[@]}"}; do "${K[@]}" delete "$SSK" "$cr" -n "$HOSTNS" --ignore-not-found --wait=false; done
for _ in $(seq 1 90); do
  left=$("${K[@]}" get "$SSK" -n "$HOSTNS" --no-headers 2>/dev/null | wc -l | tr -d ' ')
  [ "$left" = "0" ] && [ "$(synced)" = "0" ] && break
  sleep 10
done
[ "$(synced)" = "0" ] || { echo "$T ERROR: STEP 2 timeout, $(synced) synced pods remain"; exit 1; }
echo "$T   CRs gone, synced pods drained: 0"

echo "$T STEP 3: revoke again (a composition may have reconciled a key back)"
revoke

echo "$T STEP 4: record ${LKEY} in ${CREDIT_NS}/trial-ledger, then delete the user's session Secrets"
# The ledger first: authn recreates the session Secret on the next login, which an onboarding
# policy may answer with a fresh namespace, i.e. a fresh trial. A user in the ledger is refused
# that login (saas policy tenant-trial-relogin, keyed by the user) and any regenerated namespace
# is torn down by the next reaper pass. The first expiry time is kept.
if ! "${K[@]}" get configmap trial-ledger -n "$CREDIT_NS" -o jsonpath="{.data.${LKEY//./\\.}}" 2>/dev/null | grep -q .; then
  stamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  "${K[@]}" patch configmap trial-ledger -n "$CREDIT_NS" --type merge -p "{\"data\":{\"${LKEY}\":\"${stamp}\"}}" >/dev/null 2>&1 \
    || "${K[@]}" create configmap trial-ledger -n "$CREDIT_NS" --from-literal="${LKEY}=${stamp}" >/dev/null \
    || { echo "$T ERROR: cannot record ${LKEY} in trial-ledger"; exit 1; }
fi
# Candidates: the exact name (authn#140), the legacy rewrite (plumbing
# kubeutil.MakeDNS1123Compatible, which authn used before #140) and the step-up Secret.
# A candidate is deleted only with proof that it is THIS tenant's: its UID is the namespace's
# trigger-uid, or the user came from tenant-onboarding's annotation and the Secret's
# authn.krateo.io/username equals it. A name match alone is never enough: john.doe's legacy
# name johndoe-clientconfig is user johndoe's exact name.
if [ -z "$TUSER" ]; then
  echo "$T   ::warning:: no tenant user on the namespace: no session Secret deleted"
else
  TUSER="$TUSER" python3 - > "$TMPD/candidates" <<'PY'
import os, re
u = os.environ["TUSER"]
legacy = re.sub(r"^[^a-z0-9]+", "", re.sub(r"[^-a-z0-9]", "", u.lower()))[:63]
seen = []
for n in (u + "-clientconfig", legacy and legacy + "-clientconfig", u + "-clientconfig-stepup"):
    if n and n not in seen:
        seen.append(n)
print("\n".join(seen))
PY
  while read -r cand; do
    [ -n "$cand" ] || continue
    # Only the two fields the decision needs are asked for (the uid and the username annotation), never the whole metadata: an object that
    # was ever made with `kubectl apply` carries the annotation kubectl.kubernetes.io/last-applied-configuration, which holds the complete
    # object, data included. (The right to `get` a Secret would allow reading its contents; this script does not, and prints nothing it reads.)
    if ! "${K[@]}" get secret "$cand" -n "$CREDIT_NS" -o 'jsonpath={.metadata.uid}{"\t"}{.metadata.annotations.authn\.krateo\.io/username}' > "$TMPD/s.tsv" 2> "$TMPD/err"; then
      grep -q NotFound "$TMPD/err" && continue
      echo "$T ERROR: cannot read secret ${cand}: $(cat "$TMPD/err")"; exit 1
    fi
    verdict="$(TUSER="$TUSER" TSRC="$TSRC" TRIGGER_UID="$TRIGGER_UID" python3 - "$TMPD/s.tsv" <<'PY'
import os, sys
uid, owner = (open(sys.argv[1]).read().split("\t") + ["", ""])[:2]
if os.environ["TRIGGER_UID"] and uid == os.environ["TRIGGER_UID"]:
    print("delete trigger-uid")
elif os.environ["TSRC"] == "annotation" and owner == os.environ["TUSER"]:
    print("delete username")
else:
    print("keep owner=%s" % (owner or "<unset>"))
PY
)"
    case "$verdict" in
      delete*) if "${K[@]}" delete secret "$cand" -n "$CREDIT_NS" --ignore-not-found >/dev/null 2> "$TMPD/err"; then
                 echo "$T   deleted ${cand} (${verdict#delete })"
               elif grep -q "ValidatingAdmissionPolicy 'trial-reaper-delete'" "$TMPD/err"; then
                 # The delete policy (templates/delete-policy.yaml) refused: the Secret is not provably a person's (no principal label). The
                 # keys are revoked and the user is in the ledger, which refuses the next sign-in, so the teardown goes on and leaves it.
                 echo "$T   ::warning:: ${cand} left in place: refused by the reaper's delete policy (no person label)"
               else
                 echo "$T ERROR: cannot delete secret ${cand}: $(cat "$TMPD/err")"; exit 1
               fi ;;
      *)       echo "$T   ::warning:: kept ${cand}: not provably ${TUSER}'s (${verdict#keep })" ;;
    esac
  done < "$TMPD/candidates"
fi

echo "$T STEP 5: retained PVCs, DNS, namespace"
"${K[@]}" delete pvc -n "$HOSTNS" --all --ignore-not-found --wait=false
# Primary DNS deletion is external-dns (ingress-blueprint >=0.10.0, policy=sync): the
# trial's HTTPRoutes went in STEP 2. No fallback sweep yet.
[ -n "$DNS_ZONE" ] || echo "$T   ::warning:: no DNS fallback sweep: relying on external-dns policy=sync"
"${K[@]}" delete namespace "$HOSTNS" --ignore-not-found --wait=false

echo "$T FINAL VERIFY (by label, never by name)"
[ "$(keys_left)" = "0" ] || { echo "$T ERROR: a client key reappeared"; exit 1; }
r="$(synced)"; [ "$r" = "0" ] || { echo "$T ERROR: ${r} synced pods survived teardown"; exit 1; }
echo "$T DONE: keys revoked, 0 synced pods, namespace deleting"
