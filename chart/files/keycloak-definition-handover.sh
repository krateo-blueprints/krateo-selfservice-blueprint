#!/bin/bash
# Hand the Keycloak application of a child from the definitions of child-sso-federation (0.5.x and earlier) to the platform installer's
# definitions (docs/child-keycloak-definition-handover.md). Runs INSIDE the child, once, as a Job the chart seeds only when
# childKrateo.keycloak.definitionHandover.enabled is true (default false). Every step is idempotent and every check stops the Job (exit 1)
# BEFORE the first change; the changes come last and in a fixed order. It never changes a definition's chart, a version, a Cluster, a PVC or a
# Secret, and it never deletes anything: removing the federation's definitions is the federation release's job (0.6.0). The order, as the platform's installer asked for it:
#   verified database copy (the keycloak-handover Job) -> this Job (the application is relabelled, nothing else moves) -> settled ->
#   the federation 0.6.0 upgrade removes its definitions (a step in which this Job moves nothing).
#
# Checks (all of them before any change):
#   0. the federation release has been applied with keycloak.source installer: the ConfigMap child-sso-federation-keycloak-source (read by
#      name) says installer and a chart version at or above MARKER_FLOOR; and every preflight Job of that release has ended;
#   1. the ConfigMap keycloak-handover says result=moved (with the dump's sha256) or result=fresh: the verified database copy exists;
#   2. the installer's definitions exist: one for a chart ending /keycloak at 0.14.0 or later (version compared as versions), Ready, not
#      carrying the federation release's Helm annotations; and the config definition (chart ending /keycloak-config-kog), Ready. A definition
#      of the same NAME as ours (keycloak-config-kog) is the same object: it is then the one to hand over (step 6);
#   3. no CompositionDefinition of either chart is being deleted, and the Keycloak CRD serves a version other than `vacuum`:
#      a definition that is going away or a kind that has not settled is not a state to move from;
#   4. FIELD BY FIELD: every field of EXPECTED (the componentValues.keycloak the platform passes, JSON) equals the same field of the live
#      application's spec; the CloudNativePG Cluster agrees on name, instances and storage size. All differences are printed, none is repaired;
#   5. the UIDs of the application, the Cluster and its PVCs are recorded.
# Changes, in this order:
#   6. per old definition that has the installer's name (keycloak-config-kog): the live annotation helm.sh/resource-policy=keep FIRST, read
#      back, and only then the ownership marks of the installer's release (meta.helm.sh/release-name, -namespace, managed-by=Helm); the
#      same ownership marks on the two applications the installer's release creates under the same names: Keycloak/keycloak and
#      KeycloakConfigKog/keycloak-config-kog (the three objects the installer's Helm has to be able to adopt);
#   7. the Keycloak application's label krateo.io/composition-definition-name is set to the installer's definition name;
#   8. settled: the application is Ready, the UIDs of step 5 are unchanged, the label reads back. The ConfigMap keycloak-definition-handover
#      records it; the federation 0.6.0 upgrade may follow.
# Env: NS, INSTALLER_RELEASE (the Helm release name of the installer's keycloak components), FED_RELEASE (child-sso-federation's release),
#      EXPECTED (JSON), CLUSTER (default keycloak-db), SETTLE_SECONDS (default 300).
set -euo pipefail
: "${NS:?}" "${INSTALLER_RELEASE:?}" "${FED_RELEASE:?}" "${EXPECTED:?}" "${MARKER_FLOOR:?}"
CLUSTER="${CLUSTER:-keycloak-db}"; SETTLE_SECONDS="${SETTLE_SECONDS:-300}"
CM=keycloak-definition-handover
LAST=""; VERDICT_DONE=""; TERMINATION_LOG="${TERMINATION_LOG:-/dev/termination-log}"
say() { LAST="$*"; echo "keycloak-definition-handover: $*"; }
# The verdict goes into the container's termination message: vcluster syncs the Pod to the host, which reads it there (result=relabelled opens the
# platform's gate for the next federation release; every other outcome keeps it closed and says why).
verdict() { printf '%s\n' "$1" | cut -c1-400 > "$TERMINATION_LOG" 2>/dev/null || true; }
trap 'rc=$?; if [ -z "$VERDICT_DONE" ] && [ "$rc" != 0 ]; then verdict "result=stopped reason=$LAST"; fi' EXIT
stop() { say "STOP, nothing changed: $*"; exit 1; }
if kubectl get configmap "$CM" -n "$NS" >/dev/null 2>&1; then
  say "already done"; verdict "result=relabelled definition=$(kubectl get configmap "$CM" -n "$NS" -o jsonpath='{.data.definition}' 2>/dev/null)"; VERDICT_DONE=1; exit 0
fi

# 0. the federation release has been applied with keycloak.source installer: it says so itself, in ONE ConfigMap read by name (no Helm
# Secrets are read). Missing, another source, or a release below MARKER_FLOOR: STOP, nothing changed.
msrc="$(kubectl get configmap child-sso-federation-keycloak-source -n "$NS" -o jsonpath='{.data.source}' 2>/dev/null || true)"
mver="$(kubectl get configmap child-sso-federation-keycloak-source -n "$NS" -o jsonpath='{.data.chartVersion}' 2>/dev/null || true)"
[ -n "$msrc" ] || stop "the ConfigMap child-sso-federation-keycloak-source is missing: the federation release has not been applied with keycloak.source installer"
[ "$msrc" = installer ] || stop "the federation release reports keycloak.source '$msrc', not installer"
[[ "$mver" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] || stop "the federation release reports the version '$mver', which is not a version"
[ "$(printf '%s\n%s\n' "$MARKER_FLOOR" "$mver" | sort -V | head -1)" = "$MARKER_FLOOR" ] || stop "the federation release reports $mver, below $MARKER_FLOOR"

# 0b. nobody of the federation release is still writing: Helm applies the marker together with the release's Job, so the marker alone does
# not say it. Every preflight Job of the release must have ended (Complete or Failed). A Job that cannot be read counts as not ended.
pj="$(kubectl get jobs.batch -n "$NS" -l csso.krateo.io/step=preflight -o json 2>/dev/null)" || stop "the preflight Jobs of the federation release could not be read"
running="$(echo "$pj" | jq -r '[.items[] | select(([.status.conditions[]? | select((.type=="Complete" or .type=="Failed") and .status=="True")] | length) == 0) | .metadata.name] | join(" ")')"
[ -z "$running" ] || stop "a preflight Job of the federation release has not ended: $running"

# 1. the verified copy
res="$(kubectl get configmap keycloak-handover -n "$NS" -o jsonpath='{.data.result}' 2>/dev/null || true)"
case "$res" in
  moved) [ -n "$(kubectl get configmap keycloak-handover -n "$NS" -o jsonpath='{.data.dumpSha256}')" ] || stop "the database copy has no checksum" ;;
  fresh) ;;
  *) stop "the ConfigMap keycloak-handover (the verified database copy) is missing or says '$res'" ;;
esac

# 2/3. definitions
defs="$(kubectl get compositiondefinitions.core.krateo.io -n "$NS" -o json)"
pick() { # pick <url suffix> -> name of the first definition of that chart not annotated by the federation release (or by name when same as ours), else ""
  echo "$defs" | jq -r --arg s "$1" --arg fed "$FED_RELEASE" '[.items[] | select(.spec.chart.url | endswith($s))
     | select((.metadata.annotations["meta.helm.sh/release-name"] // "") != $fed) | .metadata.name][0] // ""'
}
kcdef="$(pick /keycloak)"; kogdef="$(echo "$defs" | jq -r --arg fed "$FED_RELEASE" '[.items[] | select(.spec.chart.url | endswith("/keycloak-config-kog")) | .metadata.name][0] // ""')"
[ -n "$kcdef" ] || stop "no CompositionDefinition for the chart .../keycloak other than the federation's own: the installer's is not there"
[ -n "$kogdef" ] || stop "no CompositionDefinition for the chart .../keycloak-config-kog"
ready() { echo "$defs" | jq -e --arg n "$1" '.items[] | select(.metadata.name==$n) | .status.conditions[]? | select(.type=="Ready" and .status=="True")' >/dev/null; }
ready "$kcdef" || stop "the definition $kcdef is not Ready"
ready "$kogdef" || stop "the definition $kogdef is not Ready"
ver="$(echo "$defs" | jq -r --arg n "$kcdef" '.items[] | select(.metadata.name==$n) | .spec.chart.version')"
[[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] || stop "the definition $kcdef has the version '$ver', which is not a version"
[ "$(printf '%s\n%s\n' 0.14.0 "$ver" | sort -V | head -1)" = 0.14.0 ] || stop "the definition $kcdef is at $ver, below 0.14.0"
echo "$defs" | jq -e '.items[] | select((.spec.chart.url | endswith("/keycloak") or endswith("/keycloak-config-kog")) and .metadata.deletionTimestamp)' >/dev/null \
  && stop "a definition of the Keycloak charts is being deleted: not a state to move from"
# The served versions of the kind come from API discovery (every authenticated user may read it), not from the CRD: a CRD is cluster-scoped and
# the Job holds no cluster-wide right.
versions="$(kubectl api-versions 2>&1)" || stop "the API versions could not be read: $(echo "$versions" | head -n 1 | cut -c1-200)"
served=""
for v in $(echo "$versions" | grep '^composition\.krateo\.io/' | cut -d/ -f2 | grep -v '^vacuum$' || true); do
  kubectl get --raw "/apis/composition.krateo.io/$v" 2>/dev/null | jq -e '.resources[]? | select(.name=="keycloaks")' >/dev/null 2>&1 && served="$served$v"$'\n'
done
[ -n "$served" ] || stop "the kind Keycloak is served at no version"
say "installer's definitions: $kcdef $ver, $kogdef; kind served at: $(echo "$served")"

# 4. field by field
app="$(kubectl get keycloaks.composition.krateo.io keycloak -n "$NS" -o json 2>/dev/null)" || stop "no Keycloak application keycloak in $NS"
spec="$(echo "$app" | jq -c .spec)"
diffs="$(jq -n --argjson e "$EXPECTED" --argjson l "$spec" '[$e | paths(type != "object") as $p | {path: ($p|map(tostring)|join(".")), want: ($e|getpath($p)), have: ($l|getpath($p))} | select(.want != .have)]')"
n="$(echo "$diffs" | jq length)"
if [ "$n" != 0 ]; then echo "$diffs" | jq -r '.[] | "  \(.path): the platform passes \(.want|tojson), the live application has \(.have|tojson)"' >&2; stop "$n field(s) differ between what the platform passes and the live application"; fi
cl="$(kubectl get cluster.postgresql.cnpg.io "$CLUSTER" -n "$NS" -o json 2>/dev/null)" || stop "no Cluster $CLUSTER"
[ "$(echo "$spec" | jq -r '.db.cloudnativepg.clusterName')" = "$CLUSTER" ] || stop "the application's db.cloudnativepg.clusterName is not $CLUSTER"
[ "$(echo "$spec" | jq -r '.db.cloudnativepg.storage.size')" = "$(echo "$cl" | jq -r '.spec.storage.size')" ] || stop "the application's storage size differs from the Cluster's"
[ "$(echo "$spec" | jq -r '.db.cloudnativepg.instances')" = "$(echo "$cl" | jq -r '.spec.instances')" ] || stop "the application's instances differ from the Cluster's"

# 5. UIDs
uids() { { echo "keycloak=$(kubectl get keycloaks.composition.krateo.io keycloak -n "$NS" -o jsonpath='{.metadata.uid}')"
           echo "cluster=$(kubectl get cluster.postgresql.cnpg.io "$CLUSTER" -n "$NS" -o jsonpath='{.metadata.uid}')"
           kubectl get pvc -n "$NS" -l "cnpg.io/cluster=$CLUSTER" -o jsonpath='{range .items[*]}pvc-{.metadata.name}={.metadata.uid}{"\n"}{end}'; } | sort; }
before="$(uids)"; say "UIDs recorded: $(echo "$before" | tr '\n' ' ')"

# 5b. no definition changes in the same step: the two definitions read again right before the first change must be what the checks saw
# (same resourceVersion, same chart and version, none being deleted). A difference stops the Job with nothing changed.
sig() { echo "$1" | jq -c --arg a "$kcdef" --arg b "$kogdef" '[.items[] | select(.metadata.name==$a or .metadata.name==$b) | {n: .metadata.name, rv: .metadata.resourceVersion, c: .spec.chart, d: .metadata.deletionTimestamp}] | sort'; }
defs2="$(kubectl get compositiondefinitions.core.krateo.io -n "$NS" -o json)" || stop "the definitions could not be read again before the change"
[ "$(sig "$defs")" = "$(sig "$defs2")" ] || stop "a definition ($kcdef or $kogdef) changed while the checks ran: not moving in the same step"

# 6. ownership
mark() { # mark <kind.group> <name> [namespaced]
  kubectl annotate "$1" "$2" -n "$NS" --overwrite "meta.helm.sh/release-name=$INSTALLER_RELEASE" "meta.helm.sh/release-namespace=$NS" >/dev/null
  kubectl label "$1" "$2" -n "$NS" --overwrite app.kubernetes.io/managed-by=Helm >/dev/null
  say "$1 $2 is marked as owned by release $INSTALLER_RELEASE"
}
if [ "$kogdef" = keycloak-config-kog ]; then
  kubectl annotate compositiondefinitions.core.krateo.io "$kogdef" -n "$NS" --overwrite helm.sh/resource-policy=keep >/dev/null
  [ "$(kubectl get compositiondefinitions.core.krateo.io "$kogdef" -n "$NS" -o jsonpath='{.metadata.annotations.helm\.sh/resource-policy}')" = keep ] || stop "keep did not read back on $kogdef"
  mark compositiondefinitions.core.krateo.io "$kogdef"
fi
mark keycloaks.composition.krateo.io keycloak
kubectl get keycloakconfigkogs.composition.krateo.io keycloak-config-kog -n "$NS" >/dev/null 2>&1 && mark keycloakconfigkogs.composition.krateo.io keycloak-config-kog

# 7. relabel
kubectl label keycloaks.composition.krateo.io keycloak -n "$NS" --overwrite "krateo.io/composition-definition-name=$kcdef" >/dev/null
say "the application keycloak now belongs to the definition $kcdef"

# 8. settled
end=$(( $(date +%s) + SETTLE_SECONDS ))
until [ "$(kubectl get keycloaks.composition.krateo.io keycloak -n "$NS" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ]; do
  [ "$(date +%s)" -lt "$end" ] || { say "FAILED to settle: the application is not Ready after ${SETTLE_SECONDS}s (nothing was deleted; the label can be set back to its old value)"; exit 1; }
  sleep 5
done
after="$(uids)"
[ "$before" = "$after" ] || { say "FAILED: a UID changed (before: $(echo "$before" | tr '\n' ' ') after: $(echo "$after" | tr '\n' ' '))"; exit 1; }
[ "$(kubectl get keycloaks.composition.krateo.io keycloak -n "$NS" -o jsonpath='{.metadata.labels.krateo\.io/composition-definition-name}')" = "$kcdef" ] || { say "FAILED: the label did not read back"; exit 1; }
kubectl create configmap "$CM" -n "$NS" --from-literal=result=relabelled --from-literal=definition="$kcdef" --from-literal=uids="$(echo "$before" | tr '\n' ' ')" --from-literal=at="$(date -u +%FT%TZ)" >/dev/null
say "done: the federation release may now be upgraded to 0.6.0"
verdict "result=relabelled definition=$kcdef"; VERDICT_DONE=1
