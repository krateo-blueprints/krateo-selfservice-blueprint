#!/usr/bin/env bash
# Live test of the layout lifecycle on a throw-away kind cluster with the real Kyverno the platform runs
# (chart 3.9.2 = v1.19.2). Run by .github/workflows/user-layouts-lifecycle.yaml; locally inside one heavy slot.
# The cluster's life is inside this script (create, test, delete by exact name, trap); it writes only its own
# kubeconfig, every kubectl/helm call names it, and it never reads a Secret's content (the trigger Secrets it
# creates carry labels and an annotation, no data).
#
#   users A and B                    A's Secret deleted -> A's Role, RoleBinding and ConfigMap go, B's stay
#   data survives while the user is  a layout written by another field manager is byte-identical (and the
#                                    ConfigMap's resourceVersion unchanged = zero writes) through re-triggers,
#                                    a policy re-apply, a chart upgrade and several sweeps
#   recreate                         A's Secret again -> A's three objects are regenerated
#   fail closed                      the cleanup controller's Secret read is removed for two sweeps while a user is
#                                    gone: NOTHING is deleted; restoring the grant deletes it
#   grant                            the cleanup controller can get Secrets in krateo-system, and nothing wider
#   planted control                  with the DeletingPolicy gone, a removed user's objects stay: the "gone"
#                                    assertion this script relies on does fail when nothing deletes
# Needs kind, kubectl, helm, python3 and docker on PATH. Env: KIND_NODE_IMAGE (default kindest/node:v1.36.4).
set -euo pipefail
here="$(cd "$(dirname "$0")/../.." && pwd)"
node_image="${KIND_NODE_IMAGE:-kindest/node:v1.36.4}"
kyverno_chart=3.9.2
cluster="ulayouts-e2e-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
cleanup() { kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
pass=0
ok() { pass=$((pass + 1)); echo "PASS: $1"; }
die() { echo "FAIL: $1"; K -n kyverno logs deploy/kyverno-cleanup-controller --tail=40 2>/dev/null || true; exit 1; }
NS=krateo-user-layouts
sweep_s=60

hex() { python3 -c 'import hashlib,sys;print("dashboard-"+hashlib.sha256(sys.argv[1].encode()).hexdigest()[:16])' "$1"; }
trigger() { # trigger <user>: the session Secret authn writes (labels and an annotation only, no data)
  K apply -f - >/dev/null <<Y
apiVersion: v1
kind: Secret
metadata:
  name: $1-clientconfig
  namespace: krateo-system
  labels: {authn.krateo.io/principal: human}
  annotations: {authn.krateo.io/username: $1}
Y
}
count() { # count <objectname>: how many of the 3 kinds exist
  local n=0 k; for k in configmap role rolebinding; do K -n "$NS" get "$k" "$1" >/dev/null 2>&1 && n=$((n + 1)); done; echo "$n"
}
wait_count() { # wait_count <objectname> <want> <seconds>
  local deadline=$((SECONDS + $3)); until [ "$(count "$1")" = "$2" ]; do [ "$SECONDS" -lt "$deadline" ] || return 1; sleep 3; done
}
data_hash() { K -n "$NS" get configmap "$1" -o jsonpath='{.data}' | python3 -c 'import hashlib,sys;print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'; }
rv() { K -n "$NS" get configmap "$1" -o jsonpath='{.metadata.resourceVersion}'; }
last_run() { K get deletingpolicy krateo-user-layouts-gc -o jsonpath='{.status.lastExecutionTime}' 2>/dev/null || true; }
wait_sweeps() { # wait_sweeps <n>: wait until the cleanup controller has completed n more sweeps
  local seen="" n=0 cur deadline=$((SECONDS + 400)); seen="$(last_run)"
  while [ "$n" -lt "$1" ]; do
    [ "$SECONDS" -lt "$deadline" ] || die "the DeletingPolicy did not complete $1 sweeps in time (last: $(last_run))"
    cur="$(last_run)"; if [ -n "$cur" ] && [ "$cur" != "$seen" ]; then n=$((n + 1)); seen="$cur"; fi; sleep 3
  done
}

# ---- offline: the render (before any cluster) ----
cp -R "$here" "$work/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
H template ul "$work/chart" -s templates/gc.yaml | grep -q 'kind: DeletingPolicy' || die "the DeletingPolicy is not rendered by default"
if H template ul "$work/chart" -s templates/gc.yaml --set gc.enabled=false 2>/dev/null | grep -q 'kind: DeletingPolicy'; then die "gc.enabled=false still renders a DeletingPolicy"; fi
ok "render: default renders the DeletingPolicy, gc.enabled=false does not"

docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
for i in kyverno kyvernopre background-controller cleanup-controller reports-controller; do
  img="reg.kyverno.io/kyverno/$i:v1.19.2"
  if docker image inspect "$img" >/dev/null 2>&1; then kind load docker-image "$img" --name "$cluster" >/dev/null; fi
done
H install kyverno kyverno --repo https://kyverno.github.io/kyverno --version "$kyverno_chart" -n kyverno --create-namespace --wait --timeout 8m \
  --set admissionController.replicas=1
K create namespace krateo-system >/dev/null
render() { H template ul "$work/chart" --set gc.schedule='* * * * *' "$@"; }
render > "$work/all.yaml"
deadline=$((SECONDS + 240))
until K apply -f "$work/all.yaml" >"$work/apply.out" 2>&1; do [ "$SECONDS" -lt "$deadline" ] || die "the chart did not apply: $(tail -c 600 "$work/apply.out")"; sleep 5; done
K wait --for=jsonpath='{.status.conditionStatus.ready}'=true generatingpolicy/krateo-user-layouts --timeout=180s || die "the GeneratingPolicy is not ready"
ok "chart applied: GeneratingPolicy ready, DeletingPolicy created"

# ---- users A and B ----
A=ann; B=bob; HA="$(hex $A)"; HB="$(hex $B)"
trigger "$A"; trigger "$B"
wait_count "$HA" 3 90 || die "A's three objects were not generated"
wait_count "$HB" 3 90 || die "B's three objects were not generated"
ok "A and B each got a ConfigMap, a Role and a RoleBinding"
# The portal writes the saved layout as another field manager.
K -n "$NS" patch configmap "$HA" --field-manager=portal -p '{"data":{"layout.json":"{\"widgets\":[\"a\",\"b\",\"c\"],\"owner\":\"A\"}"}}' >/dev/null
K -n "$NS" patch configmap "$HB" --field-manager=portal -p '{"data":{"layout.json":"{\"widgets\":[\"x\"],\"owner\":\"B\"}"}}' >/dev/null
a_hash="$(data_hash "$HA")"; b_hash="$(data_hash "$HB")"; a_rv="$(rv "$HA")"; b_rv="$(rv "$HB")"

# ---- A's layout survives everything that happens while A exists ----
for i in 1 2 3 4 5; do K -n krateo-system annotate secret "$A-clientconfig" "touch=$i" --overwrite >/dev/null; K -n krateo-system annotate secret "$B-clientconfig" "touch=$i" --overwrite >/dev/null; sleep 4; done
K annotate generatingpolicy krateo-user-layouts "touch=reapply" --overwrite >/dev/null   # policy update: re-evaluates existing triggers
# a chart upgrade: the same render applied again (the DeletingPolicy spec must stay identical, a spec change re-queues it)
render > "$work/upgrade.yaml"; K apply -f "$work/upgrade.yaml" >/dev/null
sleep 20
wait_sweeps 3
[ "$(data_hash "$HA")" = "$a_hash" ] || die "A's layout data changed while A exists"
[ "$(data_hash "$HB")" = "$b_hash" ] || die "B's layout data changed while B exists"
[ "$(count "$HA")" = 3 ] && [ "$(count "$HB")" = 3 ] || die "a live user lost an object during a sweep"
ok "5 re-triggers each, a policy re-apply, a chart upgrade and 3 sweeps: A's and B's layout data byte-identical, all objects present"
[ "$(rv "$HA")" = "$a_rv" ] && [ "$(rv "$HB")" = "$b_rv" ] || die "something wrote to a live user's ConfigMap (resourceVersion moved: A $a_rv -> $(rv "$HA"), B $b_rv -> $(rv "$HB"))"
ok "no write loop: the live users' ConfigMaps kept resourceVersion A=$a_rv B=$b_rv"

# ---- the grant is exactly what the README says ----
sa=system:serviceaccount:kyverno:kyverno-cleanup-controller
can() { K auth can-i "$@" --as="$sa" 2>/dev/null || true; }
[ "$(can get secrets -n krateo-system)" = yes ] || die "the cleanup controller cannot get Secrets in krateo-system"
[ "$(can list secrets -n krateo-system)" = no ] || die "the cleanup controller can list Secrets in krateo-system"
[ "$(can watch secrets -n krateo-system)" = no ] || die "the cleanup controller can watch Secrets in krateo-system"
[ "$(can get secrets -n default)" = no ] || die "the cleanup controller can get Secrets outside krateo-system"
[ "$(can list secrets -A)" = no ] || die "the cleanup controller can list Secrets cluster-wide"
[ "$(K get clusterrole -o name | grep -c 'krateo-user-layouts:kyverno-cleanup' || true)" = 0 ] || die "the chart renders a ClusterRole for the cleanup controller"
ok "grant: get Secrets in krateo-system only; no list, no watch, nothing cluster-wide"

# ---- A is removed: A's objects go, B's stay ----
K -n krateo-system delete secret "$A-clientconfig" >/dev/null
wait_count "$HA" 0 $((sweep_s * 3 + 60)) || die "A's objects survived A's Secret deletion ($(count "$HA") left)"
ok "A's Secret deleted: A's ConfigMap, Role and RoleBinding are gone"
[ "$(count "$HB")" = 3 ] && [ "$(data_hash "$HB")" = "$b_hash" ] && [ "$(rv "$HB")" = "$b_rv" ] || die "B's objects changed when A was removed"
ok "B untouched (3 objects, same data hash, same resourceVersion)"

# ---- A comes back: regenerated ----
trigger "$A"
wait_count "$HA" 3 90 || die "A's objects were not regenerated"
[ "$(data_hash "$HA")" != "$a_hash" ] || die "A's old layout came back (it should be a fresh ConfigMap)"
ok "A's Secret recreated: A's three objects regenerated (a fresh, empty layout)"

# ---- fail closed: no Secret read, B removed, nothing is deleted ----
# Kyverno 1.19.2 re-schedules a DeletingPolicy only after a sweep that returned no error; after a failed one it
# retries ~10 times within seconds and then stops sweeping until the cleanup controller restarts or the policy spec
# changes (pkg/controllers/deleting/controller.go reconcile + pkg/utils/controller/run.go handleErr). So the second
# denied sweep below is a restart of the cleanup controller, which sweeps at once.
denied() { K -n kyverno logs deploy/kyverno-cleanup-controller --since=10m 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' | grep -i 'failed to process resource' | grep -ci -E 'forbidden|permission denied' || true; }
restart_cleanup() { K -n kyverno rollout restart deploy/kyverno-cleanup-controller >/dev/null; K -n kyverno rollout status deploy/kyverno-cleanup-controller --timeout=180s >/dev/null; }
K -n krateo-system delete role,rolebinding krateo-user-layouts:kyverno-cleanup-trigger-read >/dev/null
[ "$(can get secrets -n krateo-system)" = no ] || die "the Secret read was not removed"
K -n krateo-system delete secret "$B-clientconfig" >/dev/null
deadline=$((SECONDS + 150)); until [ "$(denied)" -gt 0 ]; do [ "$SECONDS" -lt "$deadline" ] || die "no sweep hit the forbidden lookup within 150s, the denied arm proved nothing"; sleep 3; done
sleep 5
[ "$(count "$HB")" = 3 ] || die "B's objects were deleted while the Secret lookup was forbidden ($(count "$HB") left): the policy fails open"
[ "$(count "$HA")" = 3 ] || die "A's objects were deleted while the Secret lookup was forbidden"
ok "FAIL CLOSED, denied sweep 1: B removed, Secret read denied ($(denied) permission errors logged): nothing deleted"
echo "cleanup controller log (excerpt):"; K -n kyverno logs deploy/kyverno-cleanup-controller --since=10m 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' | grep -i 'failed to process resource' | tail -1 | cut -c1-420
restart_cleanup
deadline=$((SECONDS + 150)); until [ "$(denied)" -gt 0 ]; do [ "$SECONDS" -lt "$deadline" ] || die "the restarted cleanup controller did not sweep (denied) within 150s"; sleep 3; done
sleep 5
[ "$(count "$HB")" = 3 ] && [ "$(count "$HA")" = 3 ] || die "objects were deleted during the second denied sweep"
ok "FAIL CLOSED, denied sweep 2 (fresh cleanup controller): nothing deleted"
K apply -f "$work/all.yaml" >/dev/null
[ "$(can get secrets -n krateo-system)" = yes ] || die "the Secret read was not restored"
sleep $((sweep_s * 2 + 10))
echo "OBSERVED (not asserted): $((sweep_s * 2 + 10))s after the grant came back, with no restart, B has $(count "$HB") of 3 objects left; last sweep $(last_run)"
restart_cleanup
wait_count "$HB" 0 150 || die "B's objects were not deleted after the grant came back and the cleanup controller restarted"
[ "$(count "$HA")" = 3 ] || die "A (live) lost objects"
ok "grant restored and cleanup controller restarted: B's objects deleted, A's kept"

# ---- planted control: nothing deletes -> the 'gone' assertion fails ----
C=cat; HC="$(hex $C)"
trigger "$C"; wait_count "$HC" 3 90 || die "C's objects were not generated"
K delete deletingpolicy krateo-user-layouts-gc >/dev/null
K -n krateo-system delete secret "$C-clientconfig" >/dev/null
if wait_count "$HC" 0 $((sweep_s * 2 + 20)); then die "planted control: C's objects were removed with no DeletingPolicy, so the 'gone' assertion cannot tell"; fi
ok "planted control: with the DeletingPolicy deleted, a removed user's $(count "$HC") objects stay and the 'gone' assertion fails as it must"
echo "# $pass passed"
