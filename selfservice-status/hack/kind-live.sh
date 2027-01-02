#!/usr/bin/env bash
# Live test of the selfservice-status child-readiness stages (vcluster, childPods) against the real components,
# on a throw-away kind cluster that this script creates, checks and deletes (trap, so also on failure).
#
# Real, at the versions the platform installer pins for the child (installer 0.3.738, the pin chart/values.yaml
# declares): snowplow and snowplow-crds 1.12.87, authn and authn-crds 0.59.0, core-provider and
# core-provider-crds 2.13.144. Real vcluster: loft/vcluster chart 0.37.9 (the chart README and
# docs/usage.md pin it), installed by core-provider from a `vcluster` CompositionDefinition, exactly as on the
# platform.
#
# Stand-ins, said plainly:
#   * The composition is a fixture chart (written below), not selfservice-krateo: it renders what the stages read
#     (one Vcluster CR carrying krateo.io/release-name, one portal HTTPRoute) and nothing else. The real chart needs
#     the platform ConfigMap, Keycloak and the whole child installer.
#   * The child "portal" is three Deployments named and labelled like frontend, authn and snowplow, run INSIDE the
#     real vcluster (delivered through the Vcluster CR's init manifests). Their readiness probe is a file, so the
#     script can make a pod NotReady and Ready again on the host without a kubeconfig of the vcluster.
#
# What it asserts, and each negative has its positive counterpart:
#   1. snowplow's gojq gives the same {name} / {ready, components, message} as jq 1.7 for every fixture of
#      tests/filters.sh and for the health expression (POST /jq), with a planted mutated filter that must differ.
#   2. GET /rbac answers 200 for selfservice-status (and 422 for a planted RESTAction with an unknown dependency),
#      the CompositionDefinition reports no cluster-wide apiRef grant and the composition's namespace, and the
#      generated grants are namespaced Roles (a member of the composition's group can list pods there, cannot
#      list pods elsewhere, cannot read secrets).
#   3. The synced pods carry vcluster.loft.sh/managed-by=<release name> and app.kubernetes.io/name, the Vcluster CR
#      carries krateo.io/composition-id = the composition's uid, and a real Ready condition.
#   4. Transitions through snowplow /call and through the composition's status.health: no pods, then all Ready,
#      then one NotReady, then Ready again, with ready:true only when all three are Ready.
#   5. The CRD core-provider generates for the fixture lists all fifteen status fields of the component entry file
#      (selfservice-status/component-entry), each with the type or schema type the file gives; a copy of the file with a
#      schema or a type removed must be reported.
#   6. In the ready phase the composition's status carries every one of the fifteen fields with the value the fixture implies
#      (the route's hostname and annotations, the labelled pods, a child-access state ConfigMap); none goes unchecked.
#   7'. (tenancy rows) Without the host rule of tenancy: ApiResolved=True, no status.tenantIsolation, Ready. With the rule: the field is filled.
#      With the rule removed again: ApiResolved stays True; what becomes of the field is printed.
# TENANT_STAGE_TEMPLATE=<file> installs that file as templates/restaction.yaml instead (to show that a changed stage turns a row red).
#
# Needs kind, kubectl, helm, docker, jq, yq (mikefarah v4), curl and openssl on PATH.
# Env: KIND_NODE_IMAGE (default mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5, pinned by digest).
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
node_image="${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
cluster="child-ready-e2e-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
pids=()
SNOWPLOW_VERSION=${SNOWPLOW_VERSION:-1.12.87}
AUTHN_VERSION=0.59.0
CORE_PROVIDER_VERSION=${CORE_PROVIDER_VERSION:-2.13.192}   # the tenancy rows read the condition ApiResolved
VCLUSTER_VERSION=0.37.9
GATEWAY_API_VERSION=v1.3.0
ocirepo=oci://ghcr.io/krateo-platformops/charts
ns=krateo-system
tenant=tenant-ci
img_busybox=mirror.gcr.io/library/busybox:1.38.0@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5
img_tools=docker.io/alpine/k8s:1.37.4@sha256:cab28545efcaa712d0493994d01040683f625ee4db65aa43c37d8e666a65a887
img_nginx=mirror.gcr.io/library/nginx:1.30.9-alpine@sha256:83cc137be6094da4a311e2882a048eb15d463ff06250f4c05dd611d27468bdce

K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }
log() { printf '\n== %s\n' "$*"; }
fail() { echo "FAIL: $*"; exit 1; }

diag() {
  echo; echo "######## diagnostics"
  K get pods -A -o wide 2>&1 | sed -n 1,80p || true
  K -n "$ns" get compositiondefinitions.core.krateo.io -o yaml 2>&1 | sed -n 1,260p || true
  K get childreadinessfixtures.composition.krateo.io -A -o yaml 2>&1 | sed -n 1,120p || true
  K get vclusters.composition.krateo.io -A -o yaml 2>&1 | sed -n 1,80p || true
  for d in snowplow authn core-provider; do echo "---- logs $d"; K -n "$ns" logs "deploy/$d" --tail=60 2>&1 || true; done
  for d in $(K -n "$ns" get deploy -o name 2>/dev/null | grep -E 'fixture|vcluster' || true); do echo "---- logs $d"; K -n "$ns" logs "$d" --tail=60 2>&1 || true; done
  K -n "$tenant" get pods --show-labels 2>&1 || true
  echo '---- vcluster syncer logs'; K -n "$tenant" logs statefulset/ci-child --tail=80 2>&1 || true
  K -n "$tenant" get pods,events 2>&1 | tail -60 || true
  cause_diag
}
# The four states of the cause path, printed when a run fails: (1) does the reporter run in the child and what does it see, (2) what is
# in the child's ConfigMap, (3) did the ConfigMap arrive on the host, under which name and labels, (4) what the RESTAction stage reads.
cause_diag() {
  echo; echo "######## cause path"
  local rp; rp="$(K -n "$tenant" get pods -o name 2>/dev/null | grep installer-cause | head -1)"; rp="${rp#pod/}"
  echo "---- (1) reporter pod on the host: ${rp:-NONE}"
  if [ -n "$rp" ]; then
    K -n "$tenant" get pod "$rp" -o wide 2>&1 || true
    K -n "$tenant" logs "$rp" --tail=40 2>&1 || true
    echo "---- (1) what the reporter sees inside the child (kubectl run in the reporter's own pod, its own ServiceAccount)"
    K -n "$tenant" exec "$rp" -- kubectl -n krateo-system get compositiondefinitions.core.krateo.io installer -o jsonpath='{.status.conditions}' 2>&1 || true; echo
    K -n "$tenant" exec "$rp" -- kubectl -n krateo-system get installers.composition.krateo.io 2>&1 || true
    echo "---- (2) the child's ConfigMap installer-cause"
    K -n "$tenant" exec "$rp" -- kubectl -n krateo-system get configmap installer-cause -o yaml 2>&1 || true
  fi
  echo "---- (3) ConfigMaps on the host in $tenant, with labels and the syncer's annotations"
  K -n "$tenant" get configmaps -o json 2>&1 | jq -c '.items[] | {name: .metadata.name, labels: .metadata.labels, ann: (.metadata.annotations // {} | with_entries(select(.key | startswith("vcluster")))), keys: ((.data // {}) | keys)}' 2>&1 | head -40 || true
  echo "---- (4) what the RESTAction stage childCause reads and returns"
  if declare -F stages >/dev/null 2>&1; then stages 2>&1 | jq -c '{vcluster, childCause, childCauseError, errors: (to_entries | map(select(.key | test("Error$"))) | from_entries)}' 2>&1 || true; fi
  K -n "$ns" get restaction selfservice-status -o json 2>&1 | jq -c '[.spec.api[] | {name, path: (.path // "" | .[0:140])}]' 2>&1 || true
  K -n "$tenant" get cm,deploy,po -o name 2>&1 | head -0 || true
  echo "---- composition status.health"
  K -n "$tenant" get "${crd_kind:-childreadinessfixtures}.composition.krateo.io" ci -o json 2>&1 | jq -c '.status.health' 2>&1 || true
}
cleanup() {
  rc=$?
  [ "$rc" -eq 0 ] || diag
  for p in "${pids[@]:-}"; do [ -n "$p" ] && kill "$p" >/dev/null 2>&1 || true; done
  kind delete cluster --name "$cluster" --kubeconfig "$kc" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

# poll <description> <timeout seconds> <command...>: succeeds when the command does; prints the last output on timeout.
poll() {
  local what="$1" limit="$2"; shift 2
  local end=$((SECONDS + limit)) out=""
  while :; do
    if out="$("$@" 2>&1)"; then echo "ok   $what"; return 0; fi
    [ "$SECONDS" -lt "$end" ] || { echo "FAIL $what (timeout ${limit}s); last output:"; echo "$out" | tail -30; return 1; }
    sleep 3
  done
}
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1"; echo "     want: $3"; echo "     got:  $2"; exit 1; fi; }

# ---------------------------------------------------------------------------------------------------------------
log "kind cluster $cluster ($node_image)"
kind create cluster --name "$cluster" --kubeconfig "$kc" --image "$node_image" --wait 180s
K create namespace "$ns"
K apply --server-side -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml" >/dev/null

log "authn $AUTHN_VERSION (real: issues the JWTs snowplow validates)"
H install authn-crds "$ocirepo/authn-crds" --version "$AUTHN_VERSION" -n "$ns" --wait
openssl genrsa 2048 2>/dev/null | K -n "$ns" create secret generic authn-jwt-signing-key --from-file=private.pem=/dev/stdin >/dev/null
H install authn "$ocirepo/authn" --version "$AUTHN_VERSION" -n "$ns" --wait --timeout 5m \
  --set-string env.OTEL_ENABLED=false --set internal.networkPolicy.enabled=false --set image.pullPolicy=IfNotPresent

log "snowplow $SNOWPLOW_VERSION"
H install snowplow-crds "$ocirepo/snowplow-crds" --version "$SNOWPLOW_VERSION" -n "$ns" --wait
H install snowplow "$ocirepo/snowplow" --version "$SNOWPLOW_VERSION" -n "$ns" --wait --timeout 10m \
  --set service.type=ClusterIP --set image.pullPolicy=IfNotPresent --set-string env.OTEL_ENABLED=false \
  --set resources.requests.cpu=100m --set resources.requests.memory=256Mi \
  --set resources.limits.cpu=2 --set resources.limits.memory=2Gi

log "core-provider $CORE_PROVIDER_VERSION"
H install core-provider-crds "$ocirepo/core-provider-crds" --version "$CORE_PROVIDER_VERSION" -n "$ns" --wait
H install core-provider "$ocirepo/core-provider" --version "$CORE_PROVIDER_VERSION" -n "$ns" --wait --timeout 10m \
  --set chartInspector.replicaCount=1 --set chartInspector.podDisruptionBudget.enabled=false \
  --set chartInspector.resources.requests.cpu=100m --set chartInspector.resources.requests.memory=128Mi \
  --set resources.requests.cpu=100m --set resources.requests.memory=256Mi \
  --set cdc.pool.default.resources.requests.cpu=50m --set cdc.pool.default.resources.requests.memory=256Mi \
  --set cdc.resyncInterval=30s

log "vcluster $VCLUSTER_VERSION CompositionDefinition (real: generates the Vcluster CRD and its controller)"
K apply -f - <<EOF
apiVersion: core.krateo.io/v1alpha1
kind: CompositionDefinition
metadata: {name: vcluster, namespace: $ns}
spec:
  chart: {url: https://charts.loft.sh, repo: vcluster, version: "$VCLUSTER_VERSION"}
EOF
poll "vcluster CompositionDefinition Ready" 600 K -n "$ns" wait --for=condition=Ready compositiondefinition/vcluster --timeout=10s
K get crd vclusters.composition.krateo.io -o jsonpath='{.spec.versions[*].name}{"\n"}'

log "selfservice-status (the chart under test)"
cp -R "$here" "$work/selfservice-status"; rm -rf "$work/selfservice-status/hack"
[ -z "${TENANT_STAGE_TEMPLATE:-}" ] || cp "$TENANT_STAGE_TEMPLATE" "$work/selfservice-status/templates/restaction.yaml"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/selfservice-status/Chart.yaml"
H install selfservice-status "$work/selfservice-status" -n "$ns" --set childAccess.enabled=true

# ---------------------------------------------------------------------------------------------------------------
log "fixture composition chart and its in-cluster chart repository"
fx="$work/fixture/child-readiness-fixture"; mkdir -p "$fx/templates"
cat > "$fx/Chart.yaml" <<'EOF'
apiVersion: v2
name: child-readiness-fixture
description: CI stand-in for selfservice-krateo, rendering only what the selfservice-status stages read.
type: application
version: 0.1.0
EOF
cat > "$fx/values.yaml" <<'EOF'
global:
  compositionName: ""
instanceName: ci-child
EOF
cat > "$fx/values.schema.json" <<'EOF'
{"$schema":"http://json-schema.org/draft-07/schema#","type":"object","additionalProperties":false,
 "required":["instanceName"],
 "properties":{
  "global":{"type":"object","additionalProperties":true},
  "instanceName":{"type":"string","pattern":"^[a-z0-9]([-a-z0-9]*[a-z0-9])?$","maxLength":40}}}
EOF
cat > "$fx/templates/vcluster.yaml" <<EOF
apiVersion: composition.krateo.io/v${VCLUSTER_VERSION//./-}
kind: Vcluster
metadata:
  name: {{ .Values.instanceName }}
  namespace: {{ .Release.Namespace }}
  annotations:
    selfservice.krateo.io/expected-parts: "frontend,authn,snowplow"
  labels:
    # as the real chart does: pins the vcluster Helm release name, so synced pods are managed-by=<instanceName>
    krateo.io/release-name: {{ .Values.instanceName }}
spec:
  telemetry: {enabled: false}
  controlPlane:
    statefulSet:
      resources:
        requests: {cpu: 100m, memory: 256Mi}
        limits: {memory: 2Gi}
  experimental:
    deploy:
      vcluster:
        manifests: |
          # The platform parts run in the child's krateo-system, as the real child installer puts them: the status reads ONLY pods whose
          # vcluster.loft.sh/namespace is that namespace, so that a tenant's own app named "frontend" cannot stand in for the platform's.
          apiVersion: v1
          kind: Namespace
          metadata: {name: krateo-system}
          {{- range \$n := list "frontend" "authn" "snowplow" }}
          ---
          apiVersion: apps/v1
          kind: Deployment
          metadata:
            name: {{ \$n }}
            namespace: krateo-system
          spec:
            replicas: 1
            selector: {matchLabels: {app.kubernetes.io/name: {{ \$n }}}}
            template:
              metadata:
                # krateo.io/composition-*: what a blueprint's pods carry in the child, so status.runningImagesByComposition has a row
                labels:
                  app.kubernetes.io/name: {{ \$n }}
                  krateo.io/composition-id: "00000000-0000-0000-0000-0000000000aa"
                  krateo.io/composition-kind: Web
                  krateo.io/composition-group: composition.krateo.io
              spec:
                containers:
                  - name: c
                    image: ${img_busybox}
                    command: ["sh", "-c", "sleep 1d"]
                    resources: {requests: {cpu: 10m, memory: 16Mi}}
                    # Ready only while /tmp/ready exists: the script removes and restores it.
                    readinessProbe:
                      exec: {command: ["test", "-f", "/tmp/ready"]}
                      periodSeconds: 2
                      failureThreshold: 1
          {{- end }}
          ---
          # A tenant's OWN workload in another namespace of the child, labelled like a blueprint's pod: runningImagesByComposition must list it
          # with ITS namespace (the image list covers all the tenant's workloads; only the health reads the platform's namespace).
          apiVersion: v1
          kind: Namespace
          metadata: {name: shop, labels: {krateo.io/tenant: "true"}}
          ---
          apiVersion: apps/v1
          kind: Deployment
          metadata:
            name: shop-web
            namespace: shop
          spec:
            replicas: 1
            selector: {matchLabels: {app.kubernetes.io/name: shop-web}}
            template:
              metadata:
                labels:
                  app.kubernetes.io/name: shop-web
                  krateo.io/composition-id: "00000000-0000-0000-0000-0000000000bb"
                  krateo.io/composition-kind: Shop
                  krateo.io/composition-group: composition.krateo.io
              spec:
                containers:
                  - name: c
                    image: ${img_busybox}
                    command: ["sh", "-c", "sleep 1d"]
                    resources: {requests: {cpu: 10m, memory: 16Mi}}
          ---
          {{- include "fixture.standin" . | nindent 10 }}
          ---
          {{- include "selfservice-krateo.installerCause" (list "krateo-system" "${img_tools}") | nindent 10 }}
EOF
# The REAL reporter of why the child's platform has not come up (chart/templates/_installer-cause.tpl, copied, not retyped), included in the
# Vcluster's init manifests exactly as chart/templates/vcluster.yaml does.
cp "$here/../chart/templates/_installer-cause.tpl" "$fx/templates/_installer-cause.tpl"
# Stand-in for what the child's own core-provider would publish (only the kinds and the Ready conditions the reporter reads; the real
# CompositionDefinition of a child with a wrong resolver cannot be made in kind): two CRDs, their two objects, and a small driver that
# sets their Ready condition. While /tmp/fixed is absent the installer CompositionDefinition says what a child with a wrong resolver says,
# with two PLANTED credentials in it (a password in a registry address, a token in a URL) that no status may ever carry.
cat > "$fx/templates/_standin.tpl" <<EOF
{{- define "fixture.standin" -}}
apiVersion: v1
kind: Namespace
metadata: {name: krateo-system}
---
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: compositiondefinitions.core.krateo.io}
spec:
  group: core.krateo.io
  scope: Namespaced
  names: {kind: CompositionDefinition, plural: compositiondefinitions, singular: compositiondefinition}
  versions:
    - {name: v1alpha1, served: true, storage: true, subresources: {status: {}}, schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}}
---
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: installers.composition.krateo.io}
spec:
  group: composition.krateo.io
  scope: Namespaced
  names: {kind: Installer, plural: installers, singular: installer}
  versions:
    - {name: v0-3-0, served: true, storage: true, subresources: {status: {}}, schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: cause-standin, namespace: krateo-system}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: cause-standin, namespace: krateo-system}
rules:
  - apiGroups: ["core.krateo.io"]
    resources: ["compositiondefinitions", "compositiondefinitions/status"]
    verbs: ["get", "create", "patch"]
  - apiGroups: ["composition.krateo.io"]
    resources: ["installers", "installers/status"]
    verbs: ["get", "create", "patch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: cause-standin, namespace: krateo-system}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: cause-standin}
subjects: [{kind: ServiceAccount, name: cause-standin, namespace: krateo-system}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: cause-standin, namespace: krateo-system}
spec:
  replicas: 1
  selector: {matchLabels: {app.kubernetes.io/name: cause-standin}}
  template:
    metadata: {labels: {app.kubernetes.io/name: cause-standin}}
    spec:
      serviceAccountName: cause-standin
      containers:
        - name: driver
          image: ${img_tools}
          resources: {requests: {cpu: 5m, memory: 24Mi}}
          command:
            - /bin/bash
            - -c
            - |
              set -u
              # The driver holds no right on CustomResourceDefinitions: it simply retries creating the two objects until the kinds are served.
              until kubectl -n krateo-system create -f - <<<'{"apiVersion":"core.krateo.io/v1alpha1","kind":"CompositionDefinition","metadata":{"name":"installer"}}' >/dev/null 2>&1 \\
                 || kubectl -n krateo-system get compositiondefinitions.core.krateo.io installer >/dev/null 2>&1; do sleep 2; done
              until kubectl -n krateo-system create -f - <<<'{"apiVersion":"composition.krateo.io/v0-3-0","kind":"Installer","metadata":{"name":"installer"}}' >/dev/null 2>&1 \\
                 || kubectl -n krateo-system get installers.composition.krateo.io installer >/dev/null 2>&1; do sleep 2; done
              while true; do
                t=\$(date -u +%Y-%m-%dT%H:%M:%SZ)
                if [ -f /tmp/fixed ]; then st=True; reason=Available; msg=""
                else st=False; reason=Unavailable
                  msg='chart could not be read: failed to resolve reference oci://deploy:s3cr3tPassw0rd@ghcr.io/org/installer:0.3.957: Get "https://ghcr.io/v2/token?service=ghcr.io&access_token=PLANTEDTOKEN123456": dial tcp: lookup ghcr.io on 10.96.0.10:53: server misbehaving'
                fi
                p=\$(jq -nc --arg s "\$st" --arg r "\$reason" --arg m "\$msg" --arg t "\$t" '{status:{conditions:[{type:"Ready",status:\$s,reason:\$r,message:\$m,lastTransitionTime:\$t}]}}')
                kubectl -n krateo-system patch compositiondefinitions.core.krateo.io installer --subresource=status --type merge -p "\$p" >/dev/null 2>&1
                kubectl -n krateo-system patch installers.composition.krateo.io installer --subresource=status --type merge -p '{"status":{"conditions":[{"type":"Ready","status":"True","reason":"Available","lastTransitionTime":"2026-12-22T00:00:00Z"}]}}' >/dev/null 2>&1
                sleep 3
              done
{{- end -}}
EOF
cat > "$fx/templates/httproute.yaml" <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: {{ .Values.instanceName }}
  namespace: {{ .Release.Namespace }}
  labels:
    krateo.io/portal-route: "true"
  annotations:
    krateo.io/plan: trial
    krateo.io/trial-expires-at: "2099-01-01T00:00:00Z"
    krateo.io/assistant: "Off"
    krateo.io/assistant-reason: "switched off in the tenant's own settings"
    krateo.io/git-login: "handed over"
spec:
  hostnames: ["{{ .Values.instanceName }}.example.test"]
  rules:
    - backendRefs:
        - name: nothing
          port: 80
EOF
helm lint "$fx" >/dev/null
mkdir -p "$work/repo"
helm package "$fx" -d "$work/repo" >/dev/null
helm repo index "$work/repo" --url "http://fixture-repo.$ns.svc.cluster.local"
K -n "$ns" create configmap fixture-repo --from-file="$work/repo/index.yaml" --from-file="$work/repo/child-readiness-fixture-0.1.0.tgz" >/dev/null
K apply -f - <<EOF >/dev/null
apiVersion: apps/v1
kind: Deployment
metadata: {name: fixture-repo, namespace: $ns}
spec:
  replicas: 1
  selector: {matchLabels: {app: fixture-repo}}
  template:
    metadata: {labels: {app: fixture-repo}}
    spec:
      containers:
        - name: nginx
          image: $img_nginx
          volumeMounts: [{name: repo, mountPath: /usr/share/nginx/html}]
      volumes: [{name: repo, configMap: {name: fixture-repo}}]
---
apiVersion: v1
kind: Service
metadata: {name: fixture-repo, namespace: $ns}
spec:
  selector: {app: fixture-repo}
  ports: [{port: 80, targetPort: 80}]
EOF
K -n "$ns" rollout status deploy/fixture-repo --timeout=3m

log "fixture CompositionDefinition: apiRef selfservice-status, and all fifteen statusDataTemplate entries exactly as the component entry file gives them"
# The entries are lifted from the component entry file the installer carries, not retyped: all fifteen, so the live run is what the installer
# registers. Only statusDataTemplate is taken; the fixture's apiRef names the RESTAction installed in its own namespace.
yq '{"statusDataTemplate": .statusDataTemplate}' \
  "$here/component-entry/selfservice-krateo.component-entry.yaml" > "$work/entry.yaml"
[ "$(yq '.statusDataTemplate | length' "$work/entry.yaml")" = 15 ] || fail "selfservice-status/component-entry/selfservice-krateo.component-entry.yaml does not hold fifteen statusDataTemplate entries"
yq -o=json '.' "$work/entry.yaml" > "$work/entry.json"
jq -n --argjson e "$(cat "$work/entry.json")" --arg ns "$ns" '{
  apiVersion: "core.krateo.io/v1alpha1", kind: "CompositionDefinition",
  metadata: {name: "child-readiness-fixture", namespace: $ns},
  spec: ({chart: {url: ("http://fixture-repo." + $ns + ".svc.cluster.local"), repo: "child-readiness-fixture", version: "0.1.0"},
          apiRef: {name: "selfservice-status", namespace: $ns}} + $e)}' | K apply -f - >/dev/null
poll "fixture CompositionDefinition Ready" 600 K -n "$ns" wait --for=condition=Ready compositiondefinition/child-readiness-fixture --timeout=10s
K -n "$ns" get compositiondefinition child-readiness-fixture -o json | jq -c '{conditions: [.status.conditions[] | {type, status, reason}], apiRefRBAC: .status.apiRefRBAC}'
check "2a. no ApiRefRBACComplete=False on the definition (the stages did not make /rbac answer 422)" \
  "$(K -n "$ns" get compositiondefinition child-readiness-fixture -o json | jq -r '[.status.conditions[] | select(.type == "ApiRefRBACComplete")] | map(.status) | if length == 0 then "absent" else .[0] end')" "True"
crd_kind="$(K get crd -o json | jq -r '.items[] | select(.spec.group == "composition.krateo.io" and .spec.names.kind == "ChildReadinessFixture") | .spec.names.plural')"
[ -n "$crd_kind" ] || fail "no ChildReadinessFixture CRD generated"

# ---------------------------------------------------------------------------------------------------------------
log "5. the generated CRD lists the fifteen status fields of the component entry file with the file's types"
# For each entry: the type is the entry's `type`, else its schema's type; an object schema's property names and an array schema's item
# type must match too. Printed one line per mismatch; nothing printed means the CRD is what the file says.
entry_vs_crd() { # <entry.json> <status.properties of the CRD, json>
  jq -nr --slurpfile e "$1" --argjson c "$2" '
    $e[0].statusDataTemplate[] as $f
    | ($f.type // $f.schema.type // "none") as $want
    | ($c[$f.forPath].type // "absent") as $got
    | (if $want != $got then "\($f.forPath): the entry says \($want), the CRD has \($got)" else empty end),
      (if ($f.schema.properties // null) != null and (($f.schema.properties | keys) != (($c[$f.forPath].properties // {}) | keys))
       then "\($f.forPath): the schema properties differ from the CRD" else empty end),
      (if ($f.schema.type // "") == "array" and ($f.schema.items.type // "x") != ($c[$f.forPath].items.type // "x")
       then "\($f.forPath): the array item type differs from the CRD" else empty end)'
}
crd_props="$(K get crd "$crd_kind.composition.krateo.io" -o json | jq -c '[.spec.versions[] | select(.served)] | first | .schema.openAPIV3Schema.properties.status.properties')"
echo "$crd_props" | jq -c 'to_entries | map({(.key): .value.type}) | add'
check "5. the CRD has every one of the fifteen fields, typed as the entry file says" "$(entry_vs_crd "$work/entry.json" "$crd_props")" ""
check "5. the fifteen forPaths of the file are all in the CRD's status" \
  "$(jq -nr --slurpfile e "$work/entry.json" --argjson c "$crd_props" '[$e[0].statusDataTemplate[].forPath | select($c[.] == null)] | length')" 0
jq '(.statusDataTemplate[] | select(.forPath == "health")) |= del(.schema)' "$work/entry.json" > "$work/entry-planted-schema.json"
check "5. planted control: the entry file with the schema of health removed is reported" \
  "$(entry_vs_crd "$work/entry-planted-schema.json" "$crd_props" | grep -c '^health: ')" 1
jq '(.statusDataTemplate[] | select(.forPath == "runningImagesByComposition")) |= del(.schema)' "$work/entry.json" > "$work/entry-planted-schema2.json"
check "5. planted control: ... and the one of runningImagesByComposition" \
  "$(entry_vs_crd "$work/entry-planted-schema2.json" "$crd_props" | grep -c '^runningImagesByComposition: ')" 1
jq '(.statusDataTemplate[] | select(.forPath == "plan")) |= del(.type)' "$work/entry.json" > "$work/entry-planted-type.json"
check "5. planted control: ... and a scalar entry without its type" \
  "$(entry_vs_crd "$work/entry-planted-type.json" "$crd_props" | grep -c '^plan: ')" 1

# ---------------------------------------------------------------------------------------------------------------
log "a caller for snowplow: an authn ServiceAccount mapping in the composition's own group (no hand-written RBAC)"
group="$(K -n "$ns" get serviceaccounts.serviceaccount.authn.krateo.io -o json \
  | jq -r '[.items[] | .spec.groups[]? | select(test("krateo:cdc:.*childreadinessfixture"))] | first // empty')"
[ -n "$group" ] || { K -n "$ns" get serviceaccounts.serviceaccount.authn.krateo.io -o yaml | sed -n 1,80p; fail "no authn mapping for the fixture's controller group"; }
echo "composition group: $group"
K -n "$ns" create serviceaccount ci-probe >/dev/null
K apply -f - <<EOF >/dev/null
apiVersion: serviceaccount.authn.krateo.io/v1alpha1
kind: ServiceAccount
metadata: {name: ci-probe, namespace: $ns}
spec:
  serviceAccountRef: {namespace: $ns, name: ci-probe}
  groups: ["$group"]
  displayName: ci probe
EOF
K -n "$ns" port-forward svc/authn 18082:8082 >"$work/pf-authn.log" 2>&1 & pids+=($!)
K -n "$ns" port-forward svc/snowplow 18081:8081 >"$work/pf-snowplow.log" 2>&1 & pids+=($!)
poll "authn answers" 60 curl -fsS http://127.0.0.1:18082/health
poll "snowplow answers" 60 curl -fsS http://127.0.0.1:18081/health
jwtfile="$work/jwt"
login() { # the JWT goes to a file: poll runs its command in a subshell
  local sa t; sa="$(K -n "$ns" create token ci-probe --audience authn --duration 1h)"
  t="$(curl -fsS -X POST -H "Authorization: Bearer $sa" -H 'Accept: application/json' http://127.0.0.1:18082/serviceaccount/login | jq -r .accessToken)"
  [ -n "$t" ] && [ "$t" != null ] || return 1
  printf '%s' "$t" > "$jwtfile"
}
poll "authn login for ci-probe" 120 login
sp() { if [ -n "$(find "$jwtfile" -mmin +15)" ]; then login; fi; curl -sS -H "Authorization: Bearer $(cat "$jwtfile")" "$@"; }

# ---------------------------------------------------------------------------------------------------------------
log "1. snowplow gojq == jq 1.7 on the unit-test fixtures"
helm template selfservice-status "$work/selfservice-status" -n "$ns" --set childAccess.enabled=true > "$work/rendered.yaml"
stage_filter() { yq ".spec.api[] | select(.name == \"$1\") | .filter" "$work/rendered.yaml"; }
vcluster_filter="$(stage_filter vcluster)"; pods_filter="$(stage_filter childPods)"
[ -n "$vcluster_filter" ] && [ -n "$pods_filter" ] || fail "stage filters did not render"
fixtures="$here/tests/fixtures"
sp_jq() { # query data-file -> compact sorted output of snowplow's evaluation
  jq -n --arg q "$1" --slurpfile d "$2" '{query: $q, data: $d[0]}' | sp -X POST -H 'Content-Type: application/json' --data-binary @- http://127.0.0.1:18081/jq | jq -S -c .
}
local_jq() { jq -S -c "$1" "$2"; }
for f in vcluster-one vcluster-no-release-label vcluster-none; do
  check "1. vcluster filter, $f" "$(sp_jq "$vcluster_filter" "$fixtures/$f.json")" "$(local_jq "$vcluster_filter" "$fixtures/$f.json")"
done
for f in pods-all-ready pods-frontend-missing pods-snowplow-notready pods-authn-and-snowplow-notready pods-none pods-rollout-ignores-dead-pods pods-one-of-two-replicas-notready; do
  check "1. childPods filter, $f" "$(sp_jq "$pods_filter" "$fixtures/$f.json")" "$(local_jq "$pods_filter" "$fixtures/$f.json")"
done
# Planted control: a filter with one condition flipped must give a different answer, or the comparison above is blind.
mutated="${pods_filter/deletionTimestamp == null/deletionTimestamp != null}"
[ "$mutated" != "$pods_filter" ] || fail "the planted mutation did not change the filter"
if [ "$(sp_jq "$mutated" "$fixtures/pods-rollout-ignores-dead-pods.json")" = "$(local_jq "$pods_filter" "$fixtures/pods-rollout-ignores-dead-pods.json")" ]; then fail "1. planted control: a mutated filter gave the same answer, the comparison cannot see a difference"; fi
echo "ok   1. planted control: a mutated filter differs"
expr="$(cat "$here/tests/health-expression.jq")"
for p in pods-frontend-missing pods-all-ready pods-snowplow-notready; do
  data="$work/health-$p.json"
  jq -nc --argjson v "$(local_jq "$vcluster_filter" "$fixtures/vcluster-one.json")" --argjson p "$(local_jq "$pods_filter" "$fixtures/$p.json")" \
    '{status: {health: null}, api: {vcluster: $v, childPods: $p}}' > "$data"
  check "1. health expression, $p" "$(sp_jq "$expr" "$data")" "$(local_jq "$expr" "$data")"
done

# ---------------------------------------------------------------------------------------------------------------
log "2. GET /rbac: 200 for selfservice-status, 422 for a planted RESTAction"
K apply -f - <<EOF >/dev/null
apiVersion: templates.krateo.io/v1
kind: RESTAction
metadata: {name: ci-control-unknown-dependency, namespace: $ns}
spec:
  api:
    - name: a
      dependsOn: {name: nosuchstage}
      path: /api/v1/namespaces/default/pods
EOF
rbac() { # name -> prints "<http status>\n<body>"
  sp -G -w '\n%{http_code}' --data-urlencode "apiRefName=$1" --data-urlencode "apiRefNamespace=$ns" \
    --data-urlencode 'extras={"compositionNamespace":"tenant-ci","compositionId":"00000000-0000-0000-0000-000000000000"}' http://127.0.0.1:18081/rbac
}
out="$(rbac selfservice-status)"; code="$(tail -n1 <<<"$out")"; body="$(sed '$d' <<<"$out")"
echo "$body" | jq -c '{restaction, rows: [.readSet[] | {group, version, resource, namespace, verb}]}'
check "2. GET /rbac for selfservice-status answers 200" "$code" 200
check "2. its read-set names pods, vclusters, httproutes and networkpolicies, every row namespaced to the composition's namespace" \
  "$(jq -r '[.readSet[] | select(.resource == "pods" or .resource == "vclusters" or .resource == "httproutes" or .resource == "networkpolicies")] | (map(.resource) | unique | join(",")) + "/" + (map(.namespace) | unique | join(","))' <<<"$body")" \
  "httproutes,networkpolicies,pods,vclusters/tenant-ci"
out="$(rbac ci-control-unknown-dependency)"
check "2. planted control: a RESTAction with an unknown dependency answers 422 (so 200 above is not a blanket)" "$(tail -n1 <<<"$out")" 422

# ---------------------------------------------------------------------------------------------------------------
log "composition: create it, nothing in the child exists yet"
K create namespace "$tenant" >/dev/null
K apply -f - <<EOF >/dev/null
apiVersion: composition.krateo.io/v0-1-0
kind: ChildReadinessFixture
metadata: {name: ci, namespace: $tenant}
spec: {instanceName: ci-child}
EOF
vc=ci-child
uid="$(K -n "$tenant" get "$crd_kind.composition.krateo.io" ci -o jsonpath='{.metadata.uid}')"
# The child-access state the selfservice-krateo chart would render next to the Vcluster: no secret, only the Secret's name and when the
# credential was installed. The childAccess stage reads it by label and the composition id.
K apply -f - <<EOF >/dev/null
apiVersion: v1
kind: ConfigMap
metadata:
  name: ci-child-access-state
  namespace: $tenant
  labels: {krateo.io/child-access: "true", krateo.io/composition-id: "$uid"}
data: {version: v1, identity: showback-reader, secretName: ci-child-access, secretKey: kubeconfig, observedAt: "2026-12-22T00:00:00Z"}
EOF
# For the tenancy rows below (not created yet: the composition first runs with tenancy off). The host rule selfservice-krateo renders when tenancy is on (<instance>-tenant-isolation-tenants): the platform's namespaces in a NotIn list, and the host
# key of the tenant label as an annotation. Like the real rule it selects only pods whose namespace carries that label, so the platform's own pods are
# untouched. And the rule tenant-onboarding generates for the tenant's own namespace (selected by the label Kyverno writes).
# The host key is computed here independently (vcluster's SafeConcatName rule), the same arithmetic as selfservice-status/tests/tenant-isolation.sh.
hostkey="$(python3 -I -c '
import hashlib, sys
name, key = sys.argv[1], sys.argv[2]
full = "-".join(["vcluster.loft.sh/ns-label", name, "x", hashlib.sha256(key.encode()).hexdigest()[:10]])
if len(full) > 63:
    full = (full[:52] + "-" + hashlib.sha256(full.encode()).hexdigest()[:10]).replace(".-", "-")
print(full)' "$vc" krateo.io/tenant)"
extras="$(jq -nc --arg ns "$tenant" --arg id "$uid" '{compositionNamespace: $ns, compositionId: $id}')"
api_call() { sp -fsG --data-urlencode 'apiVersion=templates.krateo.io/v1' --data-urlencode 'resource=restactions' \
  --data-urlencode 'name=selfservice-status' --data-urlencode "namespace=$ns" --data-urlencode "extras=$extras" http://127.0.0.1:18081/call; }
# The answer's stage outputs, whichever envelope /call wraps them in.
stages() { api_call | jq -c 'if (.status | type) == "object" then .status else . end'; }
child() { stages | jq -c .childPods; }

poll "the Vcluster CR exists" 300 K -n "$tenant" get vclusters.composition.krateo.io "$vc"
check "3. the Vcluster CR carries krateo.io/composition-id = the composition's uid" \
  "$(K -n "$tenant" get vclusters.composition.krateo.io "$vc" -o jsonpath='{.metadata.labels.krateo\.io/composition-id}')" "$uid"
state_none() { stages | jq -e --arg vc "$vc" '.vcluster.name == $vc and .childPods.ready == false and (.childPods.components | to_entries | all(.value == "Missing"))' >/dev/null; }
poll "4a. not ready: vcluster found, no child pod yet (all three Missing)" 300 state_none
stages | jq -c '{vcluster, childPods}'
# 4a'. A child whose platform is not installed yet must not look healthy: no pod at all means the three expected parts count as not ready
# and the field says it is installing. One snapshot of the stages is judged by snowplow's gojq and by jq 1.7 (they must agree).
plat_expr="$(cat "$here/tests/fleet-platform-expression.jq")"
installing_now() {
  local s; s="$(stages)"
  [ "$(jq -r '(.childFleet.presentApps // []) | length' <<<"$s")" = 0 ] || return 1
  jq -nc --argjson a "$s" '{api: $a}' > "$work/installing.json"
  local mine theirs; mine="$(sp_jq "$plat_expr" "$work/installing.json")"; theirs="$(local_jq "$plat_expr" "$work/installing.json")"
  [ "$mine" = "$theirs" ] || { echo "snowplow: $mine"; echo "jq:       $theirs"; return 1; }
  jq -e '.installing == true and .notReady >= 3 and .total == (.ready + .notReady) and ([.notReadyPods[] | select(.reason == "NoPod") | .name] | sort) == ["authn","frontend","snowplow"]' <<<"$mine" >/dev/null || { echo "$mine"; return 1; }
}
poll "4a. no pod at all: childPlatform is installing with the three expected parts not ready (gojq == jq)" 300 installing_now
portal_one_route() { [ "$(stages | jq -r '.portal.items | length')" = 1 ]; }
poll "4a. the portal stage is intact (one HTTPRoute of this composition appears)" 300 portal_one_route
check "4a. the portal stage is intact (one HTTPRoute of this composition)" "$(stages | jq -r '.portal.items | length')" 1

# ---------------------------------------------------------------------------------------------------------------
log "3. the vcluster syncs the stand-in pods with the labels the stage selects on"
host_pods() { K -n "$tenant" get pods -l "vcluster.loft.sh/managed-by=$vc" -o json; }
three_pods() { host_pods | jq -e '[.items[] | .metadata.labels["app.kubernetes.io/name"] | select(. == "frontend" or . == "authn" or . == "snowplow")] | sort == ["authn","frontend","snowplow"]' >/dev/null || { K -n "$tenant" get pods --show-labels; return 1; }; }
poll "3. three pods labelled vcluster.loft.sh/managed-by=$vc and app.kubernetes.io/name appear on the host (the vcluster DNS pod carries managed-by only, and is not counted)" 300 three_pods
host_pods | jq -c '[.items[] | {n: .metadata.labels["app.kubernetes.io/name"], phase: .status.phase, ready: ([.status.conditions[]? | select(.type == "Ready") | .status] | first)}]'
# positive counterpart of the managed-by selector: a different release name selects nothing
check "3. planted control: another managed-by value selects no pod" \
  "$(K -n "$tenant" get pods -l 'vcluster.loft.sh/managed-by=nobody' -o json | jq '.items | length')" 0
# A freshly synced host pod reports its conditions a moment after it appears: wait for them, then assert.
pods_without_ready() { host_pods | jq '[.items[] | select(([.status.conditions[]? | .type] | index("Ready")) == null)] | length'; }
every_pod_has_ready() { [ "$(pods_without_ready)" = 0 ]; }
poll "3. every synced pod reports a Ready condition (any status)" 300 every_pod_has_ready
check "3. every synced pod has a Ready condition" "$(pods_without_ready)" 0

# live equality of snowplow's childPods with jq over the same pods
live_equal() {
  local mine theirs
  mine="$(child | jq -S -c .)" || return 1
  theirs="$(host_pods | jq '{childPods: .}' | jq -S -c "$pods_filter")" || return 1
  [ "$mine" = "$theirs" ] || { echo "snowplow: $mine"; echo "jq:       $theirs"; return 1; }
}
child_is() { child | jq -e "$1" >/dev/null; }
not_ready_all() { live_equal && child_is '.ready == false and (.components | to_entries | all(.value == "NotReady"))'; }
poll "4b. not ready: pods exist, none Ready (probe file absent); snowplow == jq on the live pods" 300 not_ready_all
child | jq -c .

# ---------------------------------------------------------------------------------------------------------------
log "4. the composition's status.health follows (Creating while the child is not Ready)"
comp() { K -n "$tenant" get "$crd_kind.composition.krateo.io" ci -o json; }
ready_cond() { comp | jq -r '[.status.conditions[]? | select(.type == "Ready")] | first | "\(.status)/\(.reason)/\(.message // "")"'; }
# The child's installer cannot read its chart (the stand-in CompositionDefinition says what a wrong resolver says, with two planted
# credentials in it): within minutes the composition's own status carries the real message, masked, with the hint, and no credential.
health_creating() { ready_cond | grep -q '^False/Creating/child portal not ready: frontend is not Ready, authn is not Ready, snowplow is not Ready'; }
poll "4b. composition Ready=False/Creating naming all three pods" 600 health_creating
health_msg() { comp | jq -r '.status.health.message // ""'; }
has_cause() { health_msg | grep -q 'Cause: CompositionDefinition/installer is Unavailable: chart could not be read: .*lookup ghcr.io on 10.96.0.10:53: server misbehaving. Hint: check tenant-isolation nodeResolverCIDRs and outgoing port 443.$'; }
poll "4b. status.health carries the installer's real message (reason, the lookup text) and the hint, written in the child and read through the synced ConfigMap" 900 has_cause
health_msg
check "4b. no planted credential reached the status (password in an address)" "$(comp | jq -r '.status | tostring | contains("s3cr3tPassw0rd")')" false
check "4b. no planted credential reached the status (token in a URL)" "$(comp | jq -r '.status | tostring | contains("PLANTEDTOKEN123456")')" false
check "4b. the registry address is still readable, the user-info is masked" "$(health_msg | grep -c 'oci://\*\*\*@ghcr.io/org/installer')" 1
check "4b. the synced ConfigMap exists on the host, copied by vcluster's force-sync" \
  "$(K -n "$tenant" get configmaps -l "vcluster.loft.sh/managed-by=$vc" -o json | jq -r '[.items[] | select(.metadata.annotations["vcluster.loft.sh/object-name"] == "installer-cause" and .metadata.annotations["vcluster.loft.sh/object-namespace"] == "krateo-system")] | length')" 1
ready_cond

mk_ready()   { K -n "$tenant" exec "$1" -- touch /tmp/ready; }
mk_unready() { K -n "$tenant" exec "$1" -- rm -f /tmp/ready; }
pod_of() { host_pods | jq -r --arg n "$1" '.items[] | select(.metadata.labels["app.kubernetes.io/name"] == $n) | .metadata.name' | head -1; }
for n in frontend authn snowplow; do poll "container of $n is up" 300 mk_ready "$(pod_of $n)"; done

all_ready() { live_equal && child_is '.ready == true and (.components | to_entries | all(.value == "Ready")) and .message == "child frontend, authn and snowplow are Ready"'; }
poll_ready() { poll "$1" 300 "$2"; }
poll_ready "4c. ready: all three Ready, ready:true; snowplow == jq" all_ready
child | jq -c .
health_clear() { [ "$(comp | jq -c '.status.health // {}')" = '{}' ] && ready_cond | grep -q '^True/'; }
poll "4c. composition status.health is {} and the composition is Ready=True" 600 health_clear
ready_cond

# ---------------------------------------------------------------------------------------------------------------
log "tenancy rows: the composition has run without the host rule until here"
rows_red=0
row() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1"; echo "     want: $3"; echo "     got:  $2"; rows_red=$((rows_red + 1)); fi; }
api_resolved() { comp | jq -r '[.status.conditions[]? | select(.type == "ApiResolved")] | first | if . == null then "absent" else .status end'; }
api_why() { comp | jq -c '[.status.conditions[]? | select(.type == "ApiResolved") | {status, reason, message}] | first'; }
settle() { sleep 90; }   # three resyncs (30 s): a condition or a field that is about to change has changed
settle
api_why
row "T1. without the host rule: ApiResolved=True" "$(api_resolved)" True
row "T1. without the host rule: no status.tenantIsolation" "$(comp | jq -r '.status | has("tenantIsolation")')" false
sep_is() { [ "$(comp | jq -r '.status.tenantSeparation.state // ""')" = "$1" ]; }
if poll "T1b. without the host rule: status.tenantSeparation is off" 300 sep_is off; then :; else rows_red=$((rows_red + 1)); fi
row "T1. without the host rule: the composition is Ready" "$(comp | jq -r '[.status.conditions[]? | select(.type == "Ready")] | first | .status')" True
rules_on() {
K apply -f - <<EOF >/dev/null
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: $vc-tenant-isolation-tenants
  namespace: $tenant
  labels: {krateo.io/composition-id: "$uid"}   # as core-provider puts it on everything a composition renders
  annotations: {krateo.io/mark-label-key: "$hostkey", krateo.io/mark-label-value: "true"}
spec:
  podSelector:
    matchExpressions:
      - {key: $hostkey, operator: Exists}
      - {key: vcluster.loft.sh/namespace, operator: NotIn, values: [krateo-system, kube-system]}
  policyTypes: [Ingress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: tenant-ns-$vc.shop
  namespace: $tenant
  labels: {generate.kyverno.io/policy-name: krateo-tenant-network-isolation}
spec:
  podSelector: {matchLabels: {vcluster.loft.sh/namespace: shop}}
  policyTypes: [Ingress]
EOF
}
rules_on
isolation_filled() { comp | jq -e '.status.tenantIsolation | .ok == true and (.unknown == []) and (.missingRule == [])' >/dev/null; }
if poll "T2. with the host rule: status.tenantIsolation is filled, ok" 300 isolation_filled; then :; else rows_red=$((rows_red + 1)); fi
if poll "T2b. with the host rule: status.tenantSeparation is on" 300 sep_is on; then :; else rows_red=$((rows_red + 1)); fi
settle
row "T2. with the host rule: ApiResolved=True" "$(api_resolved)" True

# the same rule as the chart writes it once the platform key doesn't name the platform any more
end_entry="ci.$vc/$(K -n "$tenant" get networkpolicy "$vc-tenant-isolation-tenants" -o jsonpath='{.metadata.uid}')"
K -n "$tenant" annotate networkpolicy "$vc-tenant-isolation-tenants" krateo.io/separation=kept "krateo.io/separation-end-entry=$end_entry" krateo.io/separation-ignored-entries=ci.other >/dev/null
sep_kept() { comp | jq -e --arg e "$end_entry" '.status.tenantSeparation | .state == "kept" and .endEntry == $e and (.message | contains("still on") and contains($e) and contains("ci.other"))' >/dev/null; }
if poll "T2c. rule kept without the key: status.tenantSeparation says kept, the entry that ends it, and the entry that isn't used" 300 sep_kept; then :; else rows_red=$((rows_red + 1)); fi
comp | jq -c .status.tenantSeparation

log "6. all fifteen status fields of the component entry file, in the ready phase"
all_filled() { comp | jq -e '.status | (.url // "") != "" and (.plan // "") != "" and (.expiresAt // "") != "" and (.assistant // "") != "" and (.assistantReason // "") != "" and (.gitLogin // "") != ""
  and ((.runningImages // []) | length) > 0 and ((.runningImagesByComposition // []) | length) > 0 and (.childPlatform | type) == "object" and (.childAccess | type) == "object" and (.tenantIsolation | type) == "object" and (.tenantSeparation | type) == "object"' >/dev/null; }
poll "6. the composition's status carries url, plan, expiresAt, assistant, assistantReason, gitLogin, runningImages, runningImagesByComposition, childPlatform, childAccess, tenantIsolation and tenantSeparation" 600 all_filled
# keys sorted: the API server does not keep the order a controller wrote
st() { comp | jq -cS ".status | $1"; }
echo "status of the fifteen fields:"
for f in url plan expiresAt assistant assistantReason gitLogin health runningImages runningImagesByComposition childPlatform childAccess console ownerMembership tenantIsolation tenantSeparation; do echo "  status.$f = $(st ".$f")"; done
check "6. status.url is the route's hostname"                 "$(st .url)" '"https://ci-child.example.test"'
check "6. status.plan is the route's krateo.io/plan"          "$(st .plan)" '"trial"'
check "6. status.expiresAt is the route's trial-expires-at"   "$(st .expiresAt)" '"2099-01-01T00:00:00Z"'
check "6. status.assistant is the route's krateo.io/assistant" "$(st .assistant)" '"Off"'
check "6. status.assistantReason is the route's reason"       "$(st .assistantReason)" "\"switched off in the tenant's own settings\""
check "6. status.gitLogin is the route's krateo.io/git-login"  "$(st .gitLogin)" '"handed over"'
# The same expression on the live route with and without the annotation, judged by snowplow: a platform that hands out no login says nothing.
git_login_of() { # <jq edit of the portal stage>
  stages | jq -c "{api: {portal: (.portal | $1)}}" > "$work/git-login.json"
  sp_jq "$(jq -r '.statusDataTemplate[] | select(.forPath == "gitLogin") | .expression | ltrimstr("${") | rtrimstr("}")' "$work/entry.json")" "$work/git-login.json"
}
check "6. gitLogin's expression on the live route gives the annotation" "$(git_login_of .)" '"handed over"'
check "6. gitLogin's expression is empty for a route without the annotation" "$(git_login_of 'del(.items[0].metadata.annotations["krateo.io/git-login"])')" '""'
check "6. status.health is {} (or absent) while ready"        "$(st '(.health // {}) | . == {}')" true
check "6. status.runningImages are image digests of the live pods" \
  "$(st '(.runningImages | length > 0) and (.runningImages | all(test("sha256:[a-f0-9]{64}$")))')" true
check "6. status.runningImagesByComposition lists the platform's labelled pods (krateo-system) AND the tenant's own labelled pod in another namespace (shop), each with its kind, group, namespace and an image" \
  "$(st '.runningImagesByComposition | map({compositionId, group, kind, namespace, images: (.images | length)})')" \
  '[{"compositionId":"00000000-0000-0000-0000-0000000000aa","group":"composition.krateo.io","images":1,"kind":"Web","namespace":"krateo-system"},{"compositionId":"00000000-0000-0000-0000-0000000000bb","group":"composition.krateo.io","images":1,"kind":"Shop","namespace":"shop"}]'
check "6. status.childPlatform counts the live pods: at least the three, all Ready, none not Ready" \
  "$(st '.childPlatform | (.total >= 3) and (.ready == .total) and (.notReady == 0) and ((.notReadyPods // []) | length == 0)')" true
check "6. status.childAccess is the state ConfigMap, without a secret" \
  "$(st .childAccess)" '{"identity":"showback-reader","observedAt":"2026-12-22T00:00:00Z","secretRef":{"key":"kubeconfig","name":"ci-child-access"},"version":"v1"}'
check "6. status.tenantIsolation reads the host rule and the tenant's own rule: ok, no unknown namespace, no missing rule" \
  "$(st '.tenantIsolation | {ok, unknown, missingRule, closed, message: (.message | startswith("every namespace of the customer platform is a platform namespace or carries the tenant label"))}')" \
  '{"closed":[],"message":true,"missingRule":[],"ok":true,"unknown":[]}'
# planted: the same completeness test as all_filled, on the status without that field, is refused (a missing tenantIsolation cannot pass as "every field")
check "6. control for it: the real status passes the same test" \
  "$(comp | jq -e '.status | (.childAccess | type) == "object" and (.tenantIsolation | type) == "object"' >/dev/null && echo filled || echo missing)" filled
check "6. planted control: the status without tenantIsolation is not all filled" \
  "$(comp | jq 'del(.status.tenantIsolation)' | jq -e '.status | (.childAccess | type) == "object" and (.tenantIsolation | type) == "object"' >/dev/null && echo filled || echo missing)" missing
check "6. planted control: a wrong text is refused (status.gitLogin is not own Git connection)" "$(st '.gitLogin == "own Git connection"')" false
check "6. planted control: a wrong expectation is refused (status.plan is not standard)" "$(st '.plan == "standard"')" false

log "tenancy rows: the host rule is removed"
K -n "$tenant" delete networkpolicy "$vc-tenant-isolation-tenants" >/dev/null
settle; settle
api_why
row "T3. host rule removed: ApiResolved=True" "$(api_resolved)" True
if poll "T3b. host rule removed: status.tenantSeparation is off again" 300 sep_is off; then :; else rows_red=$((rows_red + 1)); fi
row "T3b. ... and holds no entry and no words any more" "$(comp | jq -c '.status.tenantSeparation | [.endEntry, .message]')" '["",""]'
row "T3b. ... and names the namespaces that aren't the platform's own, never one that is" \
  "$(comp | jq -c '.status.tenantSeparation.wouldBeTenants | [type, (map(select(. == "krateo-system" or . == "kube-system")) | length)]')" '["array",0]'
echo "OBSERVED T3b. status.tenantSeparation: $(comp | jq -c .status.tenantSeparation)"
echo "OBSERVED T3. status.tenantIsolation after the rule was removed: $(comp | jq -c '.status.tenantIsolation // "gone"')"
echo "OBSERVED T3. status.unrefreshedFields: $(comp | jq -c '.status.unrefreshedFields // []')"

mk_unready "$(pod_of snowplow)"
one_down() { live_equal && child_is '.ready == false and .components.snowplow == "NotReady" and .components.frontend == "Ready" and .components.authn == "Ready" and .message == "child portal not ready: snowplow is not Ready"'; }
poll_ready "4d. not ready again: only snowplow NotReady, ready:false (no latch); snowplow == jq" one_down
child | jq -c .
# the installer is still broken in this phase, so the pods message is followed by its cause (checked in 4b and 7)
snow_creating() { ready_cond | grep -q '^False/Creating/child portal not ready: snowplow is not Ready\(\.\|$\)'; }
poll "4d. composition goes Ready=False/Creating naming snowplow" 600 snow_creating
ready_cond

mk_ready "$(pod_of snowplow)"
poll_ready "4e. ready again after recovery; snowplow == jq" all_ready
poll "4e. composition is Ready=True again, status.health {}" 600 health_clear

# ---------------------------------------------------------------------------------------------------------------
log "7. the cause follows the child: shown while a part is not Ready and the installer is broken, gone by itself after the correction"
mk_unready "$(pod_of frontend)"
cause_shown() { health_msg | grep -q '^child portal not ready: frontend is not Ready. Cause: CompositionDefinition/installer is Unavailable: .*Hint: check tenant-isolation nodeResolverCIDRs'; }
poll "7a. frontend NotReady and the installer still broken: the cause is in status.health again" 600 cause_shown
# the correction: the stand-in's condition becomes True. Nothing else is touched: the reporter must notice by itself.
K -n "$tenant" exec "$(pod_of cause-standin)" -- touch /tmp/fixed
cause_gone() { [ "$(health_msg)" = "child portal not ready: frontend is not Ready" ]; }
poll "7b. after the correction the cause is gone from status.health by itself (state ok), the pod part remains" 900 cause_gone
health_msg
mk_ready "$(pod_of frontend)"
poll "7c. composition is Ready=True again, status.health {}" 600 health_clear
check "7c. planted control: the cause text is not in a healthy status" "$(comp | jq -r '.status | tostring | contains("misbehaving")')" false

# ---------------------------------------------------------------------------------------------------------------
log "2. the generated grants are namespaced Roles in the composition's namespace"
K -n "$ns" get compositiondefinition child-readiness-fixture -o json | jq -c .status.apiRefRBAC
check "2. status.apiRefRBAC.clusterWide is empty" \
  "$(K -n "$ns" get compositiondefinition child-readiness-fixture -o json | jq -c '(.status.apiRefRBAC.clusterWide // []) | length')" 0
check "2. status.apiRefRBAC.namespaces contains the composition's namespace" \
  "$(K -n "$ns" get compositiondefinition child-readiness-fixture -o json | jq -r --arg t "$tenant" '(.status.apiRefRBAC.namespaces // []) | index($t) != null')" true
can() { K auth can-i "$@" --as ci-nobody --as-group "$group" 2>&1 || true; }
check "2. a member of the composition's group can list pods in the composition's namespace"   "$(can list pods -n "$tenant")" yes
check "2. ... and vclusters there"                                                            "$(can list vclusters.composition.krateo.io -n "$tenant")" yes
check "2. ... and httproutes there"                                                           "$(can list httproutes.gateway.networking.k8s.io -n "$tenant")" yes
check "2. planted control: ... but not pods in another namespace"                             "$(can list pods -n default)" no
check "2. planted control: ... nor pods cluster-wide"                                         "$(can list pods -A)" no
check "2. planted control: ... nor secrets in the composition's namespace"                   "$(can list secrets -n "$tenant")" no
check "2. the same group reads the RESTAction (the cluster-scoped grant is observable, so the pods answers above are not blind)" \
  "$(can get restactions.templates.krateo.io/selfservice-status -n "$ns")" yes

[ "$rows_red" = 0 ] || fail "$rows_red tenancy row(s) red"
log "all checks passed"
