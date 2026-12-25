#!/usr/bin/env bash
# The verdict Job's TLS to ClickHouse (verdict.clickhouse.tls), live, on a disposable local kind cluster: the REAL verdict binary (built here
# from blueprint-sandbox-runner, put into a small image, loaded into kind, never pushed) calls a REAL ClickHouse server that answers on
# plain HTTP (8123) and on HTTPS (8443) with a certificate signed by a throwaway CA generated here. The server's /sandbox-verdict answer is a
# stand-in handler (a predefined query that echoes run_id and blueprint and says pass); what is proven is the transport and the trust, not
# the platform's verdict query (hack/kind-l3.sh proves that against the platform's own fixture).
#
# Each arm is a verdict Job built as the run policy builds it with tls on or off (same env names, the Secret at /clickhouse, the CA
# ConfigMap mounted OPTIONAL and read-only at the mount path, ServiceAccount sandbox-verdict, the RBAC this chart renders):
#   off         tls off, server-url http, no CA ConfigMap                           -> pass, a result ConfigMap (as before)
#   right-ca    tls on, https, ConfigMap krateo-internal-ca = the CA that signed the server  -> pass
#   wrong-ca    tls on, https, the ConfigMap holds ANOTHER CA                       -> no result; the log says the certificate is not signed by that CA
#   no-cm       tls on, https, the ConfigMap does not exist                         -> the pod STARTS (optional mount), no result; the log says "certificate missing: ca.crt of ConfigMap ..."
#   bad-pem     tls on, https, ca.crt holds no certificate                          -> no result; the log says the file holds no PEM certificate
#   http-url    tls on, server-url http                                              -> no result, no call; the log says the address is not https
#   wrong-host  tls on, https to a name the certificate does not hold, right CA      -> no result; the log says the host name does not match
# and, from this chart's render: the NetworkPolicy sandbox-verdict-clickhouse names 8123 only with tls off and 8123 + 8443 with tls on.
# kind's default CNI (kindnet) enforces no NetworkPolicy, so the rule is checked as an object (as hack/kind-egress.sh does), not as traffic.
# A planted control (an expectation that is wrong on purpose) must turn the script red.
#
#   usage: SCRATCH=<empty dir> bash blueprint-sandbox/hack/kind-ch-tls.sh      (on a disposable machine, as root or with docker access)
#
# One script holds the cluster's whole life; every kubectl and helm call names --kubeconfig and --context. The ClickHouse login is
# made up here for the one test; the logs are checked to hold no password.
set -uo pipefail
: "${SCRATCH:?an empty scratch directory}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
REPO=$(cd "$HERE/.." && pwd)
NAME=${NAME:-bpsbx-chtls}
KC="$SCRATCH/kubeconfig"; CTX="kind-$NAME"
CLICKHOUSE_IMAGE=${CLICKHOUSE_IMAGE:-mirror.gcr.io/clickhouse/clickhouse-server:26.11.25.11@sha256:4f474ff215a7c996cc6d780ec13d371fac5ebbd72a3109c20a355256cb685699}
BUSYBOX_IMAGE=${BUSYBOX_IMAGE:-mirror.gcr.io/library/busybox:1.38.0@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5}
IMG=chtls/verdict:ci
RNS=krateo-sandbox; VNS=krateo-sandbox-verdict; CNS=chtls
k() { kubectl --kubeconfig "$KC" --context "$CTX" "$@"; }
h() { helm --kubeconfig "$KC" --kube-context "$CTX" "$@"; }
N=0 FAILS=0 PLANTED=0
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
expect() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi; }
waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }
step() { echo; echo "== $* =="; }
cleanup() {
  rc=$?
  echo; echo "== delete the cluster $NAME =="
  kind delete cluster --name "$NAME" 2>&1 | tail -1
  if kind get clusters 2>/dev/null | grep -qx "$NAME"; then echo "FAIL  cluster $NAME still exists"; rc=1; else echo "PASS  cluster $NAME is gone"; fi
  [ "$FAILS" = 0 ] || rc=1
  echo "TOTAL: $N checks, $FAILS failed (planted controls seen red: $PLANTED of 1)"
  exit "$rc"
}
trap cleanup EXIT
S="$SCRATCH/w"; mkdir -p "$S"

step "0. The image: the verdict binary, built from the sources of this tree"
GOIMG=${GOIMG:-mirror.gcr.io/library/golang:1.27.5@sha256:3e9fdd830830e9c6005d172aefd8a14aa1fd193c9975c6cb244b7810173f6d1a}
mkdir -p "$S/img"
docker run --rm -v "$REPO/blueprint-sandbox-runner:/src" -v "$S/img:/out" -w /src -e CGO_ENABLED=0 -e GOFLAGS=-buildvcs=false "$GOIMG" \
  go build -trimpath -ldflags="-s -w" -o /out/verdict ./cmd/verdict >"$S/build.log" 2>&1 && pass "the verdict binary builds" || { fail "the verdict binary does not build"; tail -5 "$S/build.log"; exit 1; }
printf 'FROM %s\nCOPY verdict /verdict\nUSER 100:100\nENTRYPOINT ["/verdict"]\n' "$BUSYBOX_IMAGE" > "$S/img/Dockerfile"
docker build -q -t "$IMG" "$S/img" >/dev/null 2>&1 && pass "the test image is made" || { fail "image"; exit 1; }

step "1. Throwaway CAs and a server certificate (made here, kept only in $S)"
mkca() { # mkca <name>
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "$S/$1.key" -out "$S/$1.crt" -days 2 -subj "/CN=$1" >/dev/null 2>&1
}
mkca ca-good; mkca ca-other
SAN="DNS:chtls-clickhouse,DNS:chtls-clickhouse.$CNS,DNS:chtls-clickhouse.$CNS.svc,DNS:chtls-clickhouse.$CNS.svc.cluster.local"
openssl req -newkey rsa:2048 -nodes -keyout "$S/srv.key" -out "$S/srv.csr" -subj "/CN=chtls-clickhouse" >/dev/null 2>&1
printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth\n' "$SAN" > "$S/srv.ext"
openssl x509 -req -in "$S/srv.csr" -CA "$S/ca-good.crt" -CAkey "$S/ca-good.key" -CAcreateserial -out "$S/srv.crt" -days 2 -extfile "$S/srv.ext" >/dev/null 2>&1
[ -s "$S/srv.crt" ] && pass "the server certificate is signed by the good CA" || { fail "no server certificate"; exit 1; }
PW=$(openssl rand -hex 12)
PWHASH=$(printf '%s' "$PW" | sha256sum | cut -d' ' -f1)

step "2. The kind cluster and the image in it"
kind create cluster --name "$NAME" --kubeconfig "$KC" --image "${KIND_NODE_IMAGE:-mirror.gcr.io/kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}" --wait 180s >/dev/null 2>&1 && pass "cluster $NAME is up" || { fail "kind create"; exit 1; }
kind load docker-image "$IMG" --name "$NAME" >/dev/null 2>&1 && pass "the image is loaded into kind" || { fail "kind load"; exit 1; }

step "3. A real ClickHouse server with HTTP 8123 and HTTPS 8443 (namespace $CNS)"
k create ns "$CNS" >/dev/null
k -n "$CNS" create secret generic chtls-tls --from-file=tls.crt="$S/srv.crt" --from-file=tls.key="$S/srv.key" >/dev/null
cat > "$S/tls.xml" <<'XML'
<clickhouse>
  <https_port>8443</https_port>
  <openSSL>
    <server>
      <certificateFile>/etc/clickhouse-tls/tls.crt</certificateFile>
      <privateKeyFile>/etc/clickhouse-tls/tls.key</privateKeyFile>
      <verificationMode>none</verificationMode>
      <loadDefaultCAFile>false</loadDefaultCAFile>
      <preferServerCiphers>true</preferServerCiphers>
    </server>
  </openSSL>
  <http_handlers>
    <rule>
      <url>/sandbox-verdict</url>
      <methods>GET</methods>
      <handler>
        <type>predefined_query_handler</type>
        <query>SELECT 'pass' AS verdict, CAST([], 'Array(Tuple(metric String, reason String))') AS reasons, toString(now()) AS evaluated_at, {run_id:String} AS run_id, {blueprint:String} AS blueprint FORMAT JSONEachRow</query>
      </handler>
    </rule>
    <defaults/>
  </http_handlers>
</clickhouse>
XML
cat > "$S/user.xml" <<XML
<clickhouse><users><sandbox-reader><password_sha256_hex>$PWHASH</password_sha256_hex><networks><ip>::/0</ip></networks><profile>default</profile><quota>default</quota></sandbox-reader></users></clickhouse>
XML
k -n "$CNS" create cm chtls-config --from-file=tls.xml="$S/tls.xml" >/dev/null
k -n "$CNS" create cm chtls-users --from-file=sandbox-reader.xml="$S/user.xml" >/dev/null
cat <<YAML | k apply -f - >/dev/null
apiVersion: apps/v1
kind: Deployment
metadata: {name: chtls-clickhouse, namespace: $CNS}
spec:
  replicas: 1
  selector: {matchLabels: {app: chtls-clickhouse}}
  template:
    metadata: {labels: {app: chtls-clickhouse}}
    spec:
      containers:
        - name: clickhouse
          image: $CLICKHOUSE_IMAGE
          ports: [{containerPort: 8123}, {containerPort: 8443}]
          volumeMounts:
            - {name: tls, mountPath: /etc/clickhouse-tls, readOnly: true}
            - {name: config, mountPath: /etc/clickhouse-server/config.d/tls.xml, subPath: tls.xml, readOnly: true}
            - {name: users, mountPath: /etc/clickhouse-server/users.d/sandbox-reader.xml, subPath: sandbox-reader.xml, readOnly: true}
      volumes:
        - {name: tls, secret: {secretName: chtls-tls, defaultMode: 0444}}
        - {name: config, configMap: {name: chtls-config}}
        - {name: users, configMap: {name: chtls-users}}
---
apiVersion: v1
kind: Service
metadata: {name: chtls-clickhouse, namespace: $CNS}
spec: {selector: {app: chtls-clickhouse}, ports: [{name: http, port: 8123, targetPort: 8123}, {name: https, port: 8443, targetPort: 8443}]}
---
apiVersion: v1
kind: Service
metadata: {name: chtls-other, namespace: $CNS}
spec: {selector: {app: chtls-clickhouse}, ports: [{name: https, port: 8443, targetPort: 8443}]}
YAML
waitFor 120 k -n "$CNS" exec deploy/chtls-clickhouse -- clickhouse-client --query 'SELECT 1' && pass "ClickHouse answers" || { fail "ClickHouse did not answer"; k -n "$CNS" logs deploy/chtls-clickhouse --tail=30; exit 1; }
waitFor 30 k -n "$CNS" exec deploy/chtls-clickhouse -- bash -c 'exec 3<>/dev/tcp/127.0.0.1/8443' && pass "ClickHouse listens on 8443 as well" || fail "ClickHouse does not listen on 8443"

step "4. The namespaces and the RBAC this chart renders for the verdict Job"
k create ns "$RNS" >/dev/null; k create ns "$VNS" >/dev/null
CHART="$S/chart"; mkdir -p "$CHART"; cp -R "$HERE/." "$CHART/"; sed -i 's/^version: .*/version: 0.0.1/' "$CHART/Chart.yaml"
VALS=(-f "$CHART/ci/render-values.yaml" --set runner.mode=real)
h template x "$CHART" "${VALS[@]}" -s templates/verdict-rbac.yaml > "$S/rbac.yaml" 2>"$S/rbac.err" || { fail "the RBAC does not render"; cat "$S/rbac.err"; exit 1; }
# only the verdict's own objects: the ServiceAccount, the two Roles and their bindings (not the namespace, kept by the chart, nor Kyverno's bindings)
python3 - "$S/rbac.yaml" > "$S/rbac-verdict.yaml" <<'PY'
import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1])):
    if not d: continue
    n = d["metadata"]["name"]
    if d["kind"] in ("ServiceAccount", "Role", "RoleBinding") and n in ("sandbox-verdict", "sandbox-verdict-runner-status", "sandbox-verdict-result"):
        print("---"); print(yaml.safe_dump(d))
PY
k apply -f "$S/rbac-verdict.yaml" >/dev/null && pass "the verdict Job's account and Roles are applied" || { fail "rbac apply"; exit 1; }

step "5. The NetworkPolicy of this chart: the old port alone with tls off, both ports with tls on"
np() { h template x "$CHART" "${VALS[@]}" "$@" -s templates/verdict-networkpolicy.yaml | python3 -c 'import sys,yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d["metadata"]["name"]=="sandbox-verdict-clickhouse": print(sorted(p["port"] for p in d["spec"]["egress"][0]["ports"]))'; }
expect "$(np)" "[8123]" "tls off allows 8123 only"
expect "$(np --set verdict.clickhouse.tls.enabled=true)" "[8123, 8443]" "tls on allows the old port and the encrypted port together"

step "6. The verdict Job, arm by arm"
RUN=0
MOUNT=/etc/clickhouse-ca
arm() { # arm <name> <server-url> <tls: on|off> <ca: good|other|garbage|none> <want: pass|refused> <log fragment for refused>
  local name=$1 url=$2 tls=$3 ca=$4 want=$5 frag=${6:-}
  RUN=$((RUN+1)); local run; run=$(printf 'r%012x' $((0x384d24863456 + RUN)))
  k -n "$VNS" delete secret clickhouse-sandbox-endpoint >/dev/null 2>&1
  k -n "$VNS" delete cm krateo-internal-ca >/dev/null 2>&1
  k -n "$VNS" create secret generic clickhouse-sandbox-endpoint --from-literal=server-url="$url" --from-literal=username=sandbox-reader --from-literal=password="$PW" >/dev/null
  case "$ca" in
    good) k -n "$VNS" create cm krateo-internal-ca --from-file=ca.crt="$S/ca-good.crt" >/dev/null ;;
    other) k -n "$VNS" create cm krateo-internal-ca --from-file=ca.crt="$S/ca-other.crt" >/dev/null ;;
    garbage) k -n "$VNS" create cm krateo-internal-ca --from-literal=ca.crt="not a certificate" >/dev/null ;;
  esac
  local tlsenv="" tlsvol="" tlsmount=""
  if [ "$tls" = on ]; then
    tlsenv='            - {name: TLS_ENABLED, value: "true"}
            - {name: CA_FILE, value: '$MOUNT'/ca.crt}
            - {name: CA_CONFIGMAP, value: krateo-internal-ca}'
    tlsmount="            - {name: clickhouse-ca, mountPath: $MOUNT, readOnly: true}"
    tlsvol="        - {name: clickhouse-ca, configMap: {name: krateo-internal-ca, defaultMode: 292, optional: true}}"
  fi
  # the runner Job the verdict Job waits for: already complete
  cat <<YAML | k apply -f - >/dev/null
apiVersion: batch/v1
kind: Job
metadata: {name: sandbox-runner-$run, namespace: $RNS}
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers: [{name: r, image: $BUSYBOX_IMAGE, command: ["true"]}]
YAML
  waitFor 60 k -n "$RNS" wait --for=condition=complete "job/sandbox-runner-$run" --timeout=2s || { fail "$name: the stand-in runner Job did not complete"; return; }
  # the verdict Job as the run policy builds it
  cat <<YAML | k apply -f - >/dev/null
apiVersion: batch/v1
kind: Job
metadata: {name: sandbox-verdict-$run, namespace: $VNS, labels: {krateo.io/sandbox-run-id: $run, krateo.io/sandbox-role: verdict}}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 120
  template:
    metadata: {labels: {krateo.io/sandbox-run-id: $run, krateo.io/sandbox-role: verdict}}
    spec:
      serviceAccountName: sandbox-verdict
      restartPolicy: Never
      securityContext: {runAsNonRoot: true, runAsUser: 100, fsGroup: 100, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: verdict
          image: $IMG
          imagePullPolicy: Never
          command: ["/verdict"]
          env:
            - {name: RUN_ID, value: "$run"}
            - {name: BLUEPRINT, value: web}
            - {name: RUNNER_NAMESPACE, value: $RNS}
            - {name: RUNNER_JOB, value: "sandbox-runner-$run"}
            - {name: RESULT_NAMESPACE, value: $VNS}
            - {name: RESULT_TTL, value: 2h}
            - {name: SANDBOX_DEADLINE, value: "2026-12-05T08:15:00Z"}
            - {name: METERING, value: adapter}
            - {name: DECLARED, value: '[{"name":"a","unit":"u","kind":"gauge"}]'}
            - {name: WAIT_TIMEOUT, value: "60"}
            - {name: CALL_TIMEOUT, value: "15"}
            - {name: ATTEMPTS, value: "1"}
            - {name: RETRY_SECONDS, value: "0"}
            - {name: ENDPOINT_SECRET, value: clickhouse-sandbox-endpoint}
$tlsenv
          resources: {requests: {cpu: 10m, memory: 32Mi}, limits: {cpu: 200m, memory: 128Mi}}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          volumeMounts:
            - {name: clickhouse, mountPath: /clickhouse, readOnly: true}
$tlsmount
      volumes:
        - {name: clickhouse, secret: {secretName: clickhouse-sandbox-endpoint, defaultMode: 288, optional: true}}
$tlsvol
YAML
  local state=""
  for _ in $(seq 1 60); do
    state=$(k -n "$VNS" get job "sandbox-verdict-$run" -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.type}{"\n"}{end}' 2>/dev/null | grep -E '^(Complete|Failed)$' | head -1)
    [ -n "$state" ] && break; sleep 2
  done
  local logs verdict
  logs=$(k -n "$VNS" logs "job/sandbox-verdict-$run" 2>&1)
  verdict=$(k -n "$VNS" get cm "sandbox-verdict-$run" -o jsonpath='{.data.verdict}' 2>/dev/null)
  echo "  [$name] job: ${state:-none}; result verdict: ${verdict:-none}"
  case "$want" in
    pass)
      expect "$state/$verdict" "Complete/pass" "$name: the Job completes and writes a pass" ;;
    refused)
      expect "$state/${verdict:-none}" "Failed/none" "$name: the Job fails at once and writes no result"
      if printf '%s' "$logs" | grep -qF "$frag"; then pass "$name: the log says: $frag"; else fail "$name: the log lacks '$frag'"; printf '%s\n' "$logs" | tail -5; fi ;;
  esac
  if printf '%s' "$logs" | grep -qF "$PW"; then fail "$name: the log holds the password"; else pass "$name: the log holds no password"; fi
}
HTTP="http://chtls-clickhouse.$CNS.svc:8123"
HTTPS="https://chtls-clickhouse.$CNS.svc:8443"
arm off        "$HTTP"  off none    pass
arm right-ca   "$HTTPS" on  good    pass
arm wrong-ca   "$HTTPS" on  other   refused "the server's certificate is not signed by the CA certificate (ca.crt) this Job trusts"
arm no-cm      "$HTTPS" on  none    refused "certificate missing: ca.crt of ConfigMap krateo-internal-ca/krateo-sandbox-verdict"
arm bad-pem    "$HTTPS" on  garbage refused "the CA certificate file holds no PEM certificate"
arm http-url   "$HTTP"  on  good    refused "TLS is on and the endpoint secret key server-url is not an https address"
arm wrong-host "https://chtls-other.$CNS.svc:8443" on good refused "the server's certificate does not match the host name in the endpoint secret key server-url"

step "7. Planted control: the wrong-CA arm, run with the expectation that it PASSES, must come out red"
before=$FAILS; nb=$N
arm planted-wrong-ca "$HTTPS" on other pass
if [ "$FAILS" -gt "$before" ]; then PLANTED=1; FAILS=$before; N=$nb; pass "the planted control (wrong CA expected to pass) turned red, as it must"; else fail "the planted control did NOT turn red"; fi
