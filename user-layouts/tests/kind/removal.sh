#!/usr/bin/env bash
# Live test of the removal rule on a throw-away kind cluster with the real Kyverno the platform runs (chart 3.9.2 = v1.19.2).
# Run locally inside one disposable machine; the cluster's life is inside this script (create, test, delete, trap).
# It writes only its own kubeconfig and never reads a Secret's content (the Secrets it creates carry labels and annotations, no data).
#
# One mechanism creates (the two GeneratingPolicies, synchronize OFF), one removes (the DeletingPolicy). What this proves:
#   U  an UPDATE of a running platform from the previous chart:
#      once the new chart is applied, access that is removed stays removed across the update, and the Role goes at the next sweep
#   N  a person with the access mark, or a ledger entry (administrators exempt): Role and RoleBinding gone within one sweep interval and
#      gone for 5 minutes, also across a new sign-in; access removed by hand under the mark stays removed; an administrator with a
#      ledger entry and a control person keep everything; a deleted session Secret removes all three; access back plus a new sign-in
#      brings both back; every saved layout is byte-identical, and the layout ConfigMap of a person with no access is never deleted
#   G  the people who stay: a watch of every Role and RoleBinding event (with UIDs) from before the update until 10 minutes after it:
#      nothing of theirs is deleted, no UID changes (so nothing is deleted when synchronize goes from on to off)
#   P  the mark (or a ledger entry) is set FIRST, the session Secret is created afterwards and updated: no Role, RoleBinding or
#      ConfigMap event for that person at any moment (watched); the control with the same Secret and no mark gets both
#   R  Kyverno's background controller restarted with the mark set, and once with a Secret update right after the restart:
#      access that is removed stays removed, the people who stay keep their UIDs
#   E  who may edit the Role, the RoleBinding and the ConfigMap: not the person
#   L  a missing ledger is "no entry"
#   F  fail closed: with the ledger unreadable for the cleanup controller nothing is deleted, also not for a person who carries the mark
# Needs kind, kubectl, helm, python3, git and docker on PATH and the history to include OLD_REF.
# Env: OLD_REF (the commit whose chart is the previous one; default origin/main), ACCESS_POLICY (the policy that generates the Role and
# RoleBinding in this chart), KIND_NODE_IMAGE.
set -euo pipefail
here="$(cd "$(dirname "$0")/../.." && pwd)"
repo="$(cd "$here/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
old_ref="${OLD_REF:-origin/main}"
access_policy="${ACCESS_POLICY:-krateo-user-layouts-grant}"   # the policy that generates the Role and RoleBinding in THIS chart
cluster="ulremoval-e2e-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
cleanup() { kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
pass=0
ok() { echo x >> "$work/pass.count"; echo "PASS: $1"; }
fact() { echo "FACT: $1"; }
die() { echo "FAIL: $1"; K -n kyverno logs deploy/kyverno-cleanup-controller --tail=40 2>/dev/null || true; K -n kyverno logs deploy/kyverno-background-controller --tail=20 2>/dev/null || true; exit 1; }
NS=krateo-user-layouts
sweep_s=60
hex() { python3 -c 'import hashlib,sys;print("dashboard-"+hashlib.sha256(sys.argv[1].encode()).hexdigest()[:16])' "$1"; }
trigger() { # trigger <user> [groups]: the session Secret authn writes (labels and annotations only, no data)
  local g=""; [ -n "${2:-}" ] && g="
    authn.krateo.io/groups: \"$2\""
  K apply -f - >/dev/null <<Y
apiVersion: v1
kind: Secret
metadata:
  name: $1-clientconfig
  namespace: krateo-system
  labels: {authn.krateo.io/principal: human}
  annotations:
    authn.krateo.io/username: $1$g
Y
}
signin() { K -n krateo-system annotate secret "$1-clientconfig" "signin=$RANDOM$RANDOM" --overwrite >/dev/null; }
mkns() { K create namespace "tenant-$1" >/dev/null; K label namespace "tenant-$1" krateo.io/tenant=true >/dev/null; }
mark() { K label namespace "tenant-$1" identity.krateo.io/access=none --overwrite >/dev/null; }
unmark() { K label namespace "tenant-$1" identity.krateo.io/access- >/dev/null; }
ledger_set() { K -n krateo-system patch configmap trial-ledger --type=merge -p "{\"data\":{\"$1\":\"$2\"}}" >/dev/null; }
access_count() { local n=0 k; for k in role rolebinding; do K -n "$NS" get "$k" "$1" >/dev/null 2>&1 && n=$((n + 1)); done; echo "$n"; }
count() { local n; n="$(access_count "$1")"; K -n "$NS" get configmap "$1" >/dev/null 2>&1 && n=$((n + 1)); echo "$n"; }
cm_there() { K -n "$NS" get configmap "$1" >/dev/null 2>&1 && echo 1 || echo 0; }
wait_access() { local deadline=$((SECONDS + $3)); until [ "$(access_count "$1")" = "$2" ]; do [ "$SECONDS" -lt "$deadline" ] || return 1; sleep 2; done; }
wait_count() { local deadline=$((SECONDS + $3)); until [ "$(count "$1")" = "$2" ]; do [ "$SECONDS" -lt "$deadline" ] || return 1; sleep 2; done; }
data_hash() { K -n "$NS" get configmap "$1" -o jsonpath='{.data}' | python3 -c 'import hashlib,sys;print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'; }
write_layout() { K -n "$NS" patch configmap "$1" --field-manager=portal -p "{\"data\":{\"layout.json\":\"$2\"}}" >/dev/null; }
sa=system:serviceaccount:kyverno:kyverno-cleanup-controller
denied() { K -n kyverno logs deploy/kyverno-cleanup-controller --since=15m 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' | grep -i 'failed to process resource' | grep -ci -E 'forbidden|permission denied' || true; }
restart_deploy() { K -n kyverno rollout restart "deploy/$1" >/dev/null; K -n kyverno rollout status "deploy/$1" --timeout=180s >/dev/null; }
# stays <seconds> <description> <name>...: every listed object name must have NO Role and RoleBinding for the whole window
stays_gone() { local until=$((SECONDS + $1)) n; shift; local what="$1"; shift
  while [ "$SECONDS" -lt "$until" ]; do for n in "$@"; do [ "$(access_count "$n")" = 0 ] || die "$what: $n has its Role or RoleBinding back"; done; sleep 5; done; }

# ---- offline: the renders ----
cp -R "$here" "$work/chart"; sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
mkdir "$work/old"; git -C "$repo" archive "$old_ref" user-layouts | tar -x -C "$work/old" || die "cannot read the previous chart at $old_ref (needs full git history)"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/old/user-layouts/Chart.yaml"
H template ul "$work/old/user-layouts" --set gc.schedule='* * * * *' > "$work/old.yaml"
H template ul "$work/chart" --set gc.schedule='* * * * *' > "$work/new.yaml"
[ "$(grep -c '^kind: GeneratingPolicy' "$work/old.yaml")" = 2 ] && [ "$(grep -c '^kind: GeneratingPolicy' "$work/new.yaml")" = 2 ] || die "expected two GeneratingPolicies in both renders"
ok "render: both charts render two GeneratingPolicies"

docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
H install kyverno kyverno --repo https://kyverno.github.io/kyverno --version 3.9.2 -n kyverno --create-namespace --wait --timeout 8m --set admissionController.replicas=1
# Kyverno serves, not only installed: the admission controller, its Service endpoint and the policy webhook (hack/wait-kyverno-ready.sh)
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/hack/wait-kyverno-ready.sh" kubectl --kubeconfig "$kc" --context "kind-$cluster" || exit 1
K create namespace krateo-system >/dev/null
K -n krateo-system create configmap trial-ledger --from-literal=placeholder=x >/dev/null
applyc() { local f="$1" deadline=$((SECONDS + 240)); until K apply -f "$f" >"$work/apply.out" 2>&1; do [ "$SECONDS" -lt "$deadline" ] || die "did not apply: $(tail -c 600 "$work/apply.out")"; sleep 5; done; }
# the real path: helm install of the live chart, helm upgrade to this one (a retry loop only for the Kyverno webhooks coming up)
helm_to() { local chart="$1" deadline=$((SECONDS + 240)); until H upgrade --install ul "$chart" --set gc.schedule='* * * * *' >"$work/apply.out" 2>&1; do [ "$SECONDS" -lt "$deadline" ] || die "helm did not install $chart: $(tail -c 600 "$work/apply.out")"; sleep 5; done; }
helm_old() { helm_to "$work/old/user-layouts"; }
helm_new() { helm_to "$work/chart"; }
ready() { K wait --for=jsonpath='{.status.conditionStatus.ready}'=true "generatingpolicy/$1" --timeout=180s >/dev/null || die "$1 is not ready"; }

# watch_to FILE SECONDS KIND...: one watcher per kind (kubectl refuses -w with several kinds), events appended to FILE as one JSON
# line each. Watcher errors go to FILE.err, so a recorder that records nothing is visible. Prove it sees something before judging.
watch_to() {
  local f="$1" t="$2"; shift 2; : > "$f"; : > "$f.err"
  local k; for k in "$@"; do
    timeout "$t" kubectl --kubeconfig "$kc" --context "kind-$cluster" -n "$NS" get "$k" -w --output-watch-events -o json 2>>"$f.err" \
      | jq -c --unbuffered '{t:.type,k:.object.kind,n:.object.metadata.name,u:.object.metadata.uid,v:.object.metadata.resourceVersion}' >> "$f" &
  done
}
# plant_check FILE: a fourth, unrelated RoleBinding is created and deleted; the recorder must show both events, else it proves nothing
plant_check() {
  local f="$1" nm="watch-plant-$RANDOM"
  K -n "$NS" create rolebinding "$nm" --clusterrole=view --user=plant >/dev/null || die "plant: could not create the planted RoleBinding"
  sleep 4; K -n "$NS" delete rolebinding "$nm" >/dev/null; sleep 4
  grep -q "\"t\":\"ADDED\".*\"n\":\"$nm\"" "$f" && grep -q "\"t\":\"DELETED\".*\"n\":\"$nm\"" "$f" \
    || { echo "watch error output:"; cat "$f.err"; echo "recorded $(wc -l < "$f") events"; die "the recorder did not see a planted change (ADDED and DELETED of $nm): it proves nothing"; }
  ok "recorder: sees a planted RoleBinding being added and deleted ($(wc -l < "$f") events so far)"
}
# Every section is one step run in its own subshell: a failed step is recorded and the next one still runs; the end counts.
set +e   # the setup above stops at the first failure; from here on every step is on its own
failed=""
run_step() { local name="$1"; shift
  ( set -e; trap 'kill $(jobs -p) 2>/dev/null || true' EXIT; "$@" ); local rc=$?
  if [ "$rc" != 0 ]; then echo "STEP FAILED: $name (exit $rc)"; failed="$failed $name"; fi
  return 0; }

step_U() {
# ================= U: the update of a running platform =================
helm_old; ready krateo-user-layouts; ready krateo-user-layouts-access
[ "$(K get generatingpolicy krateo-user-layouts-access -o jsonpath='{.spec.evaluation.synchronize.enabled}')" = true ] || die "the previous access policy is not synchronizing"
for u in u1 u2 u3 u4 u5; do mkns "$u"; trigger "$u"; done
for u in u1 u2 u3 u4 u5; do wait_count "$(hex $u)" 3 120 || die "previous chart: $u not generated"; done
H1="$(hex u1)"; H2="$(hex u2)"; H3="$(hex u3)"
for u in u1 u2 u3; do write_layout "$(hex $u)" "{\\\"owner\\\":\\\"$u\\\"}"; done
d1="$(data_hash "$H1")"; d2="$(data_hash "$H2")"; d3="$(data_hash "$H3")"
ok "previous chart: three people with all objects"

# G: from here until 10 minutes after the update, every event of every Role and RoleBinding (with its UID) is recorded
watch_to "$work/watch-u.log" 3300 roles rolebindings
sleep 5; plant_check "$work/watch-u.log"
declare -A rv0; for u in u2 u4 u5; do rv0[$u]="$(K -n "$NS" get role "$(hex $u)" -o jsonpath='{.metadata.resourceVersion}') $(K -n "$NS" get rolebinding "$(hex $u)" -o jsonpath='{.metadata.resourceVersion}')"; done
# before-snapshots (full objects) and an authorization probe as each person who stays, every second, from here until the end of G
for u in u2 u4 u5; do K -n "$NS" get role "$(hex $u)" -o json --show-managed-fields > "$work/g-before-role-$u.json"; K -n "$NS" get rolebinding "$(hex $u)" -o json --show-managed-fields > "$work/g-before-rb-$u.json"; done
sar_loop() { # sar_loop <user-key>: the person's own right, read from their Role and RoleBinding, asked as that person every second
  local u="$1" h; h="$(hex $u)"
  local who verb res name
  who="$(jq -r '.subjects[0].name' "$work/g-before-rb-$u.json")"; verb="$(jq -r '.rules[0].verbs[0]' "$work/g-before-role-$u.json")"
  res="$(jq -r '.rules[0].resources[0]' "$work/g-before-role-$u.json")"; name="$(jq -r '.rules[0].resourceNames[0] // empty' "$work/g-before-role-$u.json")"
  : > "$work/sar-$u.log"
  while :; do
    a="$(K auth can-i "$verb" "$res${name:+/$name}" -n "$NS" --as "$who" 2>&1 | head -1)"
    echo "$SECONDS $a" >> "$work/sar-$u.log"; sleep 1
  done
}
sar_pids=""
for u in u2 u4 u5; do sar_loop "$u" & sar_pids="$sar_pids $!"; done
sleep 3
for u in u2 u4 u5; do grep -q " yes$" "$work/sar-$u.log" || die "G: the authorization probe as $u does not say yes before the update ($(head -2 "$work/sar-$u.log" | tr '\n' ' ')): it proves nothing"; done
ok "G: the authorization probe works: u2, u4 and u5 are each allowed their own layout right before the update"
declare -A uid0; for u in u2 u4 u5; do uid0[$u]="$(K -n "$NS" get role "$(hex $u)" -o jsonpath='{.metadata.uid}') $(K -n "$NS" get rolebinding "$(hex $u)" -o jsonpath='{.metadata.uid}')"; done
helm_new; T_UPD=$SECONDS
# What `helm upgrade` does for a policy that this chart no longer renders (a new access policy name): it is deleted; its objects stay.
if [ "$access_policy" != krateo-user-layouts-access ]; then deadline=$((SECONDS + 60)); until ! K get generatingpolicy krateo-user-layouts-access >/dev/null 2>&1; do [ "$SECONDS" -lt "$deadline" ] || die "helm upgrade did not remove the policy the new chart no longer renders"; sleep 2; done; fi
deadline=$((SECONDS + 120)); until [ "$(K get generatingpolicy "$access_policy" -o jsonpath='{.spec.evaluation.synchronize.enabled}')" = false ]; do sleep 2; [ "$SECONDS" -lt "$deadline" ] || die "the new access policy did not arrive"; done
ready "$access_policy"; sleep 20
mark u1; K -n "$NS" delete rolebinding "$H1" >/dev/null
t0=$SECONDS; back=no
while [ $((SECONDS - t0)) -lt 150 ]; do
  if K -n "$NS" get rolebinding "$H1" >/dev/null 2>&1; then back=yes; break; fi; sleep 1
done
if [ "$back" = no ]; then
  ok "U: after the update, access removed under the mark stays removed for 150 s"
else
  fact "U: the RoleBinding was present again after $((SECONDS - t0)) s"
  restart_deploy kyverno-background-controller
  K -n "$NS" delete rolebinding "$H1" >/dev/null; sleep 60
  K -n "$NS" get rolebinding "$H1" >/dev/null 2>&1 && fact "U: also after a restart of the background controller the RoleBinding is present" || fact "U: after a restart of the background controller the access stays removed"
  die "U: removed access did not stay removed after the update (see the FACT lines)"
fi
wait_access "$H1" 0 $((sweep_s * 3)) || die "U: u1's Role was not removed by the sweep ($(access_count "$H1") left)"
ok "U: u1 (mark): the Role goes at the next sweep, the access stays removed"
mark u3
wait_access "$H3" 0 $((sweep_s * 3)) || die "U: u3 (mark) kept $(access_count "$H3") of Role and RoleBinding after 3 sweeps"
ok "U: u3 (mark): Role and RoleBinding removed by the sweep"
stays_gone 90 "U" "$H1" "$H3"
[ "$(access_count "$H2")" = 2 ] && [ "$(cm_there "$H2")" = 1 ] && [ "$(data_hash "$H2")" = "$d2" ] || die "U: the control person lost something"
[ "$(cm_there "$H1")" = 1 ] && [ "$(cm_there "$H3")" = 1 ] && [ "$(data_hash "$H1")" = "$d1" ] && [ "$(data_hash "$H3")" = "$d3" ] || die "U: a layout ConfigMap of a person with no access was deleted or changed"
ok "U: the control person keeps everything; the layouts of u1 and u3 are byte-identical and their ConfigMaps still exist"
# G: the people who stay: never gone, same UID, from before the update until 10 minutes after it
while [ $((SECONDS - T_UPD)) -lt 600 ]; do sleep 5; done
sleep 5
python3 - "$work/watch-u.log" "$(hex u2)" "$(hex u4)" "$(hex u5)" <<'PY' || die "G: a person who stays lost or changed a Role or RoleBinding during the update (see the watch below)"
import json, sys, collections
log, stay = sys.argv[1], set(sys.argv[2:])
seen, bad = collections.defaultdict(set), []
n = 0
for line in open(log):
    try: e = json.loads(line)
    except ValueError: continue
    if e["n"] not in stay: continue
    n += 1
    seen[(e["k"], e["n"])].add(e["u"])
    if e["t"] == "DELETED": bad.append("DELETED " + e["k"] + "/" + e["n"])
for k, v in seen.items():
    if len(v) != 1: bad.append("UID changed " + str(k) + " " + str(sorted(v)))
if n == 0: bad.append("the watch recorded no event for the three people (the recorder is blind)")
if len(seen) != 6: bad.append("expected 6 watched objects, saw %d" % len(seen))
print("watch: %d events for the three people who stay, %d objects, %d problems" % (n, len(seen), len(bad)))
for b in bad: print("  " + b)
sys.exit(1 if bad else 0)
PY
for u in u2 u4 u5; do [ "$(K -n "$NS" get role "$(hex $u)" -o jsonpath='{.metadata.uid}') $(K -n "$NS" get rolebinding "$(hex $u)" -o jsonpath='{.metadata.uid}')" = "${uid0[$u]}" ] || die "G: $u's Role or RoleBinding has another UID"; done
for u in u2 u4 u5; do K -n "$NS" get role "$(hex $u)" -o json --show-managed-fields > "$work/g-after-role-$u.json"; K -n "$NS" get rolebinding "$(hex $u)" -o json --show-managed-fields > "$work/g-after-rb-$u.json"; done
kill $sar_pids 2>/dev/null || true; wait $sar_pids 2>/dev/null || true
python3 - "$work" <<'PY2' || die "G: a person who stays had a different Role or RoleBinding content, or was refused, during the update (see above)"
import json, sys
w = sys.argv[1]; bad = []
def load(f): return json.load(open(w + "/" + f))
for u in ("u2", "u4", "u5"):
    for kind, short, keys in (("Role", "role", ("rules",)), ("RoleBinding", "rb", ("roleRef", "subjects"))):
        b, a = load("g-before-%s-%s.json" % (short, u)), load("g-after-%s-%s.json" % (short, u))
        for k in keys:
            if b.get(k) != a.get(k): bad.append("%s %s: %s differs" % (u, kind, k))
        bm, am = b["metadata"], a["metadata"]
        if bm["uid"] != am["uid"]: bad.append("%s %s: uid differs" % (u, kind))
        ch = [k for k in sorted(set(bm) | set(am)) if k not in ("managedFields", "resourceVersion") and bm.get(k) != am.get(k)]
        mf = lambda m: sorted((e.get("manager", ""), e.get("operation", ""), e.get("time", "")) for e in m.get("managedFields", []))
        print("FACT: G(c) %s %s: resourceVersion %s -> %s; changed metadata fields: %s; managedFields before %s after %s" % (u, kind, bm["resourceVersion"], am["resourceVersion"], ch or "none", mf(bm), mf(am)))
        if ch and set(ch) - {"generation"}: bad.append("%s %s: metadata changed: %s" % (u, kind, ch))
    s = [l.split(None, 1) for l in open("%s/sar-%s.log" % (w, u)) if l.strip()]
    no = [x for x in s if len(x) < 2 or x[1].strip() != "yes"]
    print("FACT: G(d) %s: %d authorization probes during the update, %d refused or failed" % (u, len(s), len(no)))
    if len(s) < 30 or no: bad.append("%s: probes %d, refused %d %s" % (u, len(s), len(no), no[:3]))
for b in bad: print("  " + b)
sys.exit(1 if bad else 0)
PY2
ok "G: identity (same UID, no DELETED event), content (roleRef, subjects, rules, labels and annotations equal before and after) and no gap (every one-second authorization probe as u2, u4 and u5 said yes); the write that moved the resourceVersion, if any, is named in the FACT lines above"
ok "G: the three people who stay (u2, u4, u5): no DELETED event and one UID per object in the watch from before the update until $((SECONDS - T_UPD)) s after it; same UIDs at the end (so nothing is deleted when synchronize goes from on to off)"

}
step_N() {
# ================= N: the new chart, every source and every control =================
# m1 mark; h1 mark + RoleBinding removed by hand; l1 ledger entry; a1 administrator with a ledger entry; c1 control;
# s1 Secret deleted; r1 mark, then access back and a new sign-in
for u in m1 h1 l1 c1 s1 r1; do mkns "$u"; trigger "$u"; done
trigger a1 "/admins"
for u in m1 h1 l1 c1 s1 r1 a1; do wait_count "$(hex $u)" 3 120 || die "N: $u not generated"; write_layout "$(hex $u)" "{\\\"owner\\\":\\\"$u\\\"}"; done
declare -A dh; for u in m1 h1 l1 c1 s1 r1 a1; do dh[$u]="$(data_hash "$(hex $u)")"; done
sleep 20
T0=$SECONDS
mark m1; mark h1; mark r1
K -n "$NS" delete rolebinding "$(hex h1)" >/dev/null
ledger_set l1 "2026-12-24T00:00:00Z"; ledger_set a1 "2026-12-24T00:00:00Z"
K -n krateo-system delete secret s1-clientconfig >/dev/null
for u in m1 h1 l1 r1; do wait_access "$(hex $u)" 0 $((sweep_s * 3)) || die "N: $u still has $(access_count "$(hex $u)") of Role and RoleBinding after 3 sweeps"; done
ok "N: the mark (m1, h1, r1) and the ledger entry (l1): Role and RoleBinding gone within $((SECONDS - T0)) s (sweep interval ${sweep_s} s)"
wait_count "$(hex s1)" 0 $((sweep_s * 3)) || die "N: s1's objects ($(count "$(hex s1)") left) were not removed after the Secret was deleted"
ok "N: s1 (Secret deleted): Role, RoleBinding and ConfigMap all gone"
[ "$(count "$(hex a1)")" = 3 ] && [ "$(count "$(hex c1)")" = 3 ] || die "N: the administrator with a ledger entry, or the control, lost an object"
ok "N: a1 (administrator with a ledger entry) and c1 (control) keep all three objects"
# a new sign-in must create nothing for a person with no access; access removed by hand stays removed
signin m1; signin h1; signin l1
T1=$SECONDS
while [ $((SECONDS - T1)) -lt 300 ]; do
  if [ $((SECONDS - T1)) -gt 100 ] && [ -z "${resign:-}" ]; then signin m1; signin h1; signin l1; resign=1; fi
  for u in m1 h1 l1 r1; do [ "$(access_count "$(hex $u)")" = 0 ] || die "N: $u has its Role or RoleBinding back"; done
  sleep 5
done
ok "N: gone for 5 minutes and across two new sign-ins each (m1 and l1, and h1 whose RoleBinding was removed by hand)"
for u in m1 h1 l1 r1; do [ "$(cm_there "$(hex $u)")" = 1 ] && [ "$(data_hash "$(hex $u)")" = "${dh[$u]}" ] || die "N: $u's layout ConfigMap was deleted or changed"; done
for u in c1 a1; do [ "$(data_hash "$(hex $u)")" = "${dh[$u]}" ] || die "N: $u's layout changed"; done
ok "N: every saved layout is byte-identical and the ConfigMaps of the people with no access still exist"
# access back and a new sign-in
unmark r1; signin r1
wait_access "$(hex r1)" 2 120 || die "N: r1's Role and RoleBinding did not come back after access was restored and r1 signed in"
[ "$(data_hash "$(hex r1)")" = "${dh[r1]}" ] || die "N: r1's layout changed"
ok "N: r1: access back and a new sign-in: Role and RoleBinding are both there again, the layout is untouched"
# the ledger entry removed, a new sign-in
ledger_set l1 ""; signin l1
wait_access "$(hex l1)" 2 120 || die "N: l1's objects did not come back after the ledger entry was emptied and l1 signed in"
ok "N: l1: the ledger entry removed and a new sign-in: both there again"

}
step_P() {
# ================= P: the session Secret appears AFTER the mark (a sign-in that was already running) =================
# p1 carries the mark and p2 a ledger entry BEFORE their session Secret is created; p3 is the control (same Secret, no mark).
# Every Role and RoleBinding event in the namespace is watched, so "not even for a moment" is read from the events, not from the end state.
mkns p1; mkns p3; mark p1; ledger_set p2 "2026-12-24T00:00:00Z"
watch_to "$work/watch-p.log" 900 roles rolebindings configmaps
sleep 5; plant_check "$work/watch-p.log"
trigger p1; trigger p2; trigger p3
wait_access "$(hex p3)" 2 120 || die "P: the control p3 (same Secret, no mark) did not get Role and RoleBinding"
sleep 30
signin p1; signin p2; signin p3; sleep 20; signin p1; signin p2; sleep 40
for u in p1 p2; do
  if grep -q "\"n\":\"$(hex $u)\"" "$work/watch-p.log"; then echo "FAIL: P: an event for $u's objects:"; grep "$(hex $u)" "$work/watch-p.log"; exit 1; fi
done
ok "P: the mark (p1) and the ledger entry (p2) were set first, then the session Secret was created and updated 3 times: no Role, no RoleBinding and no ConfigMap event for them at any moment; the control p3 got both"

}
step_R() {
# ================= R: Kyverno's background controller restarted =================
declare -A ruid; for u in c1 a1; do ruid[$u]="$(K -n "$NS" get role "$(hex $u)" -o jsonpath='{.metadata.uid}') $(K -n "$NS" get rolebinding "$(hex $u)" -o jsonpath='{.metadata.uid}')"; done
restart_deploy kyverno-background-controller
sleep 60
for u in m1 h1 p1 p2; do [ "$(access_count "$(hex $u)")" = 0 ] || die "R: $u has Role or RoleBinding after a restart of the background controller"; done
restart_deploy kyverno-background-controller; signin m1; signin p1; signin h1
sleep 90
for u in m1 h1 p1 p2; do [ "$(access_count "$(hex $u)")" = 0 ] || die "R: $u has Role or RoleBinding after a restart with a Secret update right after it"; done
for u in c1 a1; do [ "$(K -n "$NS" get role "$(hex $u)" -o jsonpath='{.metadata.uid}') $(K -n "$NS" get rolebinding "$(hex $u)" -o jsonpath='{.metadata.uid}')" = "${ruid[$u]}" ] || die "R: $u (who stays) lost or changed a Role or RoleBinding"; done
ok "R: two restarts of the background controller with the mark and the ledger entry set, the second with a Secret update right after it: access that is removed stays removed; the people who stay (c1, a1) keep the same Role and RoleBinding UIDs"

}
step_E() {
# ================= E: who may edit =================
for u in c1; do
  for v in create patch update delete; do
    for r in roles rolebindings; do [ "$(K auth can-i "$v" "$r" -n "$NS" --as="$u" 2>/dev/null || true)" = no ] || die "E: the person $u may $v $r in $NS"; done
  done
  [ "$(K auth can-i delete "configmap/$(hex $u)" -n "$NS" --as="$u" 2>/dev/null || true)" = no ] || die "E: the person may delete their ConfigMap"
  [ "$(K auth can-i create configmaps -n "$NS" --as="$u" 2>/dev/null || true)" = no ] || die "E: the person may create ConfigMaps"
  [ "$(K auth can-i patch "configmap/$(hex $u)" -n "$NS" --as="$u" 2>/dev/null || true)" = yes ] || die "E: the person may not patch their own ConfigMap"
  [ "$(K auth can-i patch "configmap/$(hex m1)" -n "$NS" --as="$u" 2>/dev/null || true)" = no ] || die "E: the person may patch someone else's ConfigMap"
done
ok "E: a person may patch only their own ConfigMap: no create, update, patch or delete on Roles and RoleBindings, no delete or create of ConfigMaps, no other person's ConfigMap"

}
step_L() {
# ================= L: a missing ledger is "no entry" =================
K -n krateo-system delete configmap trial-ledger >/dev/null
mkns f1; trigger f1; wait_count "$(hex f1)" 3 120 || die "L: f1 not generated"
mark f1
wait_access "$(hex f1)" 0 $((sweep_s * 3)) || die "L: the mark alone does not remove f1's Role and RoleBinding when the ledger is missing"
[ "$(count "$(hex c1)")" = 3 ] || die "L: the control lost an object while the ledger is missing"
ok "L: with no ledger at all: the control keeps everything and the mark still removes (a missing ledger is no entry)"
K -n krateo-system create configmap trial-ledger --from-literal=placeholder=x >/dev/null

}
# can_wait <yes|no> <seconds>: the apiserver decides from a cache that follows a write a moment later, so ask once a second until it answers as
# expected, print how long that took, and judge only then (the end state asked for is the same)
can_wait() { local want="$1" t0=$SECONDS got=""; until [ "$got" = "$want" ]; do got="$(K auth can-i get secrets -n krateo-system --as="$sa" 2>/dev/null | head -1 | cut -d" " -f1 || true)"; [ "$got" = "$want" ] && break; [ $((SECONDS - t0)) -lt "$2" ] || return 1; sleep 1; done; echo "FACT: can-i get secrets as the cleanup controller: $want after $((SECONDS - t0)) s"; }
step_F() {
# ================= F: fail closed =================
mkns f2; trigger f2; wait_count "$(hex f2)" 3 120 || die "F: f2 not generated"
K -n krateo-system delete role krateo-user-layouts:kyverno-cleanup-trigger-read >/dev/null   # the one grant under test; nothing else is deleted by hand
can_wait no 30 || { echo "the apiserver says who allows it (a SubjectAccessReview names the binding):"; K create -o jsonpath='{.status.reason}{"\n"}' -f - <<SAR || true
{"apiVersion":"authorization.k8s.io/v1","kind":"SubjectAccessReview","spec":{"user":"$sa","resourceAttributes":{"namespace":"krateo-system","verb":"get","resource":"secrets"}}}
SAR
echo "everything the cleanup controller is bound to:"; K get rolebinding,clusterrolebinding -A -o json | jq -r --arg sa kyverno-cleanup-controller '.items[] | select(any(.subjects[]?; .name==$sa)) | .kind+" "+(.metadata.namespace // "")+"/"+.metadata.name+" -> "+.roleRef.name'; die "F: the Secret read was not removed"; }
mark f2
d0="$(denied)"; deadline=$((SECONDS + 200))
until [ "$(denied)" -gt "$d0" ]; do [ "$SECONDS" -lt "$deadline" ] || die "F: no sweep hit the forbidden Secret read within 200 s: the denied arm proved nothing"; sleep 3; done
sleep 5
[ "$(access_count "$(hex f2)")" = 2 ] || die "F: f2 (mark) lost its Role or RoleBinding while the trigger could not be read: a failed read deleted something"
ok "F: FAIL CLOSED: the Secret read (the trigger) is forbidden ($(denied) permission errors), f2 carries the mark and keeps its Role and RoleBinding (a failed read deletes nothing)"
helm_new
can_wait yes 30 || die "F: the Secret read was not restored within 30 s"
restart_deploy kyverno-cleanup-controller
wait_access "$(hex f2)" 0 $((sweep_s * 3)) || fact "F: after the read came back f2 was still not removed after 3 sweeps (a sweep may stop after a failed one; a cleanup controller restart was done)"
[ "$(access_count "$(hex f2)")" = 0 ] && ok "F: the Secret read restored and the cleanup controller restarted: f2's Role and RoleBinding are removed"

}
step_F_prepare() { if [ -n "${ONLY_F:-}" ]; then helm_old; ready krateo-user-layouts; ready krateo-user-layouts-access; fi; helm_new; ready krateo-user-layouts; ready "$access_policy"; }

[ -n "${ONLY_F:-}" ] || run_step U step_U
[ -n "${ONLY_F:-}" ] || run_step N step_N
[ -n "${ONLY_F:-}" ] || run_step P step_P
[ -n "${ONLY_F:-}" ] || run_step R step_R
[ -n "${ONLY_F:-}" ] || run_step E step_E
[ -n "${ONLY_F:-}" ] || run_step L step_L
run_step F-prepare step_F_prepare
run_step F step_F
total="$(wc -l < "$work/pass.count" 2>/dev/null | tr -d ' ')"
echo "# ${total:-0} passed; failed steps:${failed:- none}"
[ -z "$failed" ]
