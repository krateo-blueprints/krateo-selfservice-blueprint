#!/usr/bin/env bash
# What removing a package leaves behind, on an empty cluster.
#   break-glass                 takes every active grant's binding with it (and does so with its controller already gone);
#   announcements               keeps its definition and the announcements;
#   child-platform-profile-crd  keeps its definition, and the profile package still removes and installs again, in either
#                               order of removal.
# MODE=helm does it with helm; MODE=composition does it through core-provider (each chart registered as a
# CompositionDefinition, installed and removed as a composition). Every row prints PASS or FAIL; NOTE lines state what
# was seen and are not judged. PLANTED=1 swaps the annotation (added to break-glass, taken out of the other two): every
# group must then have a FAIL.
#
#   MODE  helm (default) | composition.   CORE_PROVIDER_VERSION  needed for composition.   KUBE_CONTEXT optional.
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
MODE="${MODE:-helm}"; PLANTED="${PLANTED:-}"
ns=krateo-system
k() { if [ -n "${KUBE_CONTEXT:-}" ]; then kubectl --context "${KUBE_CONTEXT}" "$@"; else kubectl "$@"; fi; }
hm() { if [ -n "${KUBE_CONTEXT:-}" ]; then helm --kube-context "${KUBE_CONTEXT}" "$@"; else helm "$@"; fi; }
work="$(mktemp -d)"
failed=0
step() { printf '\n== %s (%s)\n' "$*" "$(date -u +%H:%M:%S)"; }
row() { if [ "$1" = 0 ]; then echo "PASS  $2"; else echo "FAIL  $2"; failed=$((failed+1)); fi; }
die() { echo "FAIL  setup: $*"; exit 1; }
waitfor() { local t="$1"; shift; local end=$(( $(date +%s) + t )); until "$@" >/dev/null 2>&1; do [ "$(date +%s)" -lt "$end" ] || return 1; sleep 3; done; }
uid_of() { k get "$@" -o jsonpath='{.metadata.uid}' 2>/dev/null; }

packages="break-glass announcements child-platform-profile-crd child-platform-profile"
crd_of() { case "$1" in break-glass) echo grants.breakglass.krateo.io;; announcements) echo announcements.selfservice.krateo.io;; *) echo childplatformprofiles.selfservice.krateo.io;; esac; }
values_of() { case "$1" in
  break-glass) printf 'pamHop: {serviceAccount: {name: ci-agp-pam-hop}}\nadminGroups: [admins]\ntesting: {allowShortDurations: true}\ncontroller: {intervalSeconds: 3}\n';;
  announcements) printf 'portal: {enabled: false}\n';;
  *) printf '{}\n';; esac; }

step "the three packages$([ -n "$PLANTED" ] && echo ' WITHOUT the annotation (planted)')"
for p in $packages; do
  d="${work}/src/$p"; mkdir -p "${work}/src"; cp -R "${here}/$p" "$d"
  sed -i 's/CHART_VERSION/0.0.1/g' "$d/Chart.yaml"
  if [ -n "$PLANTED" ]; then
    case "$p" in
      break-glass) sed -i 's/^  name: grants.breakglass.krateo.io$/&\n  annotations:\n    helm.sh\/resource-policy: keep/' "$d/templates/crd.yaml";;
      announcements|child-platform-profile-crd) sed -i '/resource-policy/d' "$d/templates/crd.yaml";;
    esac
  fi
  [ ! -f "$d/templates/crd.yaml" ] || echo "$p: keep lines in the definition: $(grep -c 'resource-policy' "$d/templates/crd.yaml")"
  helm package "$d" -d "${work}/charts" >/dev/null || die "package $p"
  values_of "$p" > "${work}/$p.values.yaml"
done
k create namespace "$ns" --dry-run=client -o yaml | k apply -f - >/dev/null
# The announcements chart renders RESTActions, a kind of the portal's: a stand-in definition lets it install.
k apply -f - <<'Y' || die "RESTAction stand-in"
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: restactions.templates.krateo.io}
spec:
  group: templates.krateo.io
  scope: Namespaced
  names: {kind: RESTAction, plural: restactions, singular: restaction}
  versions: [{name: v1, served: true, storage: true, schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}}]
Y

if [ "$MODE" = composition ]; then
  : "${CORE_PROVIDER_VERSION:?set CORE_PROVIDER_VERSION}"
  step "core-provider ${CORE_PROVIDER_VERSION}"
  hm upgrade --install core-provider-crds oci://ghcr.io/krateo-platformops/charts/core-provider-crds --version "${CORE_PROVIDER_VERSION}" -n "$ns" --wait --timeout 8m || die core-provider-crds
  hm upgrade --install core-provider oci://ghcr.io/krateo-platformops/charts/core-provider --version "${CORE_PROVIDER_VERSION}" -n "$ns" --set apiRefRBAC.enabled=false --wait --timeout 8m || die core-provider
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -keyout "${work}/tls.key" -out "${work}/tls.crt" -subj "/CN=chart-server.chart-server.svc" \
    -addext "subjectAltName=DNS:chart-server.chart-server.svc" 2>/dev/null
  k create namespace chart-server || die ns
  k -n chart-server create secret tls chart-tls --cert="${work}/tls.crt" --key="${work}/tls.key" || die tls
  k -n chart-server create configmap chart-files --from-file="${work}/charts" || die files
  printf 'server { listen 8443 ssl; ssl_certificate /tls/tls.crt; ssl_certificate_key /tls/tls.key; root /charts; }\n' > "${work}/default.conf"
  k -n chart-server create configmap nginx-conf --from-file=default.conf="${work}/default.conf" || die conf
  k apply -f - <<'Y' || die server
apiVersion: apps/v1
kind: Deployment
metadata: {name: chart-server, namespace: chart-server}
spec:
  selector: {matchLabels: {app: chart-server}}
  template:
    metadata: {labels: {app: chart-server}}
    spec:
      containers:
        - name: nginx
          image: public.ecr.aws/nginx/nginx:1.30.9-alpine@sha256:4707e485f8eeab13417ab3204bd04dcfd4e512bfec1ef2d61d60a51ec66f705b
          volumeMounts: [{name: conf, mountPath: /etc/nginx/conf.d}, {name: tls, mountPath: /tls}, {name: charts, mountPath: /charts}]
      volumes:
        - {name: conf, configMap: {name: nginx-conf}}
        - {name: tls, secret: {secretName: chart-tls}}
        - {name: charts, configMap: {name: chart-files}}
---
apiVersion: v1
kind: Service
metadata: {name: chart-server, namespace: chart-server}
spec: {selector: {app: chart-server}, ports: [{port: 443, targetPort: 8443}]}
Y
  k -n chart-server rollout status deploy/chart-server --timeout=300s || die rollout
  for p in $packages; do
    printf 'apiVersion: core.krateo.io/v1alpha1\nkind: CompositionDefinition\nmetadata: {name: %s, namespace: %s}\nspec:\n  chart: {url: "https://chart-server.chart-server.svc/%s-0.0.1.tgz", version: "0.0.1", insecureSkipVerifyTLS: true}\n' "$p" "$ns" "$p" | k apply -f - || die "register $p"
  done
  for p in $packages; do
    k -n "$ns" wait "compositiondefinition/$p" --for=condition=Ready --timeout=420s || { k -n "$ns" get compositiondefinition "$p" -o yaml; die "definition $p not Ready"; }
  done
fi

comp_res() { k -n "$ns" get compositiondefinition "$1" -o jsonpath='{.status.resource}.{.status.managed.group}'; }
cond() { k -n "$ns" get "$(comp_res "$1")" "$2" -o jsonpath="{.status.conditions[?(@.type==\"$3\")].$4}"; } # <package> <name> <type> <field>
# The profile release holds one object that reports no status, so core-provider answers Ready=Unknown, reason ZeroEvidence, for it
# (child-platform-profile/README.md). For that package exactly this answer on a reconciled release counts as installed, and any
# other state or reason does not.
comp_ready() {
  if [ "$1" = child-platform-profile ]; then
    [ "$(cond "$1" "$2" Synced status)" = True ] && [ "$(cond "$1" "$2" Ready status)" = Unknown ] && [ "$(cond "$1" "$2" Ready reason)" = ZeroEvidence ]
  else [ "$(cond "$1" "$2" Ready status)" = True ]; fi
}
install() { # <package> <name>
  if [ "$MODE" = helm ]; then hm upgrade --install "$2" "${work}/charts/$1-0.0.1.tgz" -n "$ns" -f "${work}/$1.values.yaml" --wait --timeout 6m
  else
    { printf 'apiVersion: %s\nkind: %s\nmetadata: {name: %s, namespace: %s}\n' \
        "$(k -n "$ns" get compositiondefinition "$1" -o jsonpath='{.status.apiVersion}')" "$(k -n "$ns" get compositiondefinition "$1" -o jsonpath='{.status.kind}')" "$2" "$ns"
      if grep -qx '{}' "${work}/$1.values.yaml"; then echo 'spec: {}'; else echo 'spec:'; sed 's/^/  /' "${work}/$1.values.yaml"; fi; } > "${work}/$2.cr.yaml"
    k apply -f "${work}/$2.cr.yaml" && waitfor 420 comp_ready "$1" "$2"
  fi
}
remove() { # <package> <name>
  if [ "$MODE" = helm ]; then hm uninstall "$2" -n "$ns" --wait --timeout 6m
  else k -n "$ns" delete "$(comp_res "$1")" "$2" --timeout=420s; fi
}

A() { k --as=admin-a --as-group=admins "$@"; }
B() { k --as=admin-b --as-group=admins --as-group=krateo:loa:2 "$@"; }
phase() { k get grants "$1" -o jsonpath='{.status.phase}'; }
bindings() { k get clusterrolebindings -o name | grep -c "/pam-$1-" ; }
policy_served() { ! A create --dry-run=server -f - <<'Y'
apiVersion: breakglass.krateo.io/v1alpha1
kind: Grant
metadata: {name: probe}
spec: {requester: admin-b, reason: probe, scope: view, duration: 40s}
Y
}
test_phase() { [ "$(k get grants "$1" -o jsonpath='{.status.phase}')" = "$2" ]; }
# one active grant of half an hour, so that nothing below is explained by the grant running out
active_grant() {
  waitfor 120 policy_served || return 1
  printf 'apiVersion: breakglass.krateo.io/v1alpha1\nkind: Grant\nmetadata: {name: g1}\nspec: {requester: admin-a, reason: test, scope: view, duration: 30m}\n' | A create -f - >/dev/null || return 1
  waitfor 90 test_phase g1 Requested || return 1
  B patch grants g1 --subresource=status --type=merge -p '{"status":{"phase":"Approved","approvedBy":"admin-b"}}' >/dev/null || return 1
  waitfor 90 test_phase g1 Active && [ "$(bindings g1)" = 1 ]
}
no_controller() { [ -z "$(k -n "$ns" get pods -l app=break-glass-controller -o name)" ]; }
# Through core-provider the composition's own reconcile upgrades the release, which puts the replica count back. So the
# composition is paused (the annotation core-provider offers for that) before the controller is scaled away, and the pause is
# lifted only after the removal has been asked for: a composition that is being deleted is uninstalled, not upgraded. A paused
# composition is not deleted, which is why the pause cannot stay.
paused() { [ "$(k -n "$ns" get "$(comp_res break-glass)" break-glass -o jsonpath='{.metadata.annotations.krateo\.io/paused}' 2>/dev/null)" = true ]; }
controller_down() { k -n "$ns" scale deploy/break-glass-controller --replicas=0 >/dev/null && no_controller; }
hold_controller_down() {
  if [ "$MODE" != helm ]; then k -n "$ns" annotate "$(comp_res break-glass)" break-glass krateo.io/paused=true --overwrite >/dev/null || return 1; fi
  waitfor 180 controller_down
}
remove_break_glass() {
  if [ "$MODE" = helm ] || ! paused; then remove break-glass break-glass; return; fi
  local res; res="$(comp_res break-glass)"
  k -n "$ns" delete "$res" break-glass --wait=false && k -n "$ns" annotate "$res" break-glass krateo.io/paused- &&
    k -n "$ns" wait --for=delete "$res/break-glass" --timeout=420s
}
no_binding() { [ "$(bindings g1)" = 0 ]; }
# <label>: remove break-glass and time, from the start of the removal, until the binding is gone
remove_and_time() {
  local t0 t1; t0=$(date +%s.%N)
  ( remove_break_glass >"${work}/remove.log" 2>&1; echo $? >"${work}/remove.rc" ) &
  local pid=$! end=$(( $(date +%s) + 420 )) came=0
  until no_binding; do [ "$(date +%s)" -lt "$end" ] || break; no_controller || came=1; sleep 0.5; done
  if [ "$1" = controller-gone ]; then row "$came" "$1: no controller pod appeared while the binding was still there"; fi
  t1=$(date +%s.%N); wait "$pid"
  [ "$(cat "${work}/remove.rc")" = 0 ]; row $? "$1: removed"
  if no_binding; then row 0 "$1: the binding is gone, $(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.1f", b-a}') s after the removal started"
  else sleep 120; no_binding; row $? "$1: the binding is gone (still $(bindings g1) after the removal and 120 s more)"; fi
}

for mode_case in running controller-gone; do
  step "break-glass with an active grant, controller $mode_case"
  install break-glass break-glass >/dev/null; row $? "$mode_case: installed"
  active_grant; row $? "$mode_case: an active grant with its binding"
  echo "NOTE  binding owner: $(k get clusterrolebindings -o json | jq -r '.items[] | select(.metadata.name|startswith("pam-g1-")) | .metadata.ownerReferences[] | .kind + "/" + .name')"
  if [ "$mode_case" = controller-gone ]; then
    hold_controller_down
    row $? "$mode_case: no controller pod before the removal"
    [ "$(bindings g1)" = 1 ]; row $? "$mode_case: the binding is there before the removal"
  fi
  remove_and_time "$mode_case"
  ! k get crd grants.breakglass.krateo.io >/dev/null 2>&1; row $? "$mode_case: the Grant definition and its grants are gone"
  k delete clusterrolebindings -l breakglass.krateo.io/grant=g1 >/dev/null 2>&1
done

step "break-glass, control: a binding without its owner reference, controller gone"
install break-glass break-glass >/dev/null; row $? "control: installed"
active_grant; row $? "control: an active grant with its binding"
hold_controller_down
row $? "control: no controller pod before the removal"
b="$(k get clusterrolebindings -o name | grep /pam-g1-)"
k patch "$b" --type=json -p '[{"op":"remove","path":"/metadata/ownerReferences"}]' >/dev/null; row $? "control: reference removed"
remove_break_glass >/dev/null 2>&1; row $? "control: removed"; sleep 60
[ "$(bindings g1)" = 1 ]; row $? "control: that binding is left, so the reference is what removes it"
k delete "$b" >/dev/null 2>&1

step "announcements: remove and install again"
crd=announcements.selfservice.krateo.io
install announcements announcements >/dev/null; row $? "announcements: installed"
k wait --for=condition=Established "crd/$crd" --timeout=60s >/dev/null
printf 'apiVersion: selfservice.krateo.io/v1alpha1\nkind: Announcement\nmetadata: {name: note, namespace: %s}\nspec: {severity: info, title: t, text: x, startsAt: "2030-01-01T00:00:00Z", endsAt: "2030-01-02T00:00:00Z"}\n' "$ns" | k apply -f - >/dev/null; row $? "announcements: one announcement"
cuid="$(uid_of crd $crd)"; ouid="$(uid_of announcements.selfservice.krateo.io note -n $ns)"
remove announcements announcements >/dev/null; row $? "announcements: removed"
sleep 45
[ -n "$cuid" ] && [ "$(uid_of crd $crd)" = "$cuid" ]; row $? "announcements: the definition is still there, the same one"
[ -n "$ouid" ] && [ "$(uid_of announcements.selfservice.krateo.io note -n $ns)" = "$ouid" ]; row $? "announcements: the announcement is still there, the same one"
install announcements announcements >/dev/null; row $? "announcements: installed again, same name"
[ -n "$ouid" ] && [ "$(uid_of announcements.selfservice.krateo.io note -n $ns)" = "$ouid" ]; row $? "announcements: same object"
remove announcements announcements >/dev/null
out="$(install announcements other 2>&1)"; rc=$?
echo "NOTE  announcements, installed under another name over the kept definition: exit $rc: $(printf '%s' "$out" | tail -2 | tr '\n' ' ' | cut -c1-300)"
if [ "$MODE" = helm ]; then
  [ "$rc" != 0 ]; row $? "announcements: another release name is refused while the definition belongs to the first"
  remove announcements other >/dev/null 2>&1
  # the hand-over the README names
  k annotate crd "$crd" meta.helm.sh/release-name=other "meta.helm.sh/release-namespace=$ns" --overwrite >/dev/null
  install announcements other >/dev/null; row $? "announcements: after the hand-over the other name installs"
  [ -n "$ouid" ] && [ "$(uid_of announcements.selfservice.krateo.io note -n $ns)" = "$ouid" ]; row $? "announcements: still the same announcement"
fi
remove announcements other >/dev/null 2>&1

crd=childplatformprofiles.selfservice.krateo.io
pc=child-platform-profile-crd; pp=child-platform-profile
default_there() { k get childplatformprofiles.selfservice.krateo.io default >/dev/null 2>&1; }
profile_spec() { k get childplatformprofiles.selfservice.krateo.io default -o json 2>/dev/null | jq -cS .spec; }
both() { install $pc "$1" >/dev/null && k wait --for=condition=Established "crd/$crd" --timeout=90s >/dev/null && install $pp "$2" >/dev/null && default_there; }
for order in "profile-first" "crd-first"; do
  step "profile: remove both ($order), install both again"
  both $pc $pp; row $? "$order: both installed, default exists"
  cuid="$(uid_of crd $crd)"
  if [ "$order" = profile-first ]; then
    remove $pp $pp >/dev/null; row $? "$order: profile removed"; remove $pc $pc >/dev/null; row $? "$order: definition package removed"
  else
    remove $pc $pc >/dev/null; row $? "$order: definition package removed"; remove $pp $pp >/dev/null; row $? "$order: profile removed"
  fi
  sleep 30
  ! default_there; row $? "$order: no default left behind"
  [ "$(uid_of crd $crd)" = "$cuid" ]; row $? "$order: the definition is still there"
  both $pc $pp; row $? "$order: both install again, same names"
  remove $pp $pp >/dev/null; remove $pc $pc >/dev/null
done
step "profile: the definition package removed alone while default is in use"
both $pc $pp; row $? "alone: both installed"
ouid="$(uid_of childplatformprofiles.selfservice.krateo.io default)"
remove $pc $pc >/dev/null; sleep 30
[ -n "$ouid" ] && [ "$(uid_of childplatformprofiles.selfservice.krateo.io default)" = "$ouid" ]; row $? "alone: default is still there, the same one"
install $pc $pc >/dev/null; row $? "alone: the definition package installs again over it"
remove $pp $pp >/dev/null; remove $pc $pc >/dev/null; sleep 30
step "profile: a new installation under other names, after both were removed"
if [ "$MODE" = helm ]; then
  both $pc $pp; row $? "new names: both installed under the first names"
  want="$(profile_spec)"
  remove $pp $pp >/dev/null; remove $pc $pc >/dev/null
  out="$(install $pc other-crd 2>&1)"; rc=$?
  echo "NOTE  definition package under another name over the kept definition: exit $rc: $(printf '%s' "$out" | tail -2 | tr '\n' ' ' | cut -c1-300)"
  [ "$rc" != 0 ]; row $? "new names: another release name is refused while the definition belongs to the first"
  remove $pc other-crd >/dev/null 2>&1
  # the hand-over the docs name
  k annotate crd "$crd" meta.helm.sh/release-name=other-crd "meta.helm.sh/release-namespace=$ns" --overwrite >/dev/null
  install $pc other-crd >/dev/null; row $? "new names: after the hand-over the other name installs"
  k wait --for=condition=Established "crd/$crd" --timeout=90s >/dev/null
  install $pp other-profile >/dev/null && default_there; row $? "new names: the profile package installs, default exists"
  [ -n "$want" ] && [ "$(profile_spec)" = "$want" ]; row $? "new names: the profile has the same values as before"
else
  both other-crd other-profile; rc=$?
  echo "NOTE  new names through core-provider: exit $rc, default $(default_there && echo there || echo missing), definition owned by release $(k get crd "$crd" -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}')"
fi

printf '\nrows failed: %d\n' "$failed"
[ "$failed" = 0 ]
