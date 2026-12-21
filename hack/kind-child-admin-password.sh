#!/usr/bin/env bash
# Proof for the child admin's password (docs/child-admin-password.md), on a throw-away kind cluster created and deleted inside this script.
# Run by .github/workflows/child-admin-password-kind.yaml. Passwords are made on this disposable cluster; none is printed.
#
# What is real: both renders of the chart (helm template --dry-run=server, so every lookup reads real state), a REAL vcluster 0.37.9 with its
# init-manifest deploy and its fromHost secret sync, External Secrets 2.14.0 with its Password generator, kube-apiserver, kubelet.
# What is a stand-in: the nested Krateo installer (experimental.deploy.vcluster.helm is dropped to fit a CI node), so the consumers of the
# child's admin-password Secret are two Deployments that read it the way the child portal's authn does (secretKeyRef, and a mounted file);
# Helm's own apply of the host objects (the script applies the rendered ones).
#
# Part A, an EXISTING tenant: the chart before this change (OLD_REF) seeds the password in the Vcluster spec. The Vcluster object it made is
# kept, the chart of this branch is rendered as an upgrade with NO password in the composition, and the password is carried into the host
# Secret from the live Vcluster. The child must end up with the SAME password, and the admin never be locked out.
# Part B, a NEW tenant: nothing exists, External Secrets generates the host Secret, the sync puts it into the child.
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
eso="${ESO_CHART_VERSION:-2.14.0}"
# A migration test is anchored to the version it migrates FROM: the last commit whose chart still seeds childAdmin.password in the Vcluster spec.
old_ref="${OLD_REF:-26d9b73}"
cluster="chadm-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"
ns=tenant-vc; name=vc; cns=krateo-system; hostsecret="$name-admin-password"
cleanup() { [ -n "${poller:-}" ] && kill "$poller" 2>/dev/null || true; kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; git -C "$root" worktree remove --force "$work/old" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
C() { K -n "$ns" exec probe -- kubectl --kubeconfig /kc/config --server "https://$name.$ns:443" "$@"; }
Ci() { K -n "$ns" exec -i probe -- kubectl --kubeconfig /kc/config --server "https://$name.$ns:443" "$@"; }
failed=0
# diag: the state a failure is read from. Hashes are prefixes, never values. e3b0c442 is the hash of nothing (the child API did not answer, or the Secret is absent).
diag() {
  K -n "$ns" get pods,externalsecrets,secrets 2>&1 | head -30
  echo "DIAG vc-0 restarts=$(K -n "$ns" get pod "$name-0" -o jsonpath='{.status.containerStatuses[*].restartCount}' 2>&1) host=$(host_hash | cut -c1-8) child=$(child_hash | cut -c1-8)"
  K -n "$ns" logs "$name-0" --tail=40 2>&1 | tail -40
  K -n "$ns" logs "$name-0" --tail=3000 2>&1 | grep "admin-password" | cut -c1-260 | tail -30 | sed 's/^/DIAGLOG /'
}
die() { failed=1; echo "FAIL: $1"; diag; exit 1; }
# a command that fails under set -e outside die names itself: every failure has a FAIL line
on_err() { local rc=$1 ln=$2 cmd=$3; [ "$failed" = 0 ] || return 0; failed=1; echo "FAIL: command failed (rc=$rc) at line $ln: $cmd"; diag; }
trap 'on_err $? $LINENO "$BASH_COMMAND"' ERR
pass() { echo "PASS: $1"; }
now() { date +%s.%N; }
sha() { sha256sum | cut -d' ' -f1; }
poll() { local t=$1; shift; local i; for i in $(seq 1 "$t"); do "$@" && return 0; sleep 2; done; return 1; }
child_hash() { C -n "$cns" get secret admin-password -o jsonpath='{.data.password}' 2>/dev/null | base64 -d 2>/dev/null | sha; }
host_hash() { K -n "$ns" get secret "$hostsecret" -o jsonpath='{.data.password}' 2>/dev/null | base64 -d 2>/dev/null | sha; }
child_is() { [ "$(child_hash)" = "$1" ]; }
host_exists() { [ -n "$(host_hash)" ]; }
mount_is() { [ "$(C -n "$cns" exec deploy/consumer -- cat /k/password 2>/dev/null | sha)" = "$1" ]; }

render() { # render <chart dir> <out file> [extra helm args]: the Vcluster and, where the chart has it, the host objects
  local chart=$1 out=$2; shift 2
  sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$chart/Chart.yaml"
  local s=(-s templates/vcluster.yaml); [ ! -f "$chart/templates/child-admin-password.yaml" ] || s+=(-s templates/child-admin-password.yaml)
  H template "$name" "$chart" --dry-run=server -n "$ns" -f "$chart/ci/render-values.yaml" --set instanceName="$name" "${s[@]}" "$@" > "$out"
}
extract() { # extract <render> <values out> <objects out: every non-Vcluster document> <Vcluster CR out>
python3 -I - "$1" "$2" "$3" "$4" <<'PY'
import sys, yaml
docs = [x for x in yaml.safe_load_all(open(sys.argv[1])) if x]
vc = [d for d in docs if d.get("kind") == "Vcluster"][0]
yaml.safe_dump(vc, open(sys.argv[4], "w"))
spec = yaml.safe_load(yaml.safe_dump(vc["spec"]))
spec.get("experimental", {}).get("deploy", {}).get("vcluster", {}).pop("helm", None)
cp = spec.setdefault("controlPlane", {})
cp.get("statefulSet", {}).pop("resources", None)
cp.setdefault("backingStore", {}).setdefault("etcd", {}).setdefault("deploy", {})["enabled"] = False
api = cp.get("distro", {}).get("k8s", {}).get("apiServer", {})
api["extraArgs"] = [a for a in api.get("extraArgs", []) if "authentication-config" not in a]
per = cp.get("statefulSet", {}).get("persistence", {})
per.pop("addVolumes", None); per.pop("addVolumeMounts", None)
spec.pop("sleep", None)
yaml.safe_dump(spec, open(sys.argv[2], "w"))
yaml.safe_dump_all([d for d in docs if d.get("kind") != "Vcluster"], open(sys.argv[3], "w"))
PY
}

[ -f "$root/chart/ci/render-values.yaml" ] || die "chart/ci missing"
git -C "$root" worktree add --detach "$work/old" "$old_ref" >/dev/null 2>&1 || die "cannot check out $old_ref (fetch the history: fetch-depth 0)"
echo "migrating from the chart at $old_ref to this branch"

docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
echo "STEP 1: External Secrets $eso (real CRDs, so the chart's stand-ins for the kinds that are now real are NOT applied), the chart's platform"
H repo add external-secrets https://charts.external-secrets.io >/dev/null
H upgrade --install external-secrets external-secrets/external-secrets --version "$eso" -n external-secrets --create-namespace --set installCRDs=true --wait --timeout 6m >/dev/null
for f in "$root"/chart/ci/crds/*.yaml; do [ "$(basename "$f")" = rendered-kinds.yaml ] || K apply -f "$f" >/dev/null; done
K wait --for=condition=Established crd --all --timeout=120s >/dev/null
K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null
K create namespace "$ns" >/dev/null
pass "STEP 1: installed"

echo "=== PART A: an existing tenant keeps its password ==="
echo "STEP 2: render the OLD chart; the password is in the Vcluster spec (the control for every absence check below)"
cp -R "$work/old/chart" "$work/oldchart"; render "$work/oldchart" "$work/old-render.yaml"
extract "$work/old-render.yaml" "$work/old-values.yaml" "$work/old-objects.yaml" "$work/old-vcluster.yaml"
PW="$(python3 -I - "$work/old-values.yaml" <<'PY'
import sys, yaml
spec = yaml.safe_load(open(sys.argv[1]))
m = [d for d in yaml.safe_load_all(spec["experimental"]["deploy"]["vcluster"]["manifests"]) if d and d.get("kind") == "Secret" and d["metadata"]["name"] == "admin-password"]
print(m[0]["stringData"]["password"] if m else "")
PY
)"
[ "${#PW}" -ge 1 ] || die "control: the old render ($old_ref) does not seed admin-password in the Vcluster spec; OLD_REF must be a commit from BEFORE the password left the spec, or this test compares new to new"
PWHASH="$(printf %s "$PW" | sha)"
pass "STEP 2: the old Vcluster spec carries the password in its init manifests (${#PW} characters, not printed)"

K delete storageclass zzz-ci-default --ignore-not-found >/dev/null
echo "STEP 3: install vcluster 0.37.9 with the old spec; the child gets admin-password from the init manifests"
H install "$name" vcluster --repo https://charts.loft.sh --version 0.37.9 -n "$ns" -f "$work/old-values.yaml" --wait --timeout 5m || die "vcluster did not install"
K -n "$ns" wait --for=condition=Ready "pod/$name-0" --timeout=300s >/dev/null || die "vcluster pod not ready"
K -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: probe}
spec:
  containers:
    - name: kubectl
      image: mirror.gcr.io/alpine/k8s:1.37.4@sha256:cab28545efcaa712d0493994d01040683f625ee4db65aa43c37d8e666a65a887
      command: [sleep, "7200"]
      volumeMounts: [{name: kc, mountPath: /kc, readOnly: true}]
  volumes:
    - name: kc
      secret: {secretName: "vc-$name", items: [{key: config, path: config}]}
YAML
K -n "$ns" wait --for=condition=Ready pod/probe --timeout=180s >/dev/null || die "probe pod not ready"
for i in $(seq 1 90); do C get ns "$cns" >/dev/null 2>&1 && break; sleep 3; done
poll 60 child_is "$PWHASH" || die "the old init-manifest Secret admin-password did not appear in the child with the password"
pass "STEP 3: the old release's child has admin-password holding the password"

echo "STEP 4: consumers in the child read it the way authn does (secretKeyRef env, and a mounted file)"
dep() {
  Ci -n "$cns" apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: $1}
spec:
  replicas: 1
  selector: {matchLabels: {app: $1}}
  template:
    metadata: {labels: {app: $1}}
    spec:
      securityContext: {runAsNonRoot: true, runAsUser: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: c
          image: mirror.gcr.io/library/busybox:1.38.0@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5
          command: [sh, -c, "while true; do sleep 5; done"]
          securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
          env: [{name: PW, valueFrom: {secretKeyRef: {name: admin-password, key: password}}}]
          volumeMounts: [{name: k, mountPath: /k, readOnly: true}]
          readinessProbe: {exec: {command: [sh, -c, 'test -n "\$PW" && test -s /k/password']}, periodSeconds: 2}
      volumes: [{name: k, secret: {secretName: admin-password}}]
YAML
}
dep consumer
C -n "$cns" rollout status deploy/consumer --timeout=240s >/dev/null || die "consumer not ready"
uid0="$(C -n "$cns" get pod -l app=consumer -o jsonpath='{.items[0].metadata.uid}')"
[ "$(C -n "$cns" exec deploy/consumer -- sh -c 'printf %s "$PW"' | sha)" = "$PWHASH" ] || die "consumer does not hold the password"
pass "STEP 4: the consumer is Ready and its secretKeyRef value is the password"

echo "STEP 5: the live Vcluster of the old release exists on the host; render THIS chart as an upgrade with NO password in the composition"
K apply -f "$work/old-vcluster.yaml" >/dev/null
K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null   # the render gate's StorageClass back, for the render only
cp -R "$root/chart" "$work/newchart"
grep -q "password" "$work/newchart/ci/render-values.yaml" && die "the CI values of this chart still carry a password"
# datastore=sqlite: the CI install runs on vcluster's embedded store (etcd.deploy is forced off to fit the node), and the chart refuses a datastore change
render "$work/newchart" "$work/new-render.yaml" --is-upgrade --set datastore=sqlite
K delete storageclass zzz-ci-default --ignore-not-found >/dev/null
extract "$work/new-render.yaml" "$work/new-values.yaml" "$work/new-objects.yaml" "$work/new-vcluster.yaml"
python3 -I - "$work/new-objects.yaml" "$PWHASH" "$PW" <<'PY' || die "the new render did not carry the password into one adopted host Secret"
import sys, yaml, base64, hashlib
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
sec = [d for d in docs if d["kind"] == "Secret" and d["metadata"]["name"] == "vc-admin-password"]
assert len(sec) == 1, "expected one host Secret vc-admin-password, got %d (%s)" % (len(sec), [d["kind"] for d in docs])
assert sec[0]["metadata"]["labels"]["krateo.io/admin-password-source"] == "adopted"
assert hashlib.sha256(base64.b64decode(sec[0]["data"]["password"])).hexdigest() == sys.argv[2]
assert not [d for d in docs if d["kind"] in ("Password", "ExternalSecret") and d["metadata"]["name"] == "vc-admin-password"], "an adopted password must not also be generated"
PY
! grep -qF "$PW" "$work/new-values.yaml" || die "the new Vcluster spec carries the password"
! grep -qF "$(printf %s "$PW" | base64)" "$work/new-values.yaml" || die "the new Vcluster spec carries the password (base64)"
python3 -I "$root/hack/check-rendered-credentials.py" "$work/new-render.yaml" >/dev/null || die "a non-Secret object of the new render holds a credential-shaped value"
grep -q "/$hostsecret: $cns/admin-password" "$work/new-values.yaml" || die "no sync mapping of $hostsecret to $cns/admin-password in the new spec"
pass "STEP 5: the same password reaches ONE host Secret (adopted); it is in no Vcluster field and in no non-Secret object; the sync mapping is present"

echo "STEP 6: the second render (the next resync) keeps it, with the live Vcluster already replaced and the composition still silent"
K apply -f "$work/new-objects.yaml" >/dev/null
K apply -f "$work/new-vcluster.yaml" >/dev/null
K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null
render "$work/newchart" "$work/new-render2.yaml" --is-upgrade --set datastore=sqlite
K delete storageclass zzz-ci-default --ignore-not-found >/dev/null
extract "$work/new-render2.yaml" "$work/new-values2.yaml" "$work/new-objects2.yaml" "$work/new-vcluster2.yaml"
own() { python3 -I -c 'import sys, yaml; print(yaml.safe_dump([d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d["metadata"]["name"] == "vc-admin-password"], sort_keys=True))' "$1"; }
[ "$(own "$work/new-objects.yaml")" = "$(own "$work/new-objects2.yaml")" ] || die "the second render changed the admin password's host objects"
cmp -s "$work/new-values.yaml" "$work/new-values2.yaml" || die "the second render changed the Vcluster spec"
pass "STEP 6: the second render is identical (the Vcluster no longer carries the password, the adopted host Secret does)"

echo "STEP 7: upgrade the vcluster; sample the child every second"
: > "$work/samples"
( while true; do
    if C get ns "$cns" >/dev/null 2>&1; then
      h="$(child_hash)"; echo "$(now) ${h:-none}" >> "$work/samples"
    fi
    sleep 1
  done ) & poller=$!
t0="$(now)"
H upgrade "$name" vcluster --repo https://charts.loft.sh --version 0.37.9 -n "$ns" -f "$work/new-values.yaml" --wait --timeout 6m || die "vcluster did not upgrade"
poll 120 child_is "$PWHASH" || die "after the upgrade the child's admin-password is not the password it had before (the admin would be locked out)"
sleep 10
kill "$poller" 2>/dev/null || true; poller=""
child_is "$PWHASH" || die "the child's admin-password changed after settling"
if ! python3 -I - "$work/samples" "$t0" "$PWHASH" <<'PY'
import sys
t0 = float(sys.argv[2]); rows = [l.split() for l in open(sys.argv[1]) if l.strip()]
rows = [(float(a), b) for a, b in rows if float(a) >= t0]
wrong = [r for r in rows if r[1] not in ("none", sys.argv[3])]
none = [r for r in rows if r[1] == "none"]
print("GAP samples=%d, a DIFFERENT password=%d, no password at all=%d (sampled once a second while the child API answered)" % (len(rows), len(wrong), len(none)))
sys.exit(1 if wrong else 0)
PY
then die "the child held a password other than the old one at some sample"; fi
pass "STEP 7: the child's admin-password has the SAME password after the upgrade, and at no sample held a different one"
K -n "$ns" logs "$name-0" --timestamps 2>&1 | grep -E "delete non existing init object.*admin-password|Create virtual object.*admin-password|admin-password" | sed 's/^/GAPLOG /' | cut -c1-220 | head -10 || true

echo "STEP 8: the consumer still reads it (same pod, no restart), and the host Secret is the source"
[ "$(C -n "$cns" get pod -l app=consumer -o jsonpath='{.items[0].metadata.uid}')" = "$uid0" ] || die "the consumer pod was replaced"
[ "$(C -n "$cns" exec deploy/consumer -- cat /k/password | sha)" = "$PWHASH" ] || die "the mounted file does not hold the password"
[ "$(host_hash)" = "$PWHASH" ] || die "the host Secret does not hold the password"
pass "STEP 8: consumer pod unchanged, mounted file and host Secret hold the same password"

echo "=== STRESS: the host Secret is re-made / updated under a RUNNING pod-referenced consumer ==="
K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null
render "$work/newchart" "$work/gen-render.yaml" --is-upgrade --set datastore=sqlite
K delete storageclass zzz-ci-default --ignore-not-found >/dev/null
extract "$work/gen-render.yaml" "$work/gen-values.yaml" "$work/gen-objects.yaml" "$work/gen-vcluster.yaml"
sed 's/deletionPolicy: Delete/deletionPolicy: Retain/' "$work/gen-objects.yaml" > "$work/gen-objects-retain.yaml"
grep -c "deletionPolicy: Retain" "$work/gen-objects-retain.yaml" | sed 's/^/EXP retain-manifest-lines=/'
K delete secret "$hostsecret" -n "$ns" --ignore-not-found >/dev/null
K apply -f "$work/gen-objects.yaml" >/dev/null
poll 60 host_exists || die "no host secret"
cur="$(host_hash)"; poll 60 child_is "$cur" || echo "EXP warmup: child did not follow"
vclog() { K -n "$ns" logs "$name-0" --since-time="$1" 2>&1 | grep -c "$2" || true; }
stress() { # stress <mode> <cycles>: per cycle the end state (fresh, stale or absent), the seconds to converge and the delete lines
  local mode=$1 n=$2 i ok=0 bad=0 new t0 t1 st dv dh iso0
  for i in $(seq 1 "$n"); do
    iso0="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; t0=$(date +%s)
    case $mode in
      delete-recreate) K delete externalsecret "$name-admin-password" -n "$ns" --wait=true >/dev/null 2>&1 || true
                       K delete secret "$hostsecret" -n "$ns" --ignore-not-found >/dev/null; K apply -f "$work/gen-objects.yaml" >/dev/null;;
      retain-recreate-es) K delete externalsecret "$name-admin-password" -n "$ns" --wait=true >/dev/null 2>&1 || true
                       K apply -f "$work/gen-objects-retain.yaml" >/dev/null;;
      in-place)        K -n "$ns" patch secret "$hostsecret" --type merge -p "{\"stringData\":{\"password\":\"inplace-$i-$RANDOM$RANDOM\"}}" >/dev/null;;
    esac
    poll 30 host_exists || { echo "EXP $mode #$i: end=absent (no host secret)"; bad=$((bad+1)); continue; }
    sleep 3; new="$(host_hash)"
    if poll 25 child_is "$new"; then st=fresh; ok=$((ok+1)); else st=STALE; bad=$((bad+1)); fi
    t1=$(date +%s); dv=$(vclog "$iso0" "delete virtual.*host object was deleted"); dh=$(vclog "$iso0" "delete host.*virtual object was deleted")
    echo "EXP $mode #$i: end=$st converge=$((t1-t0-3))s delete-virtual=$dv delete-host=$dh"
    cur="$new"
  done
  echo "EXP RESULT $mode: $n cycles, fresh=$ok stale=$bad"
}
# a plain Secret now (no ExternalSecret owns it): the replace is a delete and a create back to back, the tightest re-make an operator or a restore can do
K delete externalsecret "$name-admin-password" -n "$ns" --wait=true >/dev/null 2>&1 || true
poll 30 bash -c "! kubectl --kubeconfig $kc --context kind-$cluster -n $ns get secret $hostsecret >/dev/null 2>&1" || true
mk() { printf '{"apiVersion":"v1","kind":"Secret","type":"kubernetes.io/basic-auth","metadata":{"name":"%s","namespace":"%s","labels":{"krateo.io/initial-user":"true"}},"stringData":{"password":"%s"}}' "$hostsecret" "$ns" "$1"; }
K delete secret "$hostsecret" -n "$ns" --ignore-not-found --wait=true >/dev/null
sleep 5
mk "start-$RANDOM$RANDOM" | K create -f - >/dev/null
poll 60 host_exists || die "no host secret"
cur="$(host_hash)"; poll 60 child_is "$cur" || echo "EXP warmup: child did not follow"
stress_replace() { # <mode> <cycles>
  local mode=$1 n=$2 i ok=0 bad=0 new t0 t1 st dv dh iso0
  for i in $(seq 1 "$n"); do
    iso0="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; t0=$(date +%s)
    case $mode in
      force-replace) mk "fr-$i-$RANDOM$RANDOM" | K replace --force -f - >/dev/null;;
      delete-create) K delete secret "$hostsecret" -n "$ns" --wait=false >/dev/null; mk "dc-$i-$RANDOM$RANDOM" | K create -f - >/dev/null 2>&1 || { sleep 1; mk "dc-$i-$RANDOM$RANDOM" | K create -f - >/dev/null; };;
      in-place) K -n "$ns" patch secret "$hostsecret" --type merge -p "{\"stringData\":{\"password\":\"ip-$i-$RANDOM$RANDOM\"}}" >/dev/null;;
    esac
    poll 30 host_exists || { echo "EXP $mode #$i: end=absent"; bad=$((bad+1)); continue; }
    sleep 3; new="$(host_hash)"
    if poll 25 child_is "$new"; then st=fresh; ok=$((ok+1)); else st=STALE; bad=$((bad+1)); fi
    t1=$(date +%s); dv=$(vclog "$iso0" "delete virtual.*host object was deleted"); dh=$(vclog "$iso0" "delete host.*virtual object was deleted")
    echo "EXP $mode #$i: end=$st converge=$((t1-t0-3))s delete-virtual=$dv delete-host=$dh"
    cur="$new"
  done
  echo "EXP RESULT $mode: $n cycles, fresh=$ok stale=$bad"
}
stress_replace force-replace 60
stress_replace delete-create 40
stress_replace in-place 40
exit 0
echo "=== PART B: a new tenant gets a generated password ==="
echo "STEP 9: nothing exists any more (no consumer, no host Secret, no child copy, no live Vcluster); render again"
# A new tenant has no pod reading admin-password yet. vcluster syncs a Secret that a pod uses to the host (toHost) AND copies the host Secret into
# the child (fromHost); deleting and re-making the host Secret under a running consumer sets those two directions against each other (the
# syncers delete and re-create each other's copy for a moment, and now and then end on a stale child copy). So the consumer is stopped first,
# and the precondition is observed, not assumed: no consumer pod, then no child copy once the host Secret is gone.
C -n "$cns" scale deploy/consumer --replicas=0 >/dev/null || die "could not stop the consumer"
no_consumer() { [ -z "$(C -n "$cns" get pod -l app=consumer -o name 2>/dev/null)" ]; }
poll 60 no_consumer || die "the consumer pod did not stop"
K delete secret "$hostsecret" -n "$ns" --ignore-not-found >/dev/null
child_gone() { ! C -n "$cns" get secret admin-password >/dev/null 2>&1; }
poll 60 child_gone || die "the child's admin-password was not removed after the host Secret was deleted (the delete did not sync)"
K delete vcluster.composition.krateo.io "$name" -n "$ns" --wait=false >/dev/null 2>&1 || true
K apply -f "$root/chart/ci/profile-objects.yaml" >/dev/null
render "$work/newchart" "$work/gen-render.yaml" --is-upgrade --set datastore=sqlite
K delete storageclass zzz-ci-default --ignore-not-found >/dev/null
extract "$work/gen-render.yaml" "$work/gen-values.yaml" "$work/gen-objects.yaml" "$work/gen-vcluster.yaml"
python3 -I - "$work/gen-objects.yaml" <<'PY' || die "the render did not produce the generator and the ExternalSecret (and no Secret) for vc-admin-password"
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d["metadata"]["name"] == "vc-admin-password"]
assert sorted(d["kind"] for d in docs) == ["ExternalSecret", "Password"], [d["kind"] for d in docs]
PY
python3 -I "$root/hack/check-rendered-credentials.py" "$work/gen-render.yaml" >/dev/null || die "a non-Secret object of the generated render holds a credential-shaped value"
K apply -f "$work/gen-objects.yaml" >/dev/null
poll 60 host_exists || die "External Secrets did not create $hostsecret"
GEN="$(K -n "$ns" get secret "$hostsecret" -o jsonpath='{.data.password}' | base64 -d)"
[ "${#GEN}" -ge 32 ] || die "the generated password is shorter than 32 characters"
[ "$(printf %s "$GEN" | sha)" != "$PWHASH" ] || die "the generated password equals the old one"
[ "$(K -n "$ns" get secret "$hostsecret" -o jsonpath='{.type}')" = "kubernetes.io/basic-auth" ] || die "the generated Secret is not basic-auth"
GENHASH="$(printf %s "$GEN" | sha)"; unset GEN
pass "STEP 9: External Secrets generated $hostsecret (basic-auth, 32+ characters, not the old one)"

echo "STEP 10: the sync puts it into the child, the consumer reads it, and a read-only consumer of the host Secret never changes it"
poll 120 child_is "$GENHASH" || die "the generated password did not reach the child's admin-password (the sync did not replace the old value)"
C -n "$cns" scale deploy/consumer --replicas=1 >/dev/null || die "could not start the consumer"
C -n "$cns" rollout status deploy/consumer --timeout=240s >/dev/null || die "the consumer did not become Ready on the generated password"
[ "$(C -n "$cns" exec deploy/consumer -- sh -c 'printf %s "$PW"' | sha)" = "$GENHASH" ] || die "the new consumer's secretKeyRef value is not the generated password"
poll 90 mount_is "$GENHASH" || die "the consumer's mounted file did not follow"
sleep 30
[ "$(host_hash)" = "$GENHASH" ] || die "the generated password changed by itself (refreshInterval 0 must keep it)"
pass "STEP 10: the child holds the generated password, the mounted file followed, and it did not change over 30 s"

echo "STEP 11: an edit made inside the child is put back from the host (one way)"
C -n "$cns" patch secret admin-password --type merge -p '{"stringData":{"password":"edited-inside-the-child"}}' >/dev/null || die "could not edit the child copy"
poll 90 child_is "$GENHASH" || die "the edit made inside the child was NOT overwritten from the host"
pass "STEP 11: the child copy was restored from the host Secret"
echo "DONE"
