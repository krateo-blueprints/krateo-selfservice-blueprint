#!/usr/bin/env bash
# Proves templates/reserved-host-names.yaml against a real kube-apiserver (>= 1.30). helm-unittest cannot run CEL.
# Needs: kubectl with an admin kubeconfig (KUBECONFIG), helm. Installs the policy rendered from this checkout (enabled), creates throwaway namespaces and
# ServiceAccounts named like three platforms' syncers (vc-c1 in tenant-c1, vc-c2 in tenant-c2, vc-cloud in tenant-owner3: a platform NOT named like its namespace) and the pods' account vc-workload-cloud, and impersonates them. Everything it creates is deleted on exit.
#   refused: a Secret and a ConfigMap named <x>-x-<ns>-x-c1 in tenant-c1 for an administrator, a plain user with rights there, the syncer account of ANOTHER platform (vc-c2 in
#            tenant-c1), the syncer account of this platform used in ANOTHER host namespace; the 63-character form (52 characters, hyphen, 10 hex); a labelled namespace that
#            has no platform (generic form); the syncer's own account for a name of another platform; the account the customer's pods run under
#   admitted: the same names from the exact syncer account of the namespace (vc-c1 in tenant-c1); ordinary names (tenant-config, kube-root-ca.crt-copy, c1-certs,
#            sh.helm.release.v1.c1.v1, one -x- only, 63 characters without hex); the same names in a namespace without the tenant label
#   existing: an object with a reserved name made before the rule can still be updated and deleted
#   ordinary objects: a real helm install into tenant-c1 (release Secret, hook ConfigMap and Secret) is not hindered
# NEGATIVE_CONTROL=1 lets any service account through (a pattern over accounts); the run must then FAIL (exit 1).
# NEGATIVE_CONTROL=off removes the binding: every refusal line of the run must then FAIL.
# Usage: tenant-admission/hack/reserved-host-names-proof.sh
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
MSG="This name is reserved for objects of the platform inside this customer platform. Choose another name."
K=(kubectl --request-timeout=60s); fail=0; P=/tmp/rh-policy.yaml; W=/tmp/rh-chart; N1=tenant-c1; N2=tenant-c2; N3=tenant-owner3; NO=rh-odd; NU=rh-unlabelled
ok(){ echo "PASS $*"; }; bad(){ echo "FAIL $*"; fail=1; }
cleanup(){ "${K[@]}" delete -f "$P" --ignore-not-found >/dev/null 2>&1; helm uninstall rh-hook -n "$N1" >/dev/null 2>&1; "${K[@]}" delete ns "$N1" "$N2" "$N3" "$NO" "$NU" --ignore-not-found --wait=false >/dev/null 2>&1 || true; rm -rf "$W"; }
trap cleanup EXIT
rm -rf /tmp/rh-render && cp -R "$here" /tmp/rh-render && sed -i.b 's/CHART_VERSION/0.0.1/' /tmp/rh-render/Chart.yaml
helm template ta /tmp/rh-render --set reservedHostNames.enabled=true --show-only templates/reserved-host-names.yaml > "$P" || { echo "FAIL: render"; exit 1; }
if [ "${NEGATIVE_CONTROL:-}" = 1 ]; then sed -i.b "s/!(variables.translated || variables.shortened) ||/& request.userInfo.username.startsWith('system:serviceaccount:') ||/" "$P"; grep -q "shortened) || request.userInfo" "$P" || { echo "FAIL: the negative control was not planted"; exit 2; }; echo "negative control: any service account is let through"; fi
for n in "$N1" "$N2" "$N3" "$NO"; do "${K[@]}" create ns "$n" >/dev/null; "${K[@]}" label ns "$n" krateo.io/tenant=true >/dev/null; done; "${K[@]}" create ns "$NU" >/dev/null
for pair in "$N1:vc-c1" "$N2:vc-c2" "$N3:vc-cloud" "$N3:vc-workload-cloud"; do n=${pair%%:*}; sa=${pair##*:}; "${K[@]}" -n "$n" create sa "$sa" >/dev/null; done
# rights: every account may create secrets and configmaps in tenant-c1 and tenant-c2 (so only the rule decides)
for n in "$N1" "$N2" "$N3" "$NO" "$NU"; do
  "${K[@]}" -n "$n" create role rh-w --verb=create,get,update,delete --resource=secrets,configmaps >/dev/null
  for s in "$N1:vc-c1" "$N2:vc-c2" "$N3:vc-cloud" "$N3:vc-workload-cloud"; do "${K[@]}" -n "$n" create rolebinding "rh-$(tr ':' '-' <<<"$s")" --role=rh-w --serviceaccount="$s" >/dev/null; done
  "${K[@]}" -n "$n" create rolebinding rh-plain --role=rh-w --user=rh-plain-user >/dev/null
done
S1="--as=system:serviceaccount:$N1:vc-c1"; S2="--as=system:serviceaccount:$N2:vc-c2"; S3="--as=system:serviceaccount:$N3:vc-cloud"; W3="--as=system:serviceaccount:$N3:vc-workload-cloud"; PU="--as=rh-plain-user"
HASH63="$(printf 'a%.0s' $(seq 1 52))-0123456789"; NOHEX63="$(printf 'a%.0s' $(seq 1 52))-zzzzzzzzzz"
try(){ # kind ns name extra-args -> output of a server-side dry-run create
  if [ "$1" = secret ]; then "${K[@]}" -n "$2" create secret generic "$3" --from-literal=k=v --dry-run=server "${@:4}" 2>&1 || true
  else "${K[@]}" -n "$2" create configmap "$3" --from-literal=k=v --dry-run=server "${@:4}" 2>&1 || true; fi; }
refused(){ out=$(try "$2" "$3" "$4" "${@:5}"); if grep -qF "$MSG" <<<"$out" && ! grep -q "created" <<<"$out"; then ok "$1 refused"; else bad "$1 was not refused: $out"; fi; }
admitted(){ out=$(try "$2" "$3" "$4" "${@:5}"); if grep -q "created (server dry run)" <<<"$out" && ! grep -qF "$MSG" <<<"$out"; then ok "$1 admitted"; else bad "$1 was refused or failed: $out"; fi; }
# control, rule not installed: the reserved names are admitted; an object with a reserved name made before the rule
for kd in secret configmap; do admitted "control, no rule: $kd foo-x-tenant-bob-x-c1" $kd "$N1" foo-x-tenant-bob-x-c1; done
"${K[@]}" -n "$N1" create configmap early-x-tenant-bob-x-c1 --from-literal=k=v >/dev/null || bad "could not create the early object"
"${K[@]}" apply -f "$P" >/dev/null || { echo "FAIL: apply"; exit 1; }
sleep 8   # the policy is compiled and bound
if [ "${NEGATIVE_CONTROL:-}" = off ]; then "${K[@]}" delete validatingadmissionpolicybinding krateo-reserved-host-names >/dev/null; sleep 5; echo "negative control: the binding is removed, the rule is off"; fi
for kd in secret configmap; do
  refused "$kd, administrator, translated form" $kd "$N1" foo-x-tenant-bob-x-c1
  refused "$kd, plain user with rights, translated form" $kd "$N1" foo-x-tenant-bob-x-c1 $PU
  refused "$kd, syncer account of ANOTHER platform (vc-c2 in $N1)" $kd "$N1" foo-x-tenant-bob-x-c1 $S2
  refused "$kd, syncer account of this platform in ANOTHER host namespace ($N2)" $kd "$N2" foo-x-tenant-bob-x-c2 $S1
  refused "$kd, 63-character form (52 + hyphen + 10 hex)" $kd "$N1" "$HASH63"
  refused "$kd, labelled namespace without the prefix (generic form)" $kd "$NO" foo-x-tenant-bob-x-zz
  admitted "$kd, the platform's own syncer account (vc-c1 in $N1), translated form" $kd "$N1" foo-x-tenant-bob-x-c1 $S1
  admitted "$kd, the platform's own syncer account, 63-character form" $kd "$N1" "$HASH63" $S1
  refused "$kd, the syncer's own account for a name of another platform" $kd "$N1" foo-x-tenant-bob-x-c2 $S1
  admitted "$kd, platform not named like its namespace: its syncer (vc-cloud in $N3), translated form" $kd "$N3" foo-x-tenant-bob-x-cloud $S3
  admitted "$kd, platform not named like its namespace: its syncer, 63-character form" $kd "$N3" "$HASH63" $S3
  refused "$kd, platform not named like its namespace: administrator, translated form" $kd "$N3" foo-x-tenant-bob-x-cloud
  refused "$kd, the account the customer's pods run under (vc-workload-cloud), translated form" $kd "$N3" foo-x-tenant-bob-x-cloud $W3
  refused "$kd, the account the customer's pods run under, 63-character form" $kd "$N3" "$HASH63" $W3
  admitted "$kd, the other platform's own account in its namespace" $kd "$N2" foo-x-tenant-bob-x-c2 $S2
  for nm in tenant-config kube-root-ca.crt-copy c1-certs sh.helm.release.v1.c1.v1 foo-x-bar foo-x-c1 "$NOHEX63" vc-c1 x-x; do admitted "$kd, ordinary name $nm" $kd "$N1" "$nm"; done
  admitted "$kd, control: the reserved name in a namespace without the tenant label" $kd "$NU" foo-x-tenant-bob-x-c1
done
# an object with a reserved name that existed before the rule: update and delete still work (create only is covered, on purpose)
out=$("${K[@]}" -n "$N1" label configmap early-x-tenant-bob-x-c1 rh=1 --overwrite 2>&1 || true); if grep -q "labeled" <<<"$out"; then ok "an existing object with a reserved name can be updated"; else bad "update of the existing object: $out"; fi
out=$("${K[@]}" -n "$N1" delete configmap early-x-tenant-bob-x-c1 2>&1 || true); if grep -q "deleted" <<<"$out"; then ok "and deleted"; else bad "delete of the existing object: $out"; fi
# what the platform's own tools write there: a real helm install (release Secret, hook ConfigMap and Secret, ordinary names)
mkdir -p "$W/templates"; printf 'apiVersion: v2\nname: rh-hook\nversion: 0.1.0\n' > "$W/Chart.yaml"
cat > "$W/templates/hook.yaml" <<'Y'
apiVersion: v1
kind: ConfigMap
metadata: {name: rh-hook-config, annotations: {"helm.sh/hook": pre-install, "helm.sh/hook-delete-policy": before-hook-creation}}
data: {k: v}
---
apiVersion: v1
kind: Secret
metadata: {name: rh-hook-secret, annotations: {"helm.sh/hook": pre-install, "helm.sh/hook-delete-policy": before-hook-creation}}
stringData: {k: v}
---
apiVersion: v1
kind: ConfigMap
metadata: {name: rh-body}
data: {k: v}
Y
out=$(helm install rh-hook "$W" -n "$N1" 2>&1 || true); if grep -q "STATUS: deployed" <<<"$out"; then ok "helm install into the host namespace (release Secret, hook and chart objects) is not hindered"; else bad "helm install: $out"; fi
exit "$fail"
