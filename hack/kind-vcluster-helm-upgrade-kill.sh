#!/usr/bin/env bash
# Proof of what happens when a child's control-plane pod is killed WHILE vcluster's own helm deploy is upgrading the child installer
# (experimental.deploy.vcluster.helm[], the mechanism chart/templates/vcluster.yaml uses for the installer entry). Run by
# .github/workflows/vcluster-helm-upgrade-kill-kind.yaml on a throw-away kind cluster created and deleted inside this script.
#
# What is real: vcluster 0.36.0 (loft chart from charts.loft.sh, the version the platform pins) with the k8s distro and the default SQLite
# store on a PVC, its deploy controller (pkg/controllers/deploy) and the helm binary in its image, a StatefulSet restart, Helm's release
# records inside the child. What is a stand-in: the installer chart is a small chart `probe` served from an in-cluster HTTP chart repository.
# probe 1.0.0 is one ConfigMap; probe 2.0.0 adds a pre-upgrade hook Job that sleeps HOOK_SECONDS, so the upgrade is slow and its window is
# observable (the release is `pending-upgrade` while the hook runs).
#
# Two scenarios, in two fresh vclusters, each moving the deploy entry from probe 1.0.0 to 2.0.0 by a helm upgrade of the vcluster release
# (the same config change a selfservice roll makes):
#   control  no kill: the release must reach `deployed` at probe 2.0.0 and its history holds no rollback.
#   kill     the control-plane pod is deleted while the release is `pending-upgrade`: after the restart the release must reach `deployed`
#            at probe 2.0.0 within RECOVER_MINUTES, and `helm history` must show the rollback and the second upgrade. If it stays
#            pending-upgrade (or failed), the script prints the evidence and fails: that is the finding, not something to paper over.
set -euo pipefail
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.36.4@sha256:099e049362a1526b2db71494e1947aae99bd16290d7c895f2b7ea312e3cbfaed}"
vc_version="${VCLUSTER_CHART_VERSION:-0.36.0}"
hook_seconds="${HOOK_SECONDS:-60}"
recover_minutes="${RECOVER_MINUTES:-12}"
only="${SCENARIOS:-control kill}"
cluster="vchk-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"
busybox="mirror.gcr.io/library/busybox:1.37@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028"
tools="mirror.gcr.io/alpine/k8s:1.36.5@sha256:094adf64cdc4827377cdbe7ea5747472ce115f9fbc64a4e35970ec66777f9a00"
repo_url="http://charts.charts.svc.cluster.local:8080"
cns=krateo-system; rel=probe
cleanup() { kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
pass() { echo "PASS: $1"; }
die() { echo "FAIL: $1"; exit 1; }

# in-child helm, run from a probe pod on the HOST (it survives the control-plane restarts), through the child's Service.
ns=""; name=vc
HC() { K -n "$ns" exec probe -- env HOME=/tmp helm --kubeconfig /kc/config --kube-apiserver "https://$name.$ns:443" -n "$cns" "$@"; }
# Both come from the LAST revision of `helm history -o json` (fields status and chart), which is what a pending release shows too.
status() { HC history "$rel" --max 20 -o json 2>/dev/null | jq -r '.[-1].status' 2>/dev/null || true; }
chart_of() { HC history "$rel" --max 20 -o json 2>/dev/null | jq -r '.[-1].chart' 2>/dev/null || true; }
history() { HC history "$rel" --max 20 2>&1 || true; }
poll() { local t=$1; shift; local i; for i in $(seq 1 "$t"); do "$@" && return 0; sleep 2; done; return 1; }
is_status() { [ "$(status)" = "$1" ]; }
deployed_at_1() { [ "$(status)" = deployed ] && [ "$(chart_of)" = "$rel-1.0.0" ]; }
deployed_at_2() { [ "$(status)" = deployed ] && [ "$(chart_of)" = "$rel-2.0.0" ]; }

echo "STEP 0: build the two versions of the stand-in installer chart and serve them"
for v in 1.0.0 2.0.0; do
  d="$work/src/$rel-$v"; mkdir -p "$d/templates"
  printf 'apiVersion: v2\nname: %s\nversion: %s\ndescription: stand-in for the child installer\n' "$rel" "$v" > "$d/Chart.yaml"
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: probe-version\ndata:\n  version: "%s"\n' "$v" > "$d/templates/cm.yaml"
done
cat > "$work/src/$rel-2.0.0/templates/hook.yaml" <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: probe-slow-hook
  annotations:
    "helm.sh/hook": pre-upgrade
    "helm.sh/hook-delete-policy": before-hook-creation,hook-succeeded
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: sleep
          image: $busybox
          command: [sleep, "$hook_seconds"]
YAML
mkdir -p "$work/repo"
for v in 1.0.0 2.0.0; do helm package "$work/src/$rel-$v" -d "$work/repo" >/dev/null; done
helm repo index "$work/repo" --url "$repo_url"

docker pull -q "$node_image" >/dev/null
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 120s
K create namespace charts >/dev/null
K -n charts create configmap repo --from-file="$work/repo" >/dev/null
K -n charts apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: charts}
spec:
  replicas: 1
  selector: {matchLabels: {app: charts}}
  template:
    metadata: {labels: {app: charts}}
    spec:
      containers:
        - name: httpd
          image: $busybox
          command: [httpd, -f, -p, "8080", -h, /www]
          volumeMounts: [{name: repo, mountPath: /www, readOnly: true}]
      volumes: [{name: repo, configMap: {name: repo}}]
---
apiVersion: v1
kind: Service
metadata: {name: charts}
spec:
  selector: {app: charts}
  ports: [{port: 8080, targetPort: 8080}]
YAML
K -n charts rollout status deploy/charts --timeout=180s >/dev/null || die "chart repository not ready"
pass "STEP 0: kind cluster up, chart repository serving probe 1.0.0 and 2.0.0 (hook sleeps ${hook_seconds}s in 2.0.0)"

values() { # values <probe version>: the vcluster values, as the chart builds them for the installer entry
cat <<YAML
controlPlane:
  statefulSet:
    persistence:
      volumeClaim: {enabled: true}
    resources:
      requests: {cpu: 100m, memory: 256Mi}
experimental:
  deploy:
    vcluster:
      helm:
        - chart: {name: $rel, repo: "$repo_url", version: "$1"}
          release: {name: $rel, namespace: $cns}
          timeout: 10m
YAML
}

pod_uid() { K -n "$ns" get pod "$name-0" -o jsonpath='{.metadata.uid}' 2>/dev/null || true; }

scenario() { # scenario <control|kill>
  local sc=$1; ns="tenant-$sc"
  echo "=== SCENARIO $sc ==="
  K create namespace "$ns" >/dev/null
  values 1.0.0 > "$work/v1.yaml"; values 2.0.0 > "$work/v2.yaml"
  H install "$name" vcluster --repo https://charts.loft.sh --version "$vc_version" -n "$ns" -f "$work/v1.yaml" --wait --timeout 6m >/dev/null || die "$sc: vcluster did not install"
  K -n "$ns" wait --for=condition=Ready "pod/$name-0" --timeout=300s >/dev/null || die "$sc: vcluster pod not ready"
  K -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: probe}
spec:
  containers:
    - name: tools
      image: $tools
      command: [sleep, "7200"]
      volumeMounts: [{name: kc, mountPath: /kc, readOnly: true}]
  volumes:
    - name: kc
      secret: {secretName: "vc-$name", items: [{key: config, path: config}]}
YAML
  K -n "$ns" wait --for=condition=Ready pod/probe --timeout=180s >/dev/null || die "$sc: probe pod not ready"
  poll 150 deployed_at_1 || { history; echo "raw history: $(HC history "$rel" -o json 2>&1 | head -c 600)"; die "$sc: probe 1.0.0 did not reach deployed in the child"; }
  pass "$sc: the child's installer stand-in is deployed at probe 1.0.0"

  echo "$sc: move the deploy entry 1.0.0 -> 2.0.0 (helm upgrade of the vcluster release; the config hash changes, so the control plane restarts)"
  H upgrade "$name" vcluster --repo https://charts.loft.sh --version "$vc_version" -n "$ns" -f "$work/v2.yaml" >/dev/null || die "$sc: vcluster upgrade failed"
  poll 240 is_status pending-upgrade || { history; K -n "$ns" logs "$name-0" --tail=60 || true; die "$sc: the release never reached pending-upgrade (the slow hook did not hold the upgrade open)"; }
  pass "$sc: the release is pending-upgrade while the pre-upgrade hook runs"
  K -n "$ns" logs "$name-0" 2>&1 | grep -iE "Upgrading release|successfully upgraded|unable to upgrade|rolling back|another operation|Error deploying" | sed 's/^/  vcluster log before: /' || true
  local first_uid; first_uid="$(pod_uid)"
  # A kill outside the upgrade proves nothing: read the status again immediately before the delete and refuse to go on if it moved.
  [ "$sc" != kill ] || [ "$(status)" = pending-upgrade ] || { history; die "INCONCLUSIVE kill: the release was not pending-upgrade at the moment of the kill (status $(status)); the kill would land outside the upgrade"; }

  if [ "$sc" = kill ]; then
    echo "$sc: deleting the control-plane pod $name-0 mid-upgrade"
    echo "$sc: release status at the kill: $(status)"
    K -n "$ns" delete pod "$name-0" --wait=false >/dev/null
    local i; for i in $(seq 1 90); do [ -n "$(pod_uid)" ] && [ "$(pod_uid)" != "$first_uid" ] && break; sleep 2; done
    [ "$(pod_uid)" != "$first_uid" ] || die "$sc: the control-plane pod was not replaced"
    K -n "$ns" wait --for=condition=Ready "pod/$name-0" --timeout=300s >/dev/null || die "$sc: replacement control plane not ready"
    pass "$sc: the control plane restarted (new pod UID)"
  fi

  local deadline=$(( $(date +%s) + recover_minutes * 60 )) last="" s
  while [ "$(date +%s)" -lt "$deadline" ]; do
    deployed_at_2 && break
    s="$(status)"; [ "$s" = "$last" ] || { echo "  $(date +%T) release status: ${s:-unreachable}"; last="$s"; }
    sleep 5
  done
  echo "--- helm history ($sc) ---"; history
  echo "--- vcluster log, deploy lines ($sc) ---"
  K -n "$ns" logs "$name-0" 2>&1 | grep -iE "Upgrading release|successfully upgraded|unable to upgrade|rolling back|rolled back|another operation|Error deploying|release stuck" | tail -20 || true
  if ! deployed_at_2; then
    echo "--- STUCK: status=$(status) chart=$(chart_of) after ${recover_minutes} minutes ---"
    K -n "$ns" logs "$name-0" --tail=80 2>&1 | tail -80
    die "$sc: the installer release did NOT reach deployed at 2.0.0 within ${recover_minutes} minutes"
  fi
  pass "$sc: the release is deployed at probe 2.0.0"
  [ "$(HC history "$rel" -o json | jq -r '.[-1].chart')" = "$rel-2.0.0" ] || die "$sc: last revision is not probe-2.0.0"
  if [ "$sc" = control ]; then
    HC history "$rel" -o json | jq -e 'map(.description)|any(test("Rollback"))|not' >/dev/null || die "control: history holds a rollback without a kill"
    pass "control: no rollback in the history (install, upgrade)"
  else
    HC history "$rel" -o json | jq -e 'map(.description)|any(test("Rollback to"))' >/dev/null || die "kill: no rollback in the history; the recovery was not the rollback-then-upgrade path"
    HC history "$rel" -o json | jq -e '.[-1].description|test("Upgrade complete")' >/dev/null || die "kill: the last revision is not a completed upgrade"
    pass "kill: history shows the rollback and then the completed upgrade"
    # The recovery path itself must have fired: the restarted syncer's own log names the rollbackOrUninstall branch (deploy.go).
    local synclog; synclog="$(K -n "$ns" logs "$name-0" 2>&1 || true)"   # a variable, not a pipe: grep -q closing the pipe fails the pipeline under pipefail
    printf '%s\n' "$synclog" | grep -q "rolling back release $rel" || die "kill: INCONCLUSIVE, the restarted syncer's log does not show the rollbackOrUninstall path (rolling back release $rel)"
    pass "kill: the syncer log shows rollbackOrUninstall ran (rolling back release $rel)"
  fi
  H uninstall "$name" -n "$ns" --wait >/dev/null 2>&1 || true
  K delete namespace "$ns" --wait=false >/dev/null 2>&1 || true
}

for s in $only; do scenario "$s"; done
echo "ALL SCENARIOS PASSED: $only"
