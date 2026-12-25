#!/usr/bin/env bash
# chart/files/keycloak-definition-handover.sh against a fake kubectl (real jq): every stop must happen BEFORE the first change, and the
# changes must come in the order keep -> ownership marks -> label. Run from the repository root.
set -uo pipefail
S=chart/files/keycloak-definition-handover.sh
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
cat > "$T/kubectl" <<'K'
#!/bin/bash
# state files in $FAKE: cds.json, app.json, cluster.json, crdvers, hocm (result of keycloak-handover), done (exists: second ConfigMap)
a="$*"
case "$a" in
  annotate*|label*|create*) echo "$a" >> "$FAKE/log"
     case "$a" in *"resource-policy=keep"*) echo keep > "$FAKE/keep";; esac
     case "$a" in create*) touch "$FAKE/done";; esac; exit 0 ;;
  "get configmap keycloak-definition-handover"*) [ -e "$FAKE/done" ]; exit $? ;;
  "get configmap child-sso-federation-keycloak-source"*"{.data.source}"*) [ -s "$FAKE/msrc" ] && printf '%s' "$(cat "$FAKE/msrc")"; exit 0 ;;
  "get configmap child-sso-federation-keycloak-source"*"{.data.chartVersion}"*) [ -s "$FAKE/mver" ] && printf '%s' "$(cat "$FAKE/mver")"; exit 0 ;;
  "get configmap keycloak-handover"*"dumpSha256"*) echo -n abc; exit 0 ;;
  "get configmap keycloak-handover"*) [ -s "$FAKE/hocm" ] && printf '%s' "$(cat "$FAKE/hocm")"; exit 0 ;;
  "get compositiondefinitions.core.krateo.io -n"*"-o json"*) if [ -e "$FAKE/cds2.json" ] && [ -e "$FAKE/seen" ]; then cat "$FAKE/cds2.json"; else touch "$FAKE/seen"; cat "$FAKE/cds.json"; fi ;;
  "get compositiondefinitions.core.krateo.io keycloak-config-kog"*) cat "$FAKE/keep" 2>/dev/null; exit 0 ;;
  "get jobs.batch -n"*"csso.krateo.io/step=preflight"*) if [ -e "$FAKE/jobs.json" ]; then cat "$FAKE/jobs.json"; else echo '{"items":[{"metadata":{"name":"csso-preflight-1"},"status":{"conditions":[{"type":"Complete","status":"True"}]}}]}'; fi ;;
  "api-versions"*) [ -e "$FAKE/crdvers" ] || { echo "error: discovery failed" >&2; exit 1; }; echo v1; while read -r v; do [ -n "$v" ] && echo "composition.krateo.io/$v"; done < "$FAKE/crdvers"; exit 0 ;;
  "get --raw /apis/composition.krateo.io/"*) echo '{"resources":[{"name":"keycloaks"},{"name":"keycloakconfigkogs"}]}' ;;
  "get keycloaks.composition.krateo.io keycloak"*"Ready"*) echo -n True ;;
  "get keycloaks.composition.krateo.io keycloak"*"metadata.uid"*) echo -n uid-app ;;
  "get keycloaks.composition.krateo.io keycloak"*"composition-definition-name"*) grep -o 'composition-definition-name=[^ ]*' "$FAKE/log" | tail -1 | cut -d= -f2 | tr -d '\n' ;;
  "get keycloaks.composition.krateo.io keycloak"*"-o json"*) cat "$FAKE/app.json" ;;
  "get keycloakconfigkogs"*) exit 0 ;;
  "get cluster.postgresql.cnpg.io"*"metadata.uid"*) echo -n uid-cl ;;
  "get cluster.postgresql.cnpg.io"*"-o json"*) cat "$FAKE/cluster.json" ;;
  "get pvc"*) echo "pvc-keycloak-db-1=uid-pvc" ;;
esac
K
chmod +x "$T/kubectl"
KC=oci://ghcr.io/krateo-blueprints/charts/keycloak; KOG=oci://ghcr.io/krateo-blueprints/charts/keycloak-config-kog
EXP='{"keycloak":{"name":"keycloak","instances":1},"db":{"cloudnativepg":{"clusterName":"keycloak-db","storage":{"size":"2Gi"}}},"bootstrapAdmin":{"enabled":true,"secret":{"create":false,"name":"keycloak-initial-admin"}}}'
fails=0
setup() { F="$T/f"; rm -rf "$F"; mkdir "$F"; export FAKE="$F"
  echo installer > "$F/msrc"; echo 0.6.0 > "$F/mver"; echo moved > "$F/hocm"; echo v0-16-0 > "$F/crdvers"
  cat > "$F/cds.json" <<J
{"items":[
 {"metadata":{"name":"keycloak"},"spec":{"chart":{"url":"$KC","version":"0.16.0"}},"status":{"conditions":[{"type":"Ready","status":"True"}]}},
 {"metadata":{"name":"keycloak-operator-blueprint","annotations":{"meta.helm.sh/release-name":"csso"}},"spec":{"chart":{"url":"$KC","version":"0.1.3"}},"status":{"conditions":[{"type":"Ready","status":"True"}]}},
 {"metadata":{"name":"keycloak-config-kog","annotations":{"meta.helm.sh/release-name":"csso"}},"spec":{"chart":{"url":"$KOG","version":"0.4.3"}},"status":{"conditions":[{"type":"Ready","status":"True"}]}}]}
J
  echo '{"spec":{"keycloak":{"name":"keycloak","instances":1},"db":{"cloudnativepg":{"clusterName":"keycloak-db","instances":1,"storage":{"size":"2Gi"}}},"bootstrapAdmin":{"enabled":true,"secret":{"create":false,"name":"keycloak-initial-admin"}}}}' > "$F/app.json"
  echo '{"spec":{"instances":1,"storage":{"size":"2Gi"}}}' > "$F/cluster.json"; : > "$F/log"; }
run() { PATH="$T:$PATH" NS=ns INSTALLER_RELEASE=inst FED_RELEASE=csso MARKER_FLOOR=0.5.2 EXPECTED="${EXP_OVERRIDE:-$EXP}" TERMINATION_LOG="$T/termlog" SETTLE_SECONDS=5 bash "$S" >"$T/out" 2>&1; echo $?; }
check() { # check <expect rc> <changes expected yes|no> <what>
  local rc; rc=$(run); local n; n=$(wc -l < "$FAKE/log" | tr -d ' ')
  local ok=1; [ "$rc" = "$1" ] || ok=0
  if [ "$2" = no ] && [ "$n" != 0 ]; then ok=0; fi
  if [ "$2" = yes ] && [ "$n" = 0 ]; then ok=0; fi
  # the verdict the host reads: relabelled only after a successful hand-over; every stop says stopped, with its reason
  local v; v=$(cat "$T/termlog" 2>/dev/null); rm -f "$T/termlog"
  case "$1:$v" in 0:result=relabelled\ definition=keycloak) ;; 1:result=stopped\ reason=*) ;; *) ok=0; echo "    verdict wrong: '$v'";; esac
  if [ $ok = 1 ]; then echo "PASS  $3"; else echo "FAIL  $3 (exit $rc, $n changes)"; sed 's/^/    /' "$T/out" | tail -4; fails=$((fails+1)); fi
}
setup; check 0 yes "everything matches: the application is handed over"
ord=$(grep -n "resource-policy=keep" "$FAKE/log" | head -1 | cut -d: -f1); own=$(grep -n "meta.helm.sh/release-name" "$FAKE/log" | head -1 | cut -d: -f1); lab=$(grep -n "composition-definition-name" "$FAKE/log" | head -1 | cut -d: -f1)
if [ -n "$ord" ] && [ "$ord" -lt "$own" ] && [ "$own" -lt "$lab" ]; then echo "PASS  order: keep, then the ownership marks, then the label"; else echo "FAIL  order ($ord $own $lab)"; fails=$((fails+1)); fi
grep -q "composition-definition-name=keycloak$" "$FAKE/log" && echo "PASS  the label names the installer's definition" || { echo "FAIL  label"; fails=$((fails+1)); }
n0=$(wc -l < "$FAKE/log"); run >/dev/null; [ "$(wc -l < "$FAKE/log")" = "$n0" ] && echo "PASS  re-run changes nothing" || { echo "FAIL  re-run changed something"; fails=$((fails+1)); }
setup; rm "$FAKE/hocm"; check 1 no "no verified database copy"
setup; echo "" > "$FAKE/hocm"; check 1 no "copy marker empty"
setup; python3 - "$FAKE/cds.json" <<'P'
import json,sys; d=json.load(open(sys.argv[1])); d['items']=[i for i in d['items'] if i['metadata']['name']!='keycloak']; json.dump(d,open(sys.argv[1],'w'))
P
check 1 no "the installer's definition for the chart is missing (only ours)"
setup; sed -i.bak 's/"version":"0.16.0"/"version":"0.13.9"/' "$FAKE/cds.json"; check 1 no "the installer's definition is below 0.14.0"
setup; python3 - "$FAKE/cds.json" <<'P'
import json,sys; d=json.load(open(sys.argv[1])); d['items'][0]['status']={'conditions':[]}; json.dump(d,open(sys.argv[1],'w'))
P
check 1 no "the installer's definition is not Ready"
setup; sed -i.bak 's/"name":"keycloak-operator-blueprint"/"name":"keycloak-operator-blueprint","deletionTimestamp":"2026-12-24T00:00:00Z"/' "$FAKE/cds.json"; check 1 no "a definition is being deleted"
setup; : > "$FAKE/crdvers"; check 1 no "the kind is served nowhere"
setup; echo vacuum > "$FAKE/crdvers"; check 1 no "the kind only has the placeholder version"
setup; rm -f "$FAKE/crdvers"; check 1 no "discovery cannot be read at all"
setup; sed -i.bak 's/"clusterName":"keycloak-db"/"clusterName":"other-db"/' "$FAKE/app.json"; check 1 no "a field differs (clusterName): nothing is repaired"
setup; sed -i.bak 's/"create":false/"create":true/' "$FAKE/app.json"; check 1 no "a field differs (bootstrapAdmin.secret.create)"
setup; sed -i.bak 's/"size":"2Gi"}}/"size":"1Gi"}}/' "$FAKE/cluster.json"; check 1 no "the Cluster's storage size differs from the application's"
setup; python3 - "$FAKE/cds.json" "$FAKE/cds2.json" <<'P'
import json,sys; d=json.load(open(sys.argv[1])); d['items'][0]['spec']['chart']['version']='0.17.0'; json.dump(d,open(sys.argv[2],'w'))
P
check 1 no "a definition changes version between the checks and the change: not moving in the same step"
setup; python3 - "$FAKE/cds.json" "$FAKE/cds2.json" <<'P'
import json,sys; d=json.load(open(sys.argv[1])); d['items'][2]['metadata']['resourceVersion']='99'; json.dump(d,open(sys.argv[2],'w'))
P
check 1 no "the config definition is touched between the checks and the change"
setup; rm "$FAKE/msrc" "$FAKE/mver"; check 1 no "federation marker missing: the release has not been applied with source installer"
setup; echo profile > "$FAKE/msrc"; check 1 no "federation marker says profile"
setup; echo 0.5.1 > "$FAKE/mver"; check 1 no "federation marker reports a version below the floor"
setup; echo 0.5.2 > "$FAKE/mver"; check 0 yes "federation marker at exactly the floor: handed over"
setup; echo '{"items":[{"metadata":{"name":"csso-preflight-2"},"status":{"active":1}}]}' > "$FAKE/jobs.json"; check 1 no "a preflight Job of the federation release is still running"
setup; echo '{"items":[{"metadata":{"name":"csso-preflight-2"},"status":{}}]}' > "$FAKE/jobs.json"; check 1 no "a preflight Job of the federation release has not started yet"
setup; echo '{"items":[{"metadata":{"name":"csso-preflight-0"},"status":{"conditions":[{"type":"Failed","status":"True"}]}},{"metadata":{"name":"csso-preflight-1"},"status":{"conditions":[{"type":"Complete","status":"True"}]}}]}' > "$FAKE/jobs.json"; check 0 yes "every preflight Job has ended (one failed, one complete): handed over"
echo "== definition handover: $fails failing"; [ "$fails" = 0 ]
