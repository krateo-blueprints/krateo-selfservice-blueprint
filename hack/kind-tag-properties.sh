#!/usr/bin/env bash
# Tags as GitHub custom properties, end to end on a throw-away kind cluster this script creates and deletes, against a FAKE GitHub.
#
# What is real: oasgen-provider (the version in OASGEN_VER) and the github-provider-kog chart (GITHUB_PROVIDER_KOG_DIR, a checkout at a pinned
# commit) serving CustomProperty, RepoCustomPropertyValue and Repository; THIS repository's github-property-definitions and
# two github-provider-kog-config releases (kinds [CustomProperty] and [Repository, RepoCustomPropertyValue]), installed with helm; the app-with-repo chart (APP_WITH_REPO_DIR, a checkout at a pinned commit) rendered with
# the cluster's lookup (`helm template --dry-run=server`) against a composition carrying tags as labels and the ConfigMap cmp-tag-properties.
# What is a stand-in, said plainly: GitHub (fake.py from the github-provider-kog checkout, stdlib python in a pod; it STORES values_editable_by
# but does not enforce it, so that field is asserted on what the controller SENT and on the render, never on a refusal) and the composition
# controller (the AppWithRepo CRD is a stub that accepts any object; the composition is applied by hand with the labels a tenant would set).
#
# Asserts, each printing what it got and what it wanted:
#  1. definitions: one PUT per tag key, every body carrying values_editable_by=org_and_repo_actors and required=false, with the generated
#     regex / allowed_values; PLANTED CONTROL: the same render check fails on a copy of the chart with that field removed.
#  2. values land: one PATCH per labelled key, the fake holds exactly the labels' values; an unlabelled key is not set.
#  3. a value outside the definition (a single_select the label does not match) is refused 422 with GitHub's text and the CR is not Ready.
#  4. deleting a value CR unsets the property on the repository.
#  5. deleting a CustomProperty CR (annotated orphan) sends no DELETE and the definition stays on the fake.
#  6. a definition deleted on the fake (out of band) is PUT again by its CR, within the resync.
#  7. a value CR for a repository the fake answers 404 for can be deleted (the CR does not hang).
#
# Needs kind, kubectl, helm (>= 3.13), jq, yq, python3. Env: GITHUB_PROVIDER_KOG_DIR, APP_WITH_REPO_DIR (both required), OASGEN_VER (default 1.17.0),
# KIND_NODE_IMAGE (optional).
set -uo pipefail
export LC_ALL=C
here="$(cd "$(dirname "$0")/.." && pwd)"
kog="${GITHUB_PROVIDER_KOG_DIR:?set GITHUB_PROVIDER_KOG_DIR to a github-provider-kog checkout}"
app="${APP_WITH_REPO_DIR:?set APP_WITH_REPO_DIR to an app-with-repo-blueprint checkout}"
oasgen="${OASGEN_VER:-1.17.0}"
fake_py="$kog/hack/oasgen-validate/cpv/fake.py"
[ -f "$fake_py" ] || { echo "no fake at $fake_py"; exit 2; }
FAKE_IMAGE="mirror.gcr.io/library/python:3.12-alpine@sha256:c5ba3deef00c7758561a0f03c26f44f10589263d40e732b8748e0d1f38f6dd89"
cluster="tagprops-$$"; work="$(mktemp -d)"; kc="$work/kubeconfig"; NS=krateo-system
fails=0
trap 'kind delete cluster --name "$cluster" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
export KUBECONFIG="$kc"
ts() { date -u +%FT%TZ; }
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fails=$((fails + 1)); }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got [$2], want [$3]"; fi; }
die() { echo "FATAL: $*"; K -n "$NS" get pods 2>&1 | head -30; K get restdefinitions -A 2>&1 | head; exit 1; }
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" --request-timeout=60s "$@"; }
H() { helm --kubeconfig "$kc" --kube-context "kind-$cluster" "$@"; }

kind create cluster --name "$cluster" --kubeconfig "$kc" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --wait 5m || exit 2

# ---- the provider, the fake, the Configurations -----------------------------------------------------------------
K create ns "$NS" >/dev/null
H install oasgen-provider-crds oci://ghcr.io/krateo-platformops/charts/oasgen-provider-crds --version "$oasgen" -n "$NS" --wait --timeout 10m >/dev/null || die "oasgen crds"
H install oasgen-provider oci://ghcr.io/krateo-platformops/charts/oasgen-provider --version "$oasgen" -n "$NS" --wait --timeout 15m >/dev/null || die "oasgen"
K -n "$NS" create configmap fake-py --from-file=fake.py="$fake_py" >/dev/null
K apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: fake, namespace: $NS}
spec:
  replicas: 1
  selector: {matchLabels: {app: fake}}
  template:
    metadata: {labels: {app: fake}}
    spec:
      containers:
        - name: fake
          image: $FAKE_IMAGE
          command: ["python", "-u", "/app/fake.py"]
          ports: [{containerPort: 8080}]
          readinessProbe: {tcpSocket: {port: 8080}, periodSeconds: 2}
          volumeMounts: [{name: app, mountPath: /app}]
      volumes: [{name: app, configMap: {name: fake-py}}]
---
apiVersion: v1
kind: Service
metadata: {name: fake, namespace: $NS}
spec:
  selector: {app: fake}
  ports: [{port: 8080, targetPort: 8080}]
YAML
K -n "$NS" wait --for=condition=Available deploy/fake --timeout=5m >/dev/null || die "fake"
fx() { K -n "$NS" exec deploy/fake -- "$@"; }
ctl() { fx wget -q -T 5 -O /dev/null "http://127.0.0.1:8080/$1" 2>/dev/null || bad "fake unresponsive at $1"; }
# a real DELETE / out-of-band call the harness makes itself (busybox wget cannot DELETE): logged without "admin", so counted below by marker
fdelete() { fx python -c "import urllib.request,sys;r=urllib.request.Request('http://127.0.0.1:8080/'+sys.argv[1],method='DELETE');
try: urllib.request.urlopen(r)
except Exception as e: print(e)" "$1" >/dev/null; }
getlog() { K -n "$NS" logs deploy/fake --tail=-1 > "$work/fake.log" 2>&1; }
# win <jq filter over the sliced array> <from> <to>
win() { jq -sr --arg a "$2" --arg b "$3" '(map(.p) | index("/_marker/"+$a)) as $i | (map(.p) | index("/_marker/"+$b)) as $j | if $i == null or $j == null then "MISSING" else (.[$i:$j] | '"$1"') end' "$work/fake.log"; }
state() { fx wget -q -T 5 -O - "http://127.0.0.1:8080/_state/$1" 2>/dev/null | jq -cS '.properties'; }
defs() { fx wget -q -T 5 -O - "http://127.0.0.1:8080/_defs" 2>/dev/null | jq -c '.definitions'; }

stamp() { local d; d="$(mktemp -d)/$(basename "$1")"; cp -R "$1" "$d"; find "$d" \( -name Chart.yaml -o -name compositiondefinition.yaml \) -exec sed -i.bak 's/CHART_VERSION/0.0.0-ci/g;s/APP_VERSION/0.0.0-ci/g' {} + ; find "$d" -name '*.bak' -delete; echo "$d"; }
kogchart="$(stamp "$kog/chart")"
K -n "$NS" create secret generic org-token --from-literal=token=dummy-not-a-credential >/dev/null
K -n "$NS" create secret generic git-provider-credentials --from-literal=token=dummy-not-a-credential >/dev/null
H install github-provider-kog "$kogchart" -n "$NS" --set 'kinds={Repository,RepoCustomPropertyValue,CustomProperty}' --set githubBaseUrl=http://fake.$NS.svc.cluster.local:8080 --wait --timeout 10m >/dev/null || die "github-provider-kog"
for k in repository repocustompropertyvalue customproperty; do
  s=; for _ in $(seq 1 45); do s=$(K -n "$NS" get restdefinition "github-provider-kog-$k" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null); [ "$s" = True ] && break; sleep 20; done
  [ "$s" = True ] || die "RestDefinition $k not Ready"
  K -n "$NS" rollout status "deploy/github-provider-kog-$k-controller" --timeout=5m >/dev/null || die "controller $k"
done
ok "provider up at oasgen $oasgen"

# ---- the Configurations: two releases of github-provider-kog-config (kinds), one per cluster role ---------------------------------------
cfgchart="$(stamp "$kog/config-chart")"
H install cfg-parent "$cfgchart" -n "$NS" --set 'kinds={CustomProperty}' --set configurationName=github-property-definitions --set secretName=org-token >/dev/null || die "config release (parent)"
H install cfg-child "$cfgchart" -n "$NS" --set 'kinds={Repository,RepoCustomPropertyValue}' --set configurationName=github-blueprints-config --set secretName=git-provider-credentials >/dev/null || die "config release (child)"
chk "the config chart rendered the parent's and the child's Configurations (kinds)" "$(K -n "$NS" get custompropertyconfigurations.github.krateo.io/github-property-definitions repocustompropertyvalueconfigurations.github.krateo.io/github-blueprints-config repositoryconfigurations.github.krateo.io/github-blueprints-config -o name 2>&1 | wc -l | tr -d ' ')" 3

# ---- the definitions chart (this repository) ---------------------------------------------------------------------
defchart="$(stamp "$here/github-property-definitions")"
render_defs_check() { # <rendered yaml>: every CustomProperty sets values_editable_by=org_and_repo_actors and required=false; prints PASS/FAIL
  yq -N -r 'select(.kind == "CustomProperty") | [.spec.property_name, (.spec.values_editable_by // "-"), (.spec.required // "-" | tostring)] | @tsv' "$1" \
    | awk -F'\t' '{ n++; if ($2 != "org_and_repo_actors" || $3 != "false") f++ } END { print (n >= 1 && f == 0) ? "PASS" : "FAIL" }'; }
H template defs "$defchart" -n "$NS" --set org=probe-owner --set configurationName=github-property-definitions > "$work/defs.yaml"
chk "render: every definition is org_and_repo_actors and not required" "$(render_defs_check "$work/defs.yaml")" PASS
# PLANTED CONTROL: the same check must fail when the field is missing, or the check above proves nothing
sed '/values_editable_by:/d' "$work/defs.yaml" > "$work/defs-planted.yaml"
chk "control: the render check fails on a definition without values_editable_by" "$(render_defs_check "$work/defs-planted.yaml")" FAIL

ctl _marker/defstart
H install defs "$defchart" -n "$NS" --set org=probe-owner --set configurationName=github-property-definitions --wait --timeout 5m >/dev/null || die "definitions chart"
cpwait() { local r=-; for _ in $(seq 1 60); do r=$(K -n "$NS" get customproperty "$1" -o json 2>/dev/null | jq -r '[.status.conditions[]?|select(.type=="Ready")][0].status // "-"'); [ "$r" = True ] && break; sleep 10; done; echo "$r"; }
chk "the three CustomProperty CRs reach Ready" "$(cpwait tag-cost-center)/$(cpwait tag-owner)/$(cpwait tag-environment)" True/True/True
ctl _marker/defend; getlog
puts="$(win 'map(select(.m == "PUT")) | map({n: (.p | split("/") | last), b: .body})' defstart defend)"
chk "one PUT per tag key" "$(jq -r 'map(.n) | sort | join(",")' <<<"$puts")" "cost-center,environment,owner"
chk "every PUT body sends values_editable_by=org_and_repo_actors and required=false" "$(jq -r 'map(.b.values_editable_by == "org_and_repo_actors" and .b.required == false) | all' <<<"$puts")" true
chk "the fake holds the same on every definition" "$(defs | jq -r 'map(.values_editable_by == "org_and_repo_actors") | all')" true
chk "cost-center carries the policy's pattern and environment its allowed values" "$(defs | jq -rc '[.["cost-center"].regex, .environment.allowed_values] | tojson')" '["^[a-z0-9][a-z0-9-]{0,31}$",["dev","test","prod"]]'

# ---- the child side: the composition --------------------------------------------------------------------------------
# the AppWithRepo CRD stub, the tenant namespace and the platform ConfigMap (Repository is served so the app-with-repo render validates)
K apply -f - >/dev/null <<YAML
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: appwithrepoes.composition.krateo.io}
spec:
  group: composition.krateo.io
  scope: Namespaced
  names: {kind: AppWithRepo, listKind: AppWithRepoList, plural: appwithrepoes, singular: appwithrepo}
  versions:
    - name: v0-1-4
      served: true
      storage: true
      schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}
---
apiVersion: v1
kind: Namespace
metadata: {name: dev-team}
---
apiVersion: v1
kind: ConfigMap
metadata: {name: cmp-tag-properties, namespace: $NS}
data: {keys: "cost-center,owner,environment"}
YAML
K wait --for=condition=Established crd/appwithrepoes.composition.krateo.io --timeout=60s >/dev/null
ctl _admin/repo/shop-code
apply_composition() { # <environment label value>
  K apply -f - >/dev/null <<YAML
apiVersion: composition.krateo.io/v0-1-4
kind: AppWithRepo
metadata: {name: shop, namespace: dev-team, labels: {cost-center: b-100, owner: dev-team, environment: "$1"}}
spec: {}
YAML
}
render_values() { # prints the RepoCustomPropertyValue documents of the app-with-repo render, against the cluster
  local c; c="$(stamp "$app/chart")"
  H template shop "$c" -n dev-team --dry-run=server \
    --set repository.org=probe-owner --set repository.name=shop-code \
    --set global.compositionApiVersion=composition.krateo.io/v0-1-4 --set global.compositionKind=AppWithRepo \
    --set global.compositionNamespace=dev-team --set global.compositionName=shop 2>"$work/render.err" \
    | yq 'select(.kind == "RepoCustomPropertyValue")'; }
apply_composition prod
render_values > "$work/values.yaml"; [ -s "$work/values.yaml" ] || { cat "$work/render.err"; die "the app-with-repo render produced no RepoCustomPropertyValue"; }
chk "the render holds one value CR per labelled key" "$(yq -N -r '.spec.property_name' "$work/values.yaml" | sort | tr '\n' ' ')" "cost-center environment owner "
ctl _marker/valstart
K apply -n "$NS" -f "$work/values.yaml" >/dev/null || die "apply value CRs"
vwait() { local want="$1" end=$(( $(date +%s) + $2 )) got; while [ "$(date +%s)" -lt "$end" ]; do got="$(state shop-code)"; [ "$got" = "$want" ] && { echo yes; return; }; sleep 10; done; echo "no ($got)"; }
chk "values land: the fake holds exactly the labels' values" "$(vwait '{"cost-center":"b-100","environment":"prod","owner":"dev-team"}' 600)" yes
ctl _marker/valend; getlog
chk "one PATCH per key" "$(win 'map(select(.m == "PATCH" and (.p | test("/properties/values$")))) | length' valstart valend)" 3

# ---- a value the definition refuses ------------------------------------------------------------------------------
apply_composition qa
render_values > "$work/values-bad.yaml"
ctl _marker/badstart
K apply -n "$NS" -f "$work/values-bad.yaml" >/dev/null
sleep 120; ctl _marker/badend; getlog
chk "the refused value is a 422 with GitHub's text" "$(win 'map(select(.m == "PATCH" and .s == 422)) | map(.resp.message) | unique | first' badstart badend)" "Value 'qa' is not allowed for property 'environment'"
bready="$(K -n "$NS" get repocustompropertyvalue -o json | jq -r '[.items[] | select(.spec.property_name == "environment")][0] | [.status.conditions[]? | select(.type == "Ready")][0].status // "-"')"
chk "the CR carrying it is not Ready" "$([ "$bready" != True ] && echo notready || echo ready)" notready
chk "nothing was stored for it: the fake still holds environment=prod" "$(state shop-code | jq -r .environment)" prod

# ---- value delete unsets -----------------------------------------------------------------------------------------
ownercr="$(K -n "$NS" get repocustompropertyvalue -o json | jq -r '.items[] | select(.spec.property_name == "owner") | .metadata.name')"
K -n "$NS" delete repocustompropertyvalue "$ownercr" --timeout=300s >/dev/null 2>&1
chk "deleting a value CR unsets the property on the repository" "$(state shop-code | jq -r '.owner // "unset"')" unset

# ---- orphan: deleting a definition CR leaves GitHub alone --------------------------------------------------------------
ctl _marker/orphstart
K -n "$NS" delete customproperty tag-cost-center --timeout=300s >/dev/null 2>&1
ctl _marker/orphend; getlog
chk "no DELETE was sent for the orphaned definition" "$(win 'map(select(.m == "DELETE")) | length' orphstart orphend)" 0
chk "the definition is still on the fake" "$(defs | jq -r 'has("cost-center")')" true

# ---- a definition deleted on GitHub is put back -----------------------------------------------------------------------
ctl _marker/reputstart
fdelete orgs/probe-owner/properties/schema/environment
chk "control: the definition is gone from the fake after the out-of-band delete" "$(defs | jq -r 'has("environment")')" false
end=$(( $(date +%s) + 900 )); back=no
while [ "$(date +%s)" -lt "$end" ]; do [ "$(defs | jq -r 'has("environment")')" = true ] && { back=yes; break; }; sleep 15; done
ctl _marker/reputend; getlog
chk "the CustomProperty CR puts the deleted definition back within 15 minutes" "$back" yes

# ---- a value CR for a repository GitHub answers 404 for can still be deleted ----------------------------------------------
K apply -f - >/dev/null <<YAML
apiVersion: github.krateo.io/v2022-11-28
kind: RepoCustomPropertyValue
metadata: {name: gone-repo-owner, namespace: $NS}
spec: {configurationRef: {name: github-blueprints-config, namespace: $NS}, owner: probe-owner, repo: gone-repo, property_name: owner, value: dev-team}
YAML
sleep 90
K -n "$NS" delete repocustompropertyvalue gone-repo-owner --wait=false >/dev/null 2>&1
gone=no; for _ in $(seq 1 30); do K -n "$NS" get repocustompropertyvalue gone-repo-owner >/dev/null 2>&1 || { gone=yes; break; }; sleep 10; done
chk "a value CR whose repository is 404 does not hang on delete (5 minutes)" "$gone" yes

echo "[$(ts)] done, $fails failure(s)"
[ "$fails" = 0 ] || { echo "--- diagnostics"; K -n "$NS" get customproperty,repocustompropertyvalue -o wide 2>&1 | head -30; K -n "$NS" logs deploy/fake --tail=40 2>&1 | cut -c1-300; exit 1; }
