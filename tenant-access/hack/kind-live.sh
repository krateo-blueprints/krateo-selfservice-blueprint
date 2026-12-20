#!/usr/bin/env bash
# Live RBAC test of the tenant-access capability on a throw-away kind cluster that this script creates and
# deletes (trap). It renders the real chart and asks the API server (SubjectAccessReview, through
# `kubectl auth can-i --as`) what a tenant user may do.
#
# Stand-ins, said plainly: the tenant reader aggregating role and the per-namespace RoleBinding are normally
# produced by krateo-capability-roles (aggregation role + a Kyverno GeneratingPolicy). Neither is installed
# here; this script creates the same two objects by hand (an aggregating ClusterRole selecting the
# rbac.krateo.io/aggregate-to-tenant-reader label, and one namespaced RoleBinding per tenant namespace for
# User:<tenant>). What is real: the chart's ClusterRole and the API server's RBAC evaluation.
#
# Needs kind, kubectl, helm. Env: KIND_NODE_IMAGE (optional).
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
cluster="tenant-access-e2e-$$"
work="$(mktemp -d)"; kc="$work/kubeconfig"
trap 'kind delete cluster --name "$cluster" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
K() { kubectl --kubeconfig "$kc" --context "kind-$cluster" "$@"; }
fail() { echo "FAIL: $*"; exit 1; }
check() { # name got want
  if [ "$2" = "$3" ]; then echo "ok   $1"; else fail "$1: got '$2', want '$3'"; fi
}

kind create cluster --name "$cluster" --kubeconfig "$kc" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --wait 120s >/dev/null

# the chart, stamped like CI does
cp -R "$here" "$work/chart"; rm -rf "$work/chart/hack"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"; rm -f "$work/chart/Chart.yaml.bak"
helm template tenant-access "$work/chart" > "$work/capability.yaml"
grep -q '^kind: ClusterRoleBinding' "$work/capability.yaml" && fail "the chart renders a ClusterRoleBinding"
K apply -f "$work/capability.yaml" >/dev/null

# stand-ins for krateo-capability-roles
K apply -f - >/dev/null <<'Y'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: krateo-role-tenant-reader}
aggregationRule:
  clusterRoleSelectors:
    - matchLabels: {rbac.krateo.io/aggregate-to-tenant-reader: "true"}
rules: []
Y
for t in tenant-a tenant-b; do
  K create namespace "$t" >/dev/null
  K -n "$t" create rolebinding krateo-tenant-reader --clusterrole krateo-role-tenant-reader --user "$t" >/dev/null
  K -n "$t" run probe --image=registry.k8s.io/pause:3.10.2@sha256:f548e0e8e3dc1896ca956272154dde3314e8cc4fde0a57577ee9fa1c63f5baf4 --restart=Never >/dev/null
done

# the aggregation controller needs a moment to fold the rules in
for _ in $(seq 1 30); do
  [ "$(K get clusterrole krateo-role-tenant-reader -o json | jq '[.rules[]? | select(.resources? and (.resources|index("events")))] | length')" != 0 ] && break
  sleep 1
done

# note: `can-i get pods/log` means a pod NAMED log; subresources need --subresource
can() { K auth can-i "$@" 2>&1 || true; }
check "tenant A lists pods in its own namespace"           "$(can list pods -n tenant-a --as tenant-a)" yes
check "tenant A gets a pod in its own namespace"           "$(can get pods -n tenant-a --as tenant-a)" yes
check "tenant A cannot list pods in tenant B's namespace"  "$(can list pods -n tenant-b --as tenant-a)" no
check "tenant A cannot list pods cluster-wide"             "$(can list pods -A --as tenant-a)" no
check "tenant A cannot read secrets in its namespace"      "$(can get secrets -n tenant-a --as tenant-a)" no
check "tenant A cannot list secrets in tenant B"           "$(can list secrets -n tenant-b --as tenant-a)" no
check "tenant A cannot read pod logs"                      "$(can get pods --subresource=log -n tenant-a --as tenant-a)" no
check "tenant A cannot exec into pods"                     "$(can create pods --subresource=exec -n tenant-a --as tenant-a)" no
check "tenant A cannot delete pods"                        "$(can delete pods -n tenant-a --as tenant-a)" no
check "tenant B lists pods in its own namespace"           "$(can list pods -n tenant-b --as tenant-b)" yes
check "tenant B cannot list pods in tenant A's namespace"  "$(can list pods -n tenant-a --as tenant-b)" no

check "tenant A lists events in its own namespace"          "$(can list events -n tenant-a --as tenant-a)" yes
check "tenant A cannot list events in tenant B's namespace" "$(can list events -n tenant-b --as tenant-a)" no
check "tenant A cannot list events cluster-wide"            "$(can list events -A --as tenant-a)" no
check "tenant A cannot create events"                       "$(can create events -n tenant-a --as tenant-a)" no
check "tenant A cannot list events.k8s.io events"           "$(can list events.events.k8s.io -n tenant-a --as tenant-a)" no

# Alerts and Incidents: fixture CRDs stand in for alert-provider's and incident-provider's (same group, kinds and scope), so the
# reads below are real API calls and the RBAC decision is the API server's.
crd() { # plural kind scope
  K apply -f - >/dev/null <<Y
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: $1.observability.krateo.io}
spec:
  group: observability.krateo.io
  scope: $3
  names: {plural: $1, singular: $1, kind: $2, listKind: ${2}List}
  versions:
    - name: v1alpha1
      served: true
      storage: true
      schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}
Y
}
crd alerts Alert Namespaced; crd incidents Incident Namespaced; crd incidentapplies IncidentApply Namespaced; crd maintenancewindows MaintenanceWindow Cluster
for _ in $(seq 1 30); do K get alerts.observability.krateo.io -A >/dev/null 2>&1 && K get incidents.observability.krateo.io -A >/dev/null 2>&1 && break; sleep 1; done
for t in tenant-a tenant-b; do
  for kd in Alert Incident; do
    K apply -f - >/dev/null <<Y
apiVersion: observability.krateo.io/v1alpha1
kind: $kd
metadata: {name: $t-$(echo $kd | tr A-Z a-z), namespace: $t}
spec: {where: "SECRET-SQL-$t"}
Y
  done
done
for r in alerts incidents; do
  for v in get list watch; do
    check "tenant A may $v $r in its own namespace"          "$(can $v $r.observability.krateo.io -n tenant-a --as tenant-a)" yes
    check "tenant A may NOT $v $r in tenant B's namespace"   "$(can $v $r.observability.krateo.io -n tenant-b --as tenant-a)" no
  done
  check "tenant A may NOT list $r cluster-wide"              "$(can list $r.observability.krateo.io -A --as tenant-a)" no
  for v in create update patch delete deletecollection; do
    check "tenant A may NOT $v $r in its own namespace"      "$(can $v $r.observability.krateo.io -n tenant-a --as tenant-a)" no
  done
done
for v in get list create; do check "tenant A may NOT $v incidentapplies in its namespace" "$(can $v incidentapplies.observability.krateo.io -n tenant-a --as tenant-a)" no; done
check "tenant A may NOT list maintenancewindows"            "$(K auth can-i list maintenancewindows.observability.krateo.io --as tenant-a 2>/dev/null || true)" no
# the real calls, as the tenant: its own rows only, never the other tenant's
check "tenant A's alert list is its own alert"   "$(K get alerts.observability.krateo.io -n tenant-a --as tenant-a -o name)" "alert.observability.krateo.io/tenant-a-alert"
check "tenant A's incident list is its own"      "$(K get incidents.observability.krateo.io -n tenant-a --as tenant-a -o name)" "incident.observability.krateo.io/tenant-a-incident"
if K get alerts.observability.krateo.io -n tenant-b --as tenant-a >/dev/null 2>&1; then fail "tenant A listed tenant B's alerts"; else echo "ok   tenant A's list of tenant B's alerts is refused"; fi
if K get incidents.observability.krateo.io tenant-b-incident -n tenant-b --as tenant-a >/dev/null 2>&1; then fail "tenant A read tenant B's incident"; else echo "ok   tenant A's read of tenant B's incident is refused"; fi

# the real list call, as the tenant, returns the pod
check "tenant A's list call returns its pod" "$(K get pods -n tenant-a --as tenant-a -o name)" "pod/probe"
# no cluster-scoped binding exists for a tenant
check "no ClusterRoleBinding names a tenant" \
  "$(K get clusterrolebindings -o json | jq '[.items[] | select([.subjects[]? | .name] | any(. == "tenant-a" or . == "tenant-b"))] | length')" 0
echo "all checks passed"
