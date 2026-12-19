#!/usr/bin/env bash
# Live test of the layout lifecycle on a throw-away kind cluster with the real Kyverno the platform runs
# (chart 3.9.2 = v1.19.2). Run by .github/workflows/user-layouts-lifecycle.yaml; locally inside one heavy slot.
# The cluster's life is inside this script (create, test, delete by exact name, trap); it writes only its own
# kubeconfig, every kubectl/helm call names it, and it never reads a Secret's content (the trigger Secrets it
# creates carry labels and an annotation, no data).
#
# Two GeneratingPolicies on one trigger: krateo-user-layouts (the ConfigMap, synchronize OFF) and
# krateo-user-layouts-access (Role + RoleBinding, synchronize ON), plus a DeletingPolicy for the ConfigMap and
# as a backstop. What this proves:
#   upgrade      from the previous chart (PREV_REF): a removed user's orphans from BEFORE the upgrade are removed,
#                live users' layout data is untouched, a legacy user removed after the upgrade loses all three
#                objects, a legacy user can be migrated to the synchronized path
#   (a)          trigger deleted -> Role + RoleBinding gone within seconds (latency measured), ConfigMap at the sweep
#   (b)          layout data written by another field manager is byte-identical through re-triggers, a policy
#                re-apply, a chart re-apply and sweeps, with zero ConfigMap writes (resourceVersion unchanged)
#   (c)          no write loop: Role, RoleBinding and ConfigMap resourceVersions unchanged over a 3 minute idle
#   (d)          a hand edit of the RoleBinding is reverted
#   (e)          recreating the Secret regenerates all three
#   (f)          planted control: with synchronize off on the access policy and no DeletingPolicy, the RoleBinding
#                survives the trigger deletion, so (a)'s assertion can fail
#   (g)          fail closed: with the cleanup controller's Secret read removed, the ConfigMap is kept
#   (h)          a live user is untouched throughout
# Needs kind, kubectl, helm, python3, git and docker on PATH, and the history to include PREV_REF.
# Env: KIND_NODE_IMAGE (default mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5, pinned by digest), PREV_REF (the commit whose chart is "the current one").
set -euo pipefail
here="$(cd "$(dirname "$0")/../.." && pwd)"
repo="$(cd "$here/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
prev_ref="${PREV_REF:-16a8a15}"
kyverno_chart=3.9.2
cluster="ulayouts-e2e-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
cleanup() { kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
pass=0
ok() { pass=$((pass + 1)); echo "PASS: $1"; }
die() { echo "FAIL: $1"; K -n kyverno logs deploy/kyverno-cleanup-controller --tail=30 2>/dev/null || true; K -n kyverno logs deploy/kyverno-background-controller --tail=30 2>/dev/null || true; exit 1; }
NS=krateo-user-layouts
sweep_s=60
now() { python3 -c 'import time;print(f"{time.time():.2f}")'; }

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
access_count() { local n=0 k; for k in role rolebinding; do K -n "$NS" get "$k" "$1" >/dev/null 2>&1 && n=$((n + 1)); done; echo "$n"; }
wait_count() { # wait_count <objectname> <want> <seconds>
  local deadline=$((SECONDS + $3)); until [ "$(count "$1")" = "$2" ]; do [ "$SECONDS" -lt "$deadline" ] || return 1; sleep 2; done
}
wait_access() { local deadline=$((SECONDS + $3)); until [ "$(access_count "$1")" = "$2" ]; do [ "$SECONDS" -lt "$deadline" ] || return 1; sleep 0.5; done; }
data_hash() { K -n "$NS" get configmap "$1" -o jsonpath='{.data}' | python3 -c 'import hashlib,sys;print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'; }
rv() { K -n "$NS" get "$1" "$2" -o jsonpath='{.metadata.resourceVersion}'; }
polname() { K -n "$NS" get "$1" "$2" -o jsonpath='{.metadata.labels.generate\.kyverno\.io/policy-name}'; }
write_layout() { K -n "$NS" patch configmap "$1" --field-manager=portal -p "{\"data\":{\"layout.json\":\"$2\"}}" >/dev/null; }
last_run() { K get deletingpolicy krateo-user-layouts-gc -o jsonpath='{.status.lastExecutionTime}' 2>/dev/null || true; }
wait_sweeps() { # wait_sweeps <n>: wait until the cleanup controller has completed n more sweeps
  local seen n=0 cur deadline=$((SECONDS + 400)); seen="$(last_run)"
  while [ "$n" -lt "$1" ]; do
    [ "$SECONDS" -lt "$deadline" ] || die "the DeletingPolicy did not complete $1 sweeps in time (last: $(last_run))"
    cur="$(last_run)"; if [ -n "$cur" ] && [ "$cur" != "$seen" ]; then n=$((n + 1)); seen="$cur"; fi; sleep 3
  done
}
sa=system:serviceaccount:kyverno:kyverno-cleanup-controller
can() { K auth can-i "$@" --as="$sa" 2>/dev/null || true; }
denied() { K -n kyverno logs deploy/kyverno-cleanup-controller --since=10m 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' | grep -i 'failed to process resource' | grep -ci -E 'forbidden|permission denied' || true; }
restart_deploy() { K -n kyverno rollout restart "deploy/$1" >/dev/null; K -n kyverno rollout status "deploy/$1" --timeout=180s >/dev/null; }

# ---- offline: the render and the previous chart (before any cluster) ----
cp -R "$here" "$work/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
render() { H template ul "$work/chart" --set gc.schedule='* * * * *' "$@"; }
H template ul "$work/chart" -s templates/gc.yaml | grep -q 'kind: DeletingPolicy' || die "the DeletingPolicy is not rendered by default"
if H template ul "$work/chart" -s templates/gc.yaml --set gc.enabled=false 2>/dev/null | grep -q 'kind: DeletingPolicy'; then die "gc.enabled=false still renders a DeletingPolicy"; fi
[ "$(H template ul "$work/chart" -s templates/policy.yaml | grep -c '^kind: GeneratingPolicy')" = 2 ] || die "expected two GeneratingPolicies"
ok "render: two GeneratingPolicies; the DeletingPolicy renders by default and not with gc.enabled=false"
mkdir "$work/prev"; git -C "$repo" archive "$prev_ref" user-layouts | tar -x -C "$work/prev" || die "cannot read the previous chart at $prev_ref (needs full git history)"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/prev/user-layouts/Chart.yaml"
H template ul "$work/prev/user-layouts" > "$work/prev.yaml"
grep -q 'krateo-user-layouts-access' "$work/prev.yaml" && die "PREV_REF=$prev_ref already has the access policy; it is not the previous chart"
render > "$work/all.yaml"

docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
for i in kyverno kyvernopre background-controller cleanup-controller reports-controller; do
  img="reg.kyverno.io/kyverno/$i:v1.19.2"
  if docker image inspect "$img" >/dev/null 2>&1; then kind load docker-image "$img" --name "$cluster" >/dev/null; fi
done
H install kyverno kyverno --repo https://kyverno.github.io/kyverno --version "$kyverno_chart" -n kyverno --create-namespace --wait --timeout 8m \
  --set admissionController.replicas=1
K create namespace krateo-system >/dev/null
applyc() { local f="$1" deadline=$((SECONDS + 240)); until K apply -f "$f" >"$work/apply.out" 2>&1; do [ "$SECONDS" -lt "$deadline" ] || die "did not apply: $(tail -c 600 "$work/apply.out")"; sleep 5; done; }

# ================= upgrade from the previous chart =================
applyc "$work/prev.yaml"
K wait --for=jsonpath='{.status.conditionStatus.ready}'=true generatingpolicy/krateo-user-layouts --timeout=180s || die "the previous chart's policy is not ready"
A=ann; O=orla; B=bob; HA="$(hex $A)"; HO="$(hex $O)"; HB="$(hex $B)"
trigger "$A"; trigger "$B"; trigger "$O"
for h in "$HA" "$HB" "$HO"; do wait_count "$h" 3 90 || die "previous chart: $h not generated"; done
write_layout "$HA" '{\"widgets\":[\"a\"],\"owner\":\"A\"}'; write_layout "$HB" '{\"widgets\":[\"b\"],\"owner\":\"B\"}'
K -n krateo-system delete secret "$O-clientconfig" >/dev/null
sleep 25
[ "$(count "$HO")" = 3 ] || die "defect not reproduced: the previous chart removed the orphan"
ok "previous chart installed: A, B, and O whose Secret was deleted; O's 3 objects survive (the defect)"
a_hash="$(data_hash "$HA")"; b_hash="$(data_hash "$HB")"; a_cm_rv="$(rv configmap "$HA")"; b_cm_rv="$(rv configmap "$HB")"

applyc "$work/all.yaml"
K wait --for=jsonpath='{.status.conditionStatus.ready}'=true generatingpolicy/krateo-user-layouts-access --timeout=180s || die "the access policy is not ready"
wait_count "$HO" 0 $((sweep_s * 3 + 60)) || die "after the upgrade, O's orphans ($(count "$HO") left) were not removed"
ok "upgrade: the orphans from before the upgrade (O's Role, RoleBinding and ConfigMap) are removed by the DeletingPolicy"
[ "$(data_hash "$HA")" = "$a_hash" ] && [ "$(data_hash "$HB")" = "$b_hash" ] && [ "$(rv configmap "$HA")" = "$a_cm_rv" ] && [ "$(rv configmap "$HB")" = "$b_cm_rv" ] || die "the upgrade touched a live user's layout"
[ "$(count "$HA")" = 3 ] && [ "$(count "$HB")" = 3 ] || die "the upgrade removed a live user's object"
ok "upgrade: A's and B's layout data byte-identical, ConfigMap resourceVersions unchanged (A=$a_cm_rv B=$b_cm_rv)"
echo "OBSERVED: after the upgrade A's RoleBinding is labelled policy-name=$(polname rolebinding "$HA") (the access policy does not adopt an object another policy generated)"
K -n krateo-system annotate secret "$A-clientconfig" touch=upgrade --overwrite >/dev/null; sleep 10
[ "$(polname rolebinding "$HA")" = krateo-user-layouts ] || die "unexpected: the access policy adopted A's legacy RoleBinding"
K -n krateo-system delete secret "$A-clientconfig" >/dev/null
wait_count "$HA" 0 $((sweep_s * 3 + 60)) || die "A (legacy objects) was removed from the trigger but $(count "$HA") objects survive"
[ "$(count "$HB")" = 3 ] && [ "$(data_hash "$HB")" = "$b_hash" ] || die "B changed when A was removed"
ok "upgrade: a legacy user removed after the upgrade loses all three objects (by the DeletingPolicy); B untouched"
# Migration of a legacy user to the synchronized path: delete the legacy Role and RoleBinding, touch the Secret.
K -n "$NS" delete role,rolebinding "$HB" >/dev/null; K -n krateo-system annotate secret "$B-clientconfig" touch=migrate --overwrite >/dev/null
wait_access "$HB" 2 60 || die "B's Role and RoleBinding were not regenerated"
[ "$(polname rolebinding "$HB")" = krateo-user-layouts-access ] && [ "$(data_hash "$HB")" = "$b_hash" ] || die "migration: B's RoleBinding is not owned by the access policy, or B's data changed"
ok "migration: B's legacy Role and RoleBinding deleted and the Secret touched: regenerated under the access policy, B's data intact"

# ================= users X and Y on the new policies =================
X=xena; Y=yuri; HX="$(hex $X)"; HY="$(hex $Y)"
trigger "$X"; trigger "$Y"
wait_count "$HX" 3 90 || die "X's objects were not generated"; wait_count "$HY" 3 90 || die "Y's objects were not generated"
[ "$(polname rolebinding "$HX")" = krateo-user-layouts-access ] && [ "$(polname role "$HX")" = krateo-user-layouts-access ] && [ "$(polname configmap "$HX")" = krateo-user-layouts ] || die "unexpected policy labels on X's objects"
[ "$(K -n "$NS" get rolebinding "$HX" -o jsonpath='{.subjects[0].kind}/{.subjects[0].name}')" = "User/$X" ] || die "X's RoleBinding subject is not User/$X"
[ "$(K -n "$NS" get role "$HX" -o jsonpath='{.rules[0].resourceNames[0]}/{.rules[0].verbs}')" = "$HX/[\"get\",\"update\",\"patch\"]" ] || die "X's Role is not get/update/patch on its one ConfigMap"
ok "X and Y generated: Role+RoleBinding by the access policy, ConfigMap by the layout policy; RoleBinding subject is exactly User/$X"
write_layout "$HX" '{\"widgets\":[\"x\",\"y\"],\"owner\":\"X\"}'; write_layout "$HY" '{\"widgets\":[\"y\"],\"owner\":\"Y\"}'
x_hash="$(data_hash "$HX")"; y_hash="$(data_hash "$HY")"

# (b) live users: re-triggers, policy re-apply, chart re-apply
for i in 1 2 3 4 5; do for u in "$X" "$Y" "$B"; do K -n krateo-system annotate secret "$u-clientconfig" "touch=$i" --overwrite >/dev/null; done; sleep 4; done
K annotate generatingpolicy krateo-user-layouts touch=reapply --overwrite >/dev/null; K annotate generatingpolicy krateo-user-layouts-access touch=reapply --overwrite >/dev/null
render > "$work/again.yaml"; K apply -f "$work/again.yaml" >/dev/null
sleep 30
wait_sweeps 3
[ "$(data_hash "$HX")" = "$x_hash" ] && [ "$(data_hash "$HY")" = "$y_hash" ] && [ "$(data_hash "$HB")" = "$b_hash" ] || die "a live user's layout data changed"
[ "$(count "$HX")" = 3 ] && [ "$(count "$HY")" = 3 ] && [ "$(count "$HB")" = 3 ] || die "a live user lost an object"
ok "(b) 5 re-triggers each, a policy re-apply of both policies, a chart re-apply and 3 sweeps: X, Y and B layout data byte-identical, all objects present"

# (c) idle: no writes at all, to the ConfigMap, the Role or the RoleBinding
declare -a base; i=0
for h in "$HX" "$HY" "$HB"; do for k in configmap role rolebinding; do base[$i]="$(rv $k $h)"; i=$((i + 1)); done; done
sleep 180
i=0
for h in "$HX" "$HY" "$HB"; do for k in configmap role rolebinding; do
  [ "$(rv $k $h)" = "${base[$i]}" ] || die "$k/$h was written during the idle window (resourceVersion ${base[$i]} -> $(rv $k $h)): a write loop"
  i=$((i + 1)); done; done
ok "(c) no write loop: the ConfigMap, Role and RoleBinding of X, Y and B kept their resourceVersions over a 180s idle (3 sweeps)"

# (d) a hand edit of the RoleBinding is reverted
edited="$(K -n "$NS" patch rolebinding "$HX" --type=json -p '[{"op":"replace","path":"/subjects/0/name","value":"mallory"}]' --field-manager=hand -o jsonpath='{.subjects[0].name}')"
[ "$edited" = mallory ] || die "the hand edit did not apply"
deadline=$((SECONDS + 60)); until [ "$(K -n "$NS" get rolebinding "$HX" -o jsonpath='{.subjects[0].name}')" = "$X" ]; do [ "$SECONDS" -lt "$deadline" ] || die "(d) the hand edit of X's RoleBinding was not reverted in 60s"; sleep 1; done
ok "(d) a hand edit of X's RoleBinding (subject -> mallory) was reverted to User/$X"

# (a) trigger deleted: Role + RoleBinding go at once, the ConfigMap at the sweep. Y is untouched (h).
L0="$(now)"; K -n krateo-system delete secret "$X-clientconfig" >/dev/null
wait_access "$HX" 0 60 || die "(a) X's Role and RoleBinding survived the trigger deletion for 60s"
lat="$(python3 -c "print(f'{$(now) - $L0:.1f}')")"
[ "$(K -n "$NS" get configmap "$HX" -o name 2>/dev/null | wc -l | tr -d ' ')" = 1 ] || echo "note: X's ConfigMap was already swept"
wait_count "$HX" 0 $((sweep_s * 3 + 60)) || die "(a) X's ConfigMap was not removed by the sweep"
ok "(a) X's Secret deleted: Role and RoleBinding gone in ${lat}s (Kyverno synchronize), ConfigMap gone at the next sweep"
[ "$(count "$HY")" = 3 ] && [ "$(data_hash "$HY")" = "$y_hash" ] && [ "$(count "$HB")" = 3 ] && [ "$(data_hash "$HB")" = "$b_hash" ] || die "(h) Y or B changed when X was removed"
ok "(h) Y and B untouched when X was removed"

# (e) recreated: all three regenerated
trigger "$X"
wait_count "$HX" 3 90 || die "(e) X's objects were not regenerated"
ok "(e) X's Secret recreated: Role, RoleBinding and ConfigMap regenerated (fresh, empty layout)"

# ---- the grant is exactly what the docs say ----
[ "$(can get secrets -n krateo-system)" = yes ] || die "the cleanup controller cannot get Secrets in krateo-system"
[ "$(can list secrets -n krateo-system)" = no ] || die "the cleanup controller can list Secrets in krateo-system"
[ "$(can watch secrets -n krateo-system)" = no ] || die "the cleanup controller can watch Secrets in krateo-system"
[ "$(can get secrets -n default)" = no ] || die "the cleanup controller can get Secrets outside krateo-system"
[ "$(can list secrets -A)" = no ] || die "the cleanup controller can list Secrets cluster-wide"
bg=system:serviceaccount:kyverno:kyverno-background-controller
bcan() { K auth can-i "$@" --as="$bg" 2>/dev/null || true; }
[ "$(bcan watch roles -A)" = yes ] && [ "$(bcan list rolebindings -A)" = yes ] || die "the background controller cannot read Roles/RoleBindings cluster-wide"
# What THIS chart grants for writing (Kyverno's own default ClusterRole is not ours to assert on).
rules="$(K -n "$NS" get role krateo-user-layouts:kyverno-background -o jsonpath='{range .rules[*]}{.resources}{" "}{.verbs}{"\n"}{end}')"
echo "$rules" | grep -q '"roles","rolebindings"\] \[.*"delete"' || die "the chart does not grant delete on Roles and RoleBindings in the layouts namespace"
echo "$rules" | grep '"configmaps"' | grep -q delete && die "the chart grants delete on ConfigMaps"
[ "$(K get clusterrole krateo-user-layouts:kyverno-background-rbac-read -o jsonpath='{.rules[0].verbs}')" = '["get","list","watch"]' ] || die "the cluster-wide Role/RoleBinding grant is not read-only"
ok "grants: cleanup controller get Secrets in krateo-system only; background controller reads Roles/RoleBindings cluster-wide, its own Role deletes only Roles and RoleBindings, in the layouts namespace"

# ---- (g) fail closed for the ConfigMap sweep: no Secret read, Y removed ----
K -n krateo-system delete role,rolebinding krateo-user-layouts:kyverno-cleanup-trigger-read >/dev/null
[ "$(can get secrets -n krateo-system)" = no ] || die "the Secret read was not removed"
K -n krateo-system delete secret "$Y-clientconfig" >/dev/null
wait_access "$HY" 0 60 || die "Y's Role and RoleBinding were not removed by synchronize"
deadline=$((SECONDS + 150)); until [ "$(denied)" -gt 0 ]; do [ "$SECONDS" -lt "$deadline" ] || die "no sweep hit the forbidden lookup within 150s, the denied arm proved nothing"; sleep 3; done
sleep 5
[ "$(K -n "$NS" get configmap "$HY" -o name | wc -l | tr -d ' ')" = 1 ] || die "(g) Y's ConfigMap was deleted while the Secret lookup was forbidden: the policy fails open"
ok "(g) FAIL CLOSED, denied sweep 1: Y removed (Role and RoleBinding gone by synchronize), Secret read denied ($(denied) permission errors): the ConfigMap is kept"
restart_deploy kyverno-cleanup-controller
deadline=$((SECONDS + 150)); until [ "$(denied)" -gt 0 ]; do [ "$SECONDS" -lt "$deadline" ] || die "the restarted cleanup controller did not sweep (denied) within 150s"; sleep 3; done
sleep 5
[ "$(K -n "$NS" get configmap "$HY" -o name | wc -l | tr -d ' ')" = 1 ] || die "(g) Y's ConfigMap was deleted during the second denied sweep"
[ "$(count "$HB")" = 3 ] && [ "$(count "$HX")" = 3 ] || die "a live user lost objects during the denied sweeps"
ok "(g) FAIL CLOSED, denied sweep 2 (fresh cleanup controller): the ConfigMap is kept; live users untouched"
K apply -f "$work/all.yaml" >/dev/null
[ "$(can get secrets -n krateo-system)" = yes ] || die "the Secret read was not restored"
restart_deploy kyverno-cleanup-controller
deadline=$((SECONDS + 150)); until ! K -n "$NS" get configmap "$HY" >/dev/null 2>&1; do [ "$SECONDS" -lt "$deadline" ] || die "Y's ConfigMap was not deleted after the grant came back and the cleanup controller restarted"; sleep 3; done
ok "(g) grant restored and cleanup controller restarted: Y's ConfigMap deleted"

# ---- backstop: a trigger deleted while the background controller's in-memory cache is empty ----
W=walt; HW="$(hex $W)"
trigger "$W"; wait_count "$HW" 3 90 || die "W's objects were not generated"
restart_deploy kyverno-background-controller
K -n krateo-system delete secret "$W-clientconfig" >/dev/null
sleep 15
echo "OBSERVED: W's Secret deleted right after a background controller restart: $(count "$HW") of 3 objects left after 15s (synchronize's cache is in memory; whether it is empty at that moment is a race)"
wait_count "$HW" 0 $((sweep_s * 3 + 60)) || die "W's objects ($(count "$HW") left) were not removed, by synchronize or by the DeletingPolicy backstop"
ok "backstop: W's objects are gone either way (synchronize, or the DeletingPolicy when the restarted background controller had no cache)"

# ---- (f) planted control: no synchronize and no DeletingPolicy -> the RoleBinding survives ----
K delete deletingpolicy krateo-user-layouts-gc >/dev/null
render --set gc.enabled=false | python3 -c '
import sys
t=sys.stdin.read()
i=t.index("name: krateo-user-layouts-access")
j=t.index("synchronize:\n      enabled: true", i)
sys.stdout.write(t[:j]+"synchronize:\n      enabled: false"+t[j+len("synchronize:\n      enabled: true"):])' > "$work/nosync.yaml"
K apply -f "$work/nosync.yaml" >/dev/null
sleep 5
[ "$(K get generatingpolicy krateo-user-layouts-access -o jsonpath='{.spec.evaluation.synchronize.enabled}')" = false ] || die "the control policy is not sync-off"
Z=zed; HZ="$(hex $Z)"
trigger "$Z"; wait_count "$HZ" 3 90 || die "Z's objects were not generated"
K -n krateo-system delete secret "$Z-clientconfig" >/dev/null
sleep 30
[ "$(access_count "$HZ")" = 2 ] || die "planted control: with synchronize off Z's Role and RoleBinding were removed anyway, so (a)'s assertion cannot tell"
ok "(f) planted control: synchronize off and no DeletingPolicy: Z's Role and RoleBinding survive the trigger deletion for 30s ((a)'s assertion fails as it must)"
K apply -f "$work/all.yaml" >/dev/null
wait_count "$HZ" 0 $((sweep_s * 3 + 60)) || die "Z's orphans were not removed once the chart was restored"
ok "chart restored: Z's orphans removed by the DeletingPolicy backstop"

# ---- (h) the live user was untouched throughout ----
[ "$(count "$HB")" = 3 ] && [ "$(data_hash "$HB")" = "$b_hash" ] || die "(h) B changed during the run"
ok "(h) B (a live user the whole run, migrated once) still has its 3 objects and byte-identical layout data"
echo "# $pass passed"
