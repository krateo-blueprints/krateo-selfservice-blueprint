#!/usr/bin/env bash
# Offline tests for trial-reaper's tenant-to-user mapping, against a fake kubectl
# (tests/fake/kubectl) that serves and mutates a JSON state. Run: bash trial-reaper/tests/run.sh
set -uo pipefail
export PYTHONDONTWRITEBYTECODE=1
HERE="$(cd "$(dirname "$0")" && pwd)"
FILES="$HERE/../files"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
export PATH="$HERE/fake:$PATH" FAKE_STATE="$WORK/state.json" FAKE_LOG="$WORK/log" TMPDIR="$WORK"
unset KUBECONFIG
pass=0; fail=0
ok(){ pass=$((pass+1)); echo "ok   - $1"; }
ko(){ fail=$((fail+1)); echo "FAIL - $1"; [ -f "$WORK/out" ] && sed 's/^/       | /' "$WORK/out"; }
logged(){ grep -qxF "$1" "$FAKE_LOG"; }
check(){ if eval "$2"; then ok "$1"; else ko "$1"; fi; }

# ns NAME ANNOTATIONS_JSON LABELS_JSON / claim NAME UID USERNAME(or -) -> state fragments (a Secret as METADATA only)
ns(){ printf '"%s":{"metadata":{"name":"%s","creationTimestamp":"2026-01-01T00:00:00Z","annotations":%s,"labels":%s}}' "$1" "$1" "$2" "$3"; }
# A person's session Secret as authn writes it, as METADATA only (the reaper never needs, and the fake never holds, its content): the claim, the
# username when there is one, the groups. "rv" is its resourceVersion.
claim(){ local a="{\"authn.krateo.io/claim\":\"[\\\"oidc\\\",\\\"https://idp\\\",\\\"sub-$1\\\"]\",\"authn.krateo.io/groups\":\"dev\"}"
  [ "$3" != "-" ] && a="{\"authn.krateo.io/claim\":\"[\\\"oidc\\\",\\\"https://idp\\\",\\\"sub-$1\\\"]\",\"authn.krateo.io/groups\":\"dev\",\"authn.krateo.io/username\":\"$3\"}"
  printf '"krateo-system/%s":{"metadata":{"name":"%s","namespace":"krateo-system","uid":"%s","resourceVersion":"7","annotations":%s}}' "$1" "$1" "$2" "$a"; }
# session USER [UID]: the same with the sign-in method, which is what lets the reaper prove a person
session(){ printf '"krateo-system/%s-clientconfig":{"metadata":{"name":"%s-clientconfig","namespace":"krateo-system","uid":"%s","resourceVersion":"7","annotations":{"authn.krateo.io/claim":"[\\"oidc\\",\\"https://idp\\",\\"sub-%s\\"]","authn.krateo.io/groups":"dev","authn.krateo.io/strategy":"oidc","authn.krateo.io/username":"%s"}}}' "$1" "$1" "${2:-uid-$1}" "$1" "$1"; }
# stripped NAME: the Secret is still there, holds its claim and the marker, and the patch removed the certificate and the key (and nothing else)
stripped(){ python3 -c 'import json,sys; s=json.load(open(sys.argv[1]))["claims"].get("krateo-system/"+sys.argv[2]); a=s["metadata"]["annotations"] if s else {}; sys.exit(0 if s and a.get("authn.krateo.io/claim") and a.get("authn.krateo.io/credential-stripped-at") and sorted(s.get("_removed",[]))==["client-certificate-data","client-key-data"] else 1)' "$FAKE_STATE" "$1"; }
# kept_whole NAME: the Secret is there and nothing was changed on it
kept_whole(){ python3 -c 'import json,sys; s=json.load(open(sys.argv[1]))["claims"].get("krateo-system/"+sys.argv[2]); sys.exit(0 if s and "authn.krateo.io/credential-stripped-at" not in s["metadata"]["annotations"] and not s.get("_removed") else 1)' "$FAKE_STATE" "$1"; }
kyv(){ printf '{"krateo.io/tenant":"true","krateo.io/tenant-user":"%s","generate.kyverno.io/trigger-kind":"Secret","generate.kyverno.io/trigger-namespace":"krateo-system","generate.kyverno.io/trigger-uid":"%s"}' "$1" "$2"; }
state(){ # $1 namespaces, $2 secret metadata (claims), $3 ledger data JSON or "" for no ledger
  local cm='{}'; [ -n "$3" ] && cm="{\"krateo-system/trial-ledger\":{\"metadata\":{\"name\":\"trial-ledger\"},\"data\":$3}}"
  printf '{"namespaces":{%s},"claims":{%s},"configmaps":%s,"ssk":[]}' "$1" "$2" "$cm" > "$FAKE_STATE"; : > "$FAKE_LOG"; }
teardown(){ HOSTNS="$1" CHILDREN="" bash "$FILES/trial-teardown.sh" > "$WORK/out" 2>&1; }
ledger(){ python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["configmaps"].get("krateo-system/trial-ledger",{}).get("data",{}).get(sys.argv[2],""))' "$FAKE_STATE" "$1"; }

echo "# 1 tenant-onboarding (v2), dotted user: annotation wins; X/Y aliasing is never deleted"
state "$(ns tenant-john-doe--30f69670bba2 '{"krateo.io/tenant-username":"john.doe"}' "$(kyv john.doe uid-x-exact)")" \
  "$(claim john.doe-clientconfig uid-x-exact john.doe),$(claim johndoe-clientconfig uid-y johndoe),$(claim john.doe-clientconfig-stepup uid-x-step john.doe)" '{}'
teardown tenant-john-doe--30f69670bba2; rc=$?
check "exit 0" '[ $rc = 0 ]'
check "strips john.doe-clientconfig (claim kept, certificate and key gone) and never deletes it" 'stripped john.doe-clientconfig && ! grep -q "^delete secret krateo-system/john.doe-clientconfig$" "$FAKE_LOG"'
check "deletes john.doe-clientconfig-stepup" 'logged "delete secret krateo-system/john.doe-clientconfig-stepup"'
check "keeps johndoe-clientconfig (user johndoe's) whole: not stripped, not deleted" 'kept_whole johndoe-clientconfig && ! grep -Eq "^(patch|delete) secret krateo-system/johndoe-clientconfig$" "$FAKE_LOG"'
check "ledger keyed by the exact user" '[ -n "$(ledger john.doe)" ] && [ -z "$(ledger tenant-john-doe--30f69670bba2)" ]'
check "namespace deleted" 'logged "delete namespace tenant-john-doe--30f69670bba2"'

echo "# 2 legacy demo shape (tenant-<user>, label only): the trigger-uid proves the Secret"
state "$(ns tenant-acme '{}' "$(kyv acme uid-acme)")" "$(claim acme-clientconfig uid-acme -)" ""
teardown tenant-acme; rc=$?
check "exit 0" '[ $rc = 0 ]'
check "strips acme-clientconfig, not tenant-acme-clientconfig" 'stripped acme-clientconfig && logged "patch secret krateo-system/acme-clientconfig" && ! grep -q tenant-acme-clientconfig "$FAKE_LOG"'
check "creates the ledger keyed by acme" 'logged "create configmap krateo-system/trial-ledger acme"'

echo "# 3 legacy dotted tenant (label = rewritten name), Secret still the trigger: deleted"
state "$(ns tenant-johndoe '{}' "$(kyv johndoe uid-x-legacy)")" "$(claim johndoe-clientconfig uid-x-legacy john.doe)" '{}'
teardown tenant-johndoe
check "strips the trigger Secret by uid" 'stripped johndoe-clientconfig'

echo "# 4 same namespace, but johndoe-clientconfig is now someone else's (uid differs): kept"
state "$(ns tenant-johndoe '{}' "$(kyv johndoe uid-x-legacy)")" "$(claim johndoe-clientconfig uid-y johndoe)" '{}'
teardown tenant-johndoe; rc=$?
check "exit 0" '[ $rc = 0 ]'
check "keeps it, with a warning" '! grep -q "delete secret" "$FAKE_LOG" && grep -q "kept johndoe-clientconfig" "$WORK/out"'

echo "# 5 krateo-saas installer shape (namespace = <user>)"
state "$(ns rex '{}' "$(kyv rex uid-rex)")" "$(claim rex-clientconfig uid-rex -)" '{}'
teardown rex
check "strips rex-clientconfig" 'stripped rex-clientconfig'
check "ledger keyed by rex" '[ -n "$(ledger rex)" ]'

echo "# 6 hand-made tenant namespace (prefix only): no Secret touched, ledger by namespace"
state "$(ns tenant-manual '{}' '{}')" "$(claim manual-clientconfig uid-m manual),$(claim tenant-manual-clientconfig uid-t -)" '{}'
teardown tenant-manual; rc=$?
check "exit 0" '[ $rc = 0 ]'
check "no Secret deleted" '! grep -q "delete secret" "$FAKE_LOG"'
check "ledger keyed by the namespace" '[ -n "$(ledger tenant-manual)" ]'

echo "# 7 unreadable namespace: nothing is torn down"
state "" "$(claim ghost-clientconfig uid-g ghost)" '{}'
teardown tenant-ghost; rc=$?
check "fails" '[ $rc != 0 ]'
check "no deletion at all" '! grep -q "^delete" "$FAKE_LOG"'

echo "# 8 the first expiry time is kept"
state "$(ns tenant-acme '{}' "$(kyv acme uid-acme)")" "$(claim acme-clientconfig uid-acme -)" '{"acme":"2026-01-02T00:00:00Z"}'
teardown tenant-acme
check "ledger entry unchanged" '[ "$(ledger acme)" = "2026-01-02T00:00:00Z" ] && ! grep -q "patch configmap" "$FAKE_LOG"'

echo "# 9 reaper: ledger membership by user, and by namespace for older entries"
state "$(ns tenant-john-doe--30f69670bba2 '{"krateo.io/tenant-username":"john.doe"}' "$(kyv john.doe u1)"),$(ns tenant-old '{}' "$(kyv old u2)"),$(ns tenant-fresh '{}' "$(kyv fresh u3)")" "$(session john.doe u1),$(session old u2),$(session fresh u3)" \
  '{"john.doe":"2026-01-02T00:00:00Z","tenant-old":"2026-01-02T00:00:00Z"}'
ONESHOT=1 DRY_RUN=1 bash "$FILES/trial-reaper.sh" > "$WORK/out" 2>&1; rc=$?
check "exit 0" '[ $rc = 0 ]'
check "dotted user found by user" 'grep -q "ns/tenant-john-doe--30f69670bba2: in trial-ledger as john.doe" "$WORK/out"'
check "older entry found by namespace" 'grep -q "ns/tenant-old: in trial-ledger as tenant-old" "$WORK/out"'
check "untouched tenant not reaped" '! grep -q "ns/tenant-fresh: in trial-ledger" "$WORK/out"'
check "dry run deletes nothing" '! grep -q "^delete" "$FAKE_LOG"'

echo "# 10 reaper: a machine identity is never a trial, whatever the plan, length or ledger"
# All namespaces are created 2026-01-01 with a 168h trial default, so every person's trial has expired.
sa(){ # sa NAME UID STRATEGY [GROUP] -> a clientconfig Secret with authn's strategy annotation, and the groups annotation when given
  printf '"krateo-system/%s":{"metadata":{"name":"%s","namespace":"krateo-system","uid":"%s","annotations":{"authn.krateo.io/strategy":"%s"%s}}}' "$1" "$1" "$2" "$3" "${4:+,\"authn.krateo.io/groups\":\"$4\"}"; }
cat > "$FAKE_STATE" <<JSON
{"namespaces":{$(ns tenant-installer-core-provider '{}' "$(kyv installer-core-provider uid-icp)"),$(ns tenant-cdc-x '{}' "$(kyv cdc-x uid-cdc)"),$(ns tenant-authn '{}' "$(kyv authn uid-authn)"),$(ns tenant-alice '{}' "$(kyv alice uid-alice)"),$(ns tenant-imposter '{}' "$(kyv imposter uid-real)"),$(ns tenant-ghost '{}' "$(kyv ghost uid-ghost)"),$(ns tenant-locked '{}' "$(kyv locked uid-locked)")},
 "claims":{$(sa installer-core-provider-clientconfig uid-icp serviceaccount),$(sa cdc-x-clientconfig uid-cdc serviceaccount),$(sa authn-clientconfig uid-authn self),$(sa alice-clientconfig uid-alice oidc dev),$(sa imposter-clientconfig uid-other serviceaccount),"krateo-system/locked-clientconfig":{"_error":"Forbidden","metadata":{"name":"locked-clientconfig"}}},
 "configmaps":{"krateo-system/tenant-onboarding":{"metadata":{"name":"tenant-onboarding"},"data":{"default-llm-plan":"trial","trial-duration-hours":"168"}},
               "krateo-system/trial-ledger":{"metadata":{"name":"trial-ledger"},"data":{"tenant-installer-core-provider":"2026-11-15T07:18:59Z"}}},
 "ssk":[]}
JSON
: > "$FAKE_LOG"
ONESHOT=1 DRY_RUN=1 bash "$FILES/trial-reaper.sh" > "$WORK/out" 2>&1; rc=$?
check "exit 0" '[ $rc = 0 ]'
check "serviceaccount in the ledger: kept, entry flagged" 'grep -q "ns/tenant-installer-core-provider: identity installer-core-provider is a serviceaccount, not a person -- never a trial (its trial-ledger entry tenant-installer-core-provider is ignored; remove it)" "$WORK/out"'
check "expired serviceaccount trial: kept" 'grep -q "ns/tenant-cdc-x: identity cdc-x is a serviceaccount, not a person" "$WORK/out" && ! grep -q "ns/tenant-cdc-x: EXPIRED" "$WORK/out"'
check "authn (strategy self): kept" 'grep -q "ns/tenant-authn: identity authn is a self, not a person" "$WORK/out"'
check "expired person (oidc): still reaped" 'grep -q "ns/tenant-alice: EXPIRED .* -> DRY_RUN" "$WORK/out"'
check "same-name Secret with another uid: whose the namespace is cannot be told, so it is reported and kept" 'grep -q "WARN ns/tenant-imposter: EXPIRED .*NOT torn down" "$WORK/out" && ! grep -q "ns/tenant-imposter: .*DRY_RUN (would tear down)" "$WORK/out"'
check "no clientconfig (NotFound): reported and kept" 'grep -q "WARN ns/tenant-ghost: EXPIRED .*NOT torn down" "$WORK/out" && ! grep -q "ns/tenant-ghost: .*DRY_RUN (would tear down)" "$WORK/out"'
check "unreadable clientconfig: skipped, never reaped" 'grep -q "ns/tenant-locked: cannot read locked-clientconfig" "$WORK/out" && ! grep -q "ns/tenant-locked: EXPIRED" "$WORK/out"'
check "person check reads Secret metadata only (jsonpath, never -o json)" 'grep -q "^get secret krateo-system/alice-clientconfig -o jsonpath={.metadata.uid}" "$FAKE_LOG" && ! grep -q "^get secret .* -o json$" "$FAKE_LOG"'
ONESHOT=1 DRY_RUN=0 RECONCILE_INTERVAL=1 bash "$FILES/trial-reaper.sh" > "$WORK/out" 2>&1
check "enforcing pass deletes no machine namespace" '! grep -E -q "delete (namespace|secret).*(installer-core-provider|cdc-x|authn)" "$FAKE_LOG"'
check "enforcing pass deletes nothing of a tenant whose user is not proven, and does not ledger it" '! grep -E -q "(delete|patch|create) .*(imposter|ghost)" "$FAKE_LOG"'
check "enforcing pass still tears down the expired person" 'grep -q "delete namespace tenant-alice" "$FAKE_LOG"'


echo "# 11 USD credits: window math and the pure decision (test_credit.py)"
python3 "$HERE/test_credit.py" > "$WORK/out" 2>&1; rc=$?
check "unit tests pass" '[ $rc = 0 ]'

echo "# 12 USD credits through the reaper: fake kubectl + fake showback over HTTP"
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
SBCFG="$WORK/sb.json"; SBLOG="$WORK/sb.log"; : > "$SBLOG"
python3 "$HERE/fake/showback.py" "$PORT" "$SBCFG" "$SBLOG" & SBPID=$!
trap 'kill $SBPID 2>/dev/null; rm -rf "$WORK"' EXIT
for _ in $(seq 1 50); do (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null && break; sleep 0.1; done
READER=system:serviceaccount:krateo-system:trial-reaper
printf 'tok-reaper' > "$WORK/token"
# sb JSON: the fake's config; the reaper's token and its readers entry (llm_cost_usd only) are added unless given
sb(){ python3 - "$SBCFG" "$1" "$READER" <<'PYX'
import json,sys
d=json.loads(sys.argv[2]); d.setdefault("tokens",{"tok-reaper":sys.argv[3]}); d.setdefault("readers",{sys.argv[3]:["llm_cost_usd"]})
json.dump(d,open(sys.argv[1],"w"))
PYX
}
errors(){ python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2],0))' "$WORK/reaper-spend-read-errors.json" "$1" 2>/dev/null || echo 0; }
# tenant-a (trial, owner alice) and tenant-b (standard via tenant-plans, owner bob), both signed up 2026-01-01;
# tenant-c has no krateo.io/tenant-user label
credit_state(){ # $1 = tenant-plans data JSON
  printf '{"namespaces":{%s,%s,%s},"claims":{%s,%s,%s,%s},"configmaps":{"krateo-system/tenant-plans":{"metadata":{"name":"tenant-plans"},"data":%s}},"ssk":[]}' \
    "$(ns tenant-a '{}' '{"krateo.io/tenant":"true","krateo.io/tenant-user":"alice"}')" "$(ns tenant-b '{}' '{"krateo.io/tenant":"true","krateo.io/tenant-user":"bob"}')" \
    "$(ns tenant-c '{}' '{"krateo.io/tenant":"true"}')" \
    "$(claim acme-llm-client-key uid-1 -)" "$(claim globex-llm-client-key uid-2 -)" "$(session alice)" "$(session bob)" "$1" > "$FAKE_STATE"; : > "$FAKE_LOG"; }
credit(){ # $1 = CREDIT_NOW
  CREDITS_ENABLED=1 CREDIT_NOW="$1" SHOWBACK_URL="http://127.0.0.1:$PORT" SHOWBACK_TOKEN_FILE="$WORK/token" \
    ONESHOT=1 DRY_RUN="${DRYRUN:-0}" bash "$FILES/trial-reaper.sh" > "$WORK/out" 2>&1; }
entry(){ python3 -c 'import json,sys; d=json.load(open(sys.argv[1]))["configmaps"].get("krateo-system/llm-credit-state",{}).get("data",{}); e=d.get(sys.argv[2]); print(json.dumps(json.loads(e)) if e else "")' "$FAKE_STATE" "$1"; }
field(){ entry "$1" | python3 -c 'import json,sys; s=sys.stdin.read(); v=json.loads(s).get(sys.argv[1]) if s.strip() else None; print("" if v is None else v)' "$2"; }
NOW=2026-12-05T00:00:00Z

credit_state '{"tenant-b":"standard"}'
sb '{"records":{"alice":[{"start":"2026-11-01T00:00:00Z","usd":5.0},{"start":"2026-12-02T00:00:00Z","usd":2.6},{"start":"2026-12-01T00:00:00Z","usd":99,"metric":"other_metric"}],"bob":[{"start":"2026-12-02T00:00:00Z","usd":3.0},{"start":"2026-11-20T00:00:00Z","usd":99.0}]}}'
credit $NOW
check "a pass ran" 'grep -q "ns/tenant-a: plan trial" "$WORK/out"'
check "trial: lifetime spend of the owner (5.0 + 2.6; another metric is not counted) suspends it" '[ "$(field tenant-a state)" = suspended ] && [ "$(field tenant-a reason)" = trial_exhausted ] && [ "$(field tenant-a spentUsd)" = 7.6 ] && [ "$(field tenant-a owner)" = alice ]'
check "trial: no end date" '[ -z "$(field tenant-a suspendedUntil)" ] && [ "$(field tenant-a windowEnd)" = "" ]'
check "standard: only the current window counts (last window out)" '[ "$(field tenant-b state)" = active ] && [ "$(field tenant-b spentUsd)" = 3.0 ] && [ "$(field tenant-b windowStart)" = 2026-12-01T00:00:00Z ] && [ "$(field tenant-b windowEnd)" = 2027-01-01T00:00:00Z ]'
check "a namespace without the owner label is skipped, not metered" '[ -z "$(entry tenant-c)" ] && grep -q "ns/tenant-c: no krateo.io/tenant-user label" "$WORK/out"'
check "no key Secret is touched for credits" '! grep -q "^delete secret" "$FAKE_LOG"'
check "the suspension raised an Event" 'grep -q "apply event krateo-system/llm-credit-tenant-a-suspended-.* LLMCreditSuspended" "$FAKE_LOG"'
check "ONE authenticated sum per tenant: owner, metric, source gateway, [signup instant, now)" '[ "$(wc -l < "$SBLOG" | tr -d " ")" = 2 ] && grep -qx "user=$READER tenant=alice metric=llm_cost_usd source=gateway from=2026-01-01T00:00:00Z to=2026-12-05T00:00:00Z" "$SBLOG" && grep -qx "user=$READER tenant=bob metric=llm_cost_usd source=gateway from=2026-12-01T00:00:00Z to=2026-12-05T00:00:00Z" "$SBLOG"'
check "no error counted on a clean pass" '[ "$(errors 503)" = 0 ] && [ ! -e "$WORK/reaper-spend-read-errors.json" ]'

echo "# 13 fail closed: any non-200 or a non-USD unit changes nothing, counts an error, raises an Event"
for case in 'status 503 503' 'status 500 500' 'status 409 409' 'unit EUR unit'; do
  set -- $case; kind="$1"; val="$2"; code="$3"
  if [ "$kind" = status ]; then sb "{\"status\":$val,\"records\":{}}"; else sb "{\"unit\":\"$val\",\"records\":{\"alice\":[{\"start\":\"2026-12-02T00:00:00Z\",\"usd\":1}],\"bob\":[{\"start\":\"2026-12-02T00:00:00Z\",\"usd\":1}]}}"; fi
  : > "$FAKE_LOG"; was="$(errors "$code")"
  credit $NOW
  check "[$code] suspended tenant stays suspended, active tenant is not suspended" '[ "$(field tenant-a state)" = suspended ] && [ "$(field tenant-b state)" = active ]'
  check "[$code] state ConfigMap not rewritten" '! grep -q "apply configmap" "$FAKE_LOG"'
  check "[$code] counted: reaper_spend_read_errors_total{code=\"$code\"} +2 (one per tenant)" '[ "$(errors "$code")" = "$((was + 2))" ] && grep -q "reaper_spend_read_errors_total{code=\"$code\"}" "$WORK/out"'
  check "[$code] Event LLMCreditSpendUnavailable, spend unknown logged" 'grep -q "LLMCreditSpendUnavailable" "$FAKE_LOG" && grep -q "spend unknown" "$WORK/out"'
done
check "no key Secret touched" '! grep -q "^delete secret" "$FAKE_LOG"'
echo "# 13b auth: 401 without a known token, 403 when not a listed reader or the metric is not listed"
sb '{"tokens":{},"records":{}}'; was="$(errors 401)"; credit $NOW
check "401 keeps state and is counted" '[ "$(field tenant-a state)" = suspended ] && [ "$(field tenant-b state)" = active ] && [ "$(errors 401)" = "$((was + 2))" ]'
sb '{"readers":{},"records":{}}'; was="$(errors 403)"; credit $NOW
check "403 (not listed) keeps state and is counted" '[ "$(field tenant-a state)" = suspended ] && [ "$(errors 403)" = "$((was + 2))" ]'
sb "{\"readers\":{\"$READER\":[\"other_metric\"]},\"records\":{}}"; was="$(errors 403)"; credit $NOW
check "403 (wrong metric) keeps state and is counted" '[ "$(field tenant-a state)" = suspended ] && [ "$(errors 403)" = "$((was + 2))" ]'
rm -f "$WORK/token"; was="$(errors token)"; credit $NOW
check "no token file: nothing suspended or restored, counted" '[ "$(field tenant-a state)" = suspended ] && [ "$(errors token)" = "$((was + 2))" ]'
printf 'tok-reaper' > "$WORK/token"

echo "# 14 standard over its allowance: suspended until the window ends; rollover restores"
sb '{"records":{"alice":[{"start":"2026-11-01T00:00:00Z","usd":9.0}],"bob":[{"start":"2026-12-02T00:00:00Z","usd":40.0}]}}'
credit $NOW
check "monthly_limit with suspendedUntil" '[ "$(field tenant-b state)" = suspended ] && [ "$(field tenant-b reason)" = monthly_limit ] && [ "$(field tenant-b suspendedUntil)" = 2027-01-01T00:00:00Z ]'
credit 2027-01-01T00:00:00Z
check "rollover: new window, spend 0, active again, reason gone" '[ "$(field tenant-b state)" = active ] && [ "$(field tenant-b windowStart)" = 2027-01-01T00:00:00Z ] && [ -z "$(field tenant-b reason)" ] && [ -z "$(field tenant-b suspendedUntil)" ]'
check "rollover Event LLMCreditRestored" 'grep -q "LLMCreditRestored" "$FAKE_LOG"'
check "trial stays suspended across the rollover (lifetime)" '[ "$(field tenant-a state)" = suspended ]'

echo "# 15 upgrade trial -> standard: fresh window from the upgrade instant (ceiled), trial spend not carried"
credit_state '{"tenant-a":"standard","tenant-b":"standard"}'
python3 - "$FAKE_STATE" <<'PY'
import json,sys
p=sys.argv[1]; st=json.load(open(p))
st["configmaps"]["krateo-system/llm-credit-state"]={"metadata":{"name":"llm-credit-state"},"data":{"tenant-a":json.dumps({"plan":"trial","state":"suspended","reason":"trial_exhausted","since":"2026-12-03T00:00:00Z","windowStart":"2026-01-01T00:00:00Z","windowEnd":None,"spentUsd":7.6,"allowanceUsd":7.5,"owner":"alice"})}}
json.dump(st,open(p,"w"))
PY
sb '{"records":{"alice":[{"start":"2026-12-02T00:00:00Z","usd":7.6}]}}'
credit $NOW
check "upgraded tenant is active" '[ "$(field tenant-a state)" = active ] && [ "$(field tenant-a plan)" = standard ]'
check "its window starts at the upgrade instant (a ledger boundary), not at the anniversary, and ends at the next one" '[ "$(field tenant-a windowStart)" = 2026-12-05T00:00:00Z ] && [ "$(field tenant-a windowEnd)" = 2027-01-01T00:00:00Z ] && [ "$(field tenant-a spentUsd)" = 0.0 ]'

echo "# 15b admin allowance override (krateo-system/tenant-credit-allowances, keyed by owner)"
allow(){ # $1 = the ConfigMap's data JSON, added to the current fake state
  python3 - "$FAKE_STATE" "$1" <<'PY'
import json,sys
p=sys.argv[1]; st=json.load(open(p))
st["configmaps"]["krateo-system/tenant-credit-allowances"]={"metadata":{"name":"tenant-credit-allowances"},"data":json.loads(sys.argv[2])}
json.dump(st,open(p,"w"))
PY
}
SPEND='{"records":{"alice":[{"start":"2026-12-02T00:00:00Z","usd":5.0}],"bob":[{"start":"2026-12-02T00:00:00Z","usd":3.0}]}}'
credit_state '{"tenant-b":"standard"}'; sb "$SPEND"; credit $NOW
check "no ConfigMap: plan allowances, source plan, no warning" '[ "$(field tenant-a allowanceUsd)" = 7.5 ] && [ "$(field tenant-a allowanceSource)" = plan ] && [ "$(field tenant-b allowanceUsd)" = 40.0 ] && [ "$(field tenant-b allowanceSource)" = plan ] && ! grep -q WARN "$WORK/out"'
credit_state '{"tenant-b":"standard"}'; allow '{"alice":"4"}'; sb "$SPEND"; credit $NOW
check "trial override below spend: suspended trial_exhausted, source override" '[ "$(field tenant-a state)" = suspended ] && [ "$(field tenant-a reason)" = trial_exhausted ] && [ "$(field tenant-a allowanceUsd)" = 4.0 ] && [ "$(field tenant-a allowanceSource)" = override ]'
check "control: another owner (bob) is unaffected" '[ "$(field tenant-b state)" = active ] && [ "$(field tenant-b allowanceUsd)" = 40.0 ] && [ "$(field tenant-b allowanceSource)" = plan ]'
credit_state '{"tenant-b":"standard"}'; allow '{"alice":"20"}'; sb '{"records":{"alice":[{"start":"2026-12-02T00:00:00Z","usd":9.0}]}}'; credit $NOW
check "trial override above spend (plan would suspend at 9 >= 7.5): active" '[ "$(field tenant-a state)" = active ] && [ "$(field tenant-a allowanceUsd)" = 20.0 ] && [ "$(field tenant-a allowanceSource)" = override ]'
credit_state '{"tenant-b":"standard"}'; allow '{"alice":"0"}'; sb '{"records":{}}'; credit $NOW
check "override 0 suspends at zero spend" '[ "$(field tenant-a state)" = suspended ] && [ "$(field tenant-a spentUsd)" = 0.0 ] && [ "$(field tenant-a allowanceSource)" = override ]'
credit_state '{"tenant-b":"standard"}'; allow '{"bob":"1.5"}'; sb "$SPEND"; credit $NOW
check "standard override below spend: monthly_limit until the window end (the plan window)" '[ "$(field tenant-b state)" = suspended ] && [ "$(field tenant-b reason)" = monthly_limit ] && [ "$(field tenant-b suspendedUntil)" = 2027-01-01T00:00:00Z ] && [ "$(field tenant-b windowStart)" = 2026-12-01T00:00:00Z ]'
check "control: alice (no entry) stays active on the plan allowance" '[ "$(field tenant-a state)" = active ] && [ "$(field tenant-a allowanceUsd)" = 7.5 ] && [ "$(field tenant-a allowanceSource)" = plan ]'
for bad in 'not-a-number' '-1' '' '  ' 'NaN' 'inf' '1e3' '+5' '1,5' '$4'; do
  credit_state '{"tenant-b":"standard"}'; allow "$(python3 -c 'import json,sys; print(json.dumps({"alice":sys.argv[1],"bob":sys.argv[1]}))' "$bad")"
  sb '{"records":{"alice":[{"start":"2026-12-02T00:00:00Z","usd":8.0}],"bob":[{"start":"2026-12-02T00:00:00Z","usd":3.0}]}}'; credit $NOW
  check "garbage [$bad]: plan default (alice 8 >= 7.5 suspended at 7.5, bob 3 < 40 active, never 0 or unlimited), source plan" \
    '[ "$(field tenant-a state)" = suspended ] && [ "$(field tenant-a allowanceUsd)" = 7.5 ] && [ "$(field tenant-a allowanceSource)" = plan ] && [ "$(field tenant-b state)" = active ] && [ "$(field tenant-b allowanceUsd)" = 40.0 ] && [ "$(field tenant-b allowanceSource)" = plan ]'
  check "garbage [$bad]: a warning names the tenants" 'grep -q "WARN tenant alice: ignoring" "$WORK/out" && grep -q "WARN tenant bob: ignoring" "$WORK/out"'
done
credit_state '{"tenant-b":"standard"}'; allow '{"alice":"zzz-marker-value"}'; sb "$SPEND"; credit $NOW
check "the warning does not echo the value" 'grep -q "WARN tenant alice: ignoring" "$WORK/out" && ! grep -q "zzz-marker-value" "$WORK/out"'
credit_state '{"tenant-b":"standard"}'; allow '{"alice":"0","tenant-zz-example":"1"}'; sb "$SPEND"; DRYRUN=1 credit $NOW
check "dry run with overrides writes nothing" '! grep -q "^apply" "$FAKE_LOG"'

echo "# 16 dry run writes nothing, and credits off does not even look"
credit_state '{"tenant-b":"standard"}'; sb '{"records":{"alice":[{"start":"2026-12-02T00:00:00Z","usd":50}]}}'
DRYRUN=1 credit $NOW
check "dry run: no write, no Event" '! grep -q "^apply" "$FAKE_LOG" && grep -q "DRY_RUN" "$WORK/out"'
: > "$SBLOG"; credit_state '{}'
ONESHOT=1 DRY_RUN=0 bash "$FILES/trial-reaper.sh" > "$WORK/out" 2>&1
check "credits disabled: showback never asked, no state" '[ ! -s "$SBLOG" ] && ! grep -q "^apply" "$FAKE_LOG"'
kill $SBPID 2>/dev/null

echo "# 17 per-tenant trial length: krateo-system/tenant-trial-durations (annotation > override > tenant-onboarding)"
# Every namespace was created 2026-01-01 and the default length is 168h, so by default each has expired; the overrides
# decide which ones are still running (a far-off value) or already over. A trial/standard split is per namespace.
dstate(){ # $1 = tenant-trial-durations data JSON or "" for no ConfigMap, $2 = tenant-plans data JSON
  local d='{}'; [ -n "$1" ] && d="{\"krateo-system/tenant-trial-durations\":{\"metadata\":{\"name\":\"tenant-trial-durations\"},\"data\":$1}}"
  python3 - "$FAKE_STATE" "$d" "$2" <<'PY'
import json,sys
ns={}
def add(n,ann=None):
    ns[n]={"metadata":{"name":n,"creationTimestamp":"2026-01-01T00:00:00Z","annotations":ann or {},"labels":{"krateo.io/tenant":"true","krateo.io/tenant-user":n[len("tenant-"):]}}}
for n in ("tenant-ovr","tenant-none","tenant-bad","tenant-ann","tenant-std","tenant-short"): add(n)
import datetime
add("tenant-recent"); ns["tenant-recent"]["metadata"]["creationTimestamp"]=(datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(hours=2)).strftime("%Y-%m-%dT%H:%M:%SZ")
ns["tenant-ann"]["metadata"]["annotations"]={"trial.krateo.io/duration-hours":"1"}
cms=json.loads(sys.argv[2])
cms["krateo-system/tenant-onboarding"]={"metadata":{"name":"tenant-onboarding"},"data":{"default-llm-plan":"trial","trial-duration-hours":"168"}}
cms["krateo-system/tenant-plans"]={"metadata":{"name":"tenant-plans"},"data":json.loads(sys.argv[3])}
# a proven person for each namespace (the user of the label, no trigger): the length alone decides
claims={"krateo-system/%s-clientconfig" % u:{"metadata":{"name":u+"-clientconfig","namespace":"krateo-system","uid":"uid-"+u,"resourceVersion":"7","annotations":{
        "authn.krateo.io/claim":json.dumps(["oidc","https://idp","sub-"+u]),"authn.krateo.io/strategy":"oidc","authn.krateo.io/username":u,"authn.krateo.io/groups":"dev"}}} for u in (n[len("tenant-"):] for n in ns)}
json.dump({"namespaces":ns,"claims":claims,"configmaps":cms,"ssk":[]},open(sys.argv[1],"w"))
PY
  : > "$FAKE_LOG"; }
dpass(){ ONESHOT=1 DRY_RUN=1 bash "$FILES/trial-reaper.sh" > "$WORK/out" 2>&1; }
dstate '{"tenant-ovr":"80000","tenant-short":"0.5","tenant-recent":"0.5","tenant-bad":"soon","tenant-ann":"80000","tenant-std":"80000"}' '{"tenant-std":"standard"}'; dpass
check "override longer than the default: not expired (extends one trial)" 'grep -q "ns/tenant-ovr:.*expires" "$WORK/out" || grep -q "ns/tenant-ovr: plan trial" "$WORK/out"'
check "override shorter than the age: expired (and decimal hours parse: 0.5h)" 'grep -q "ns/tenant-short: EXPIRED" "$WORK/out"'
check "override shorter than the default: a 2h-old tenant with 0.5h is expired (the 168h default alone would keep it)" 'grep -q "ns/tenant-recent: EXPIRED" "$WORK/out"'
check "no entry: the tenant-onboarding default (168h) applies, long expired" 'grep -q "ns/tenant-none: EXPIRED" "$WORK/out"'
check "invalid entry: warned, ignored, the default applies (no crash, the pass completes)" 'grep -q "WARN tenant tenant-bad: ignoring an invalid tenant-trial-durations entry" "$WORK/out" && grep -q "ns/tenant-bad: EXPIRED" "$WORK/out" && grep -q "ns/tenant-none: EXPIRED" "$WORK/out"'
check "the namespace annotation wins over the override (1h, long expired)" 'grep -q "ns/tenant-ann: EXPIRED" "$WORK/out"'
check "override on a standard plan does nothing: not a trial, no deadline, no warning" '! grep -q "ns/tenant-std" "$WORK/out"'
dstate "" '{}'; dpass; rc=$?
check "no ConfigMap at all: no overrides, every trial uses the default, pass completes" '[ $rc = 0 ] && grep -q "ns/tenant-ovr: EXPIRED" "$WORK/out" && grep -q "ns/tenant-short: EXPIRED" "$WORK/out"'
for bad in '0' '-5' 'NaN' 'inf' '1e3' '99999999' '1,5' ' ' ''; do
  dstate "$(python3 -c 'import json,sys; print(json.dumps({"tenant-ovr":sys.argv[1]}))' "$bad")" '{}'; dpass
  check "garbage [$bad]: ignored with a warning, default applies, never expires early or never" 'grep -q "WARN tenant tenant-ovr: ignoring" "$WORK/out" && grep -q "ns/tenant-ovr: EXPIRED" "$WORK/out"'
done
dstate '{"tenant-ovr":"80000"}' '{}'; ONESHOT=1 DRY_RUN=0 RECONCILE_INTERVAL=1 bash "$FILES/trial-reaper.sh" > "$WORK/out" 2>&1
check "enforcing pass: the extended tenant is not torn down, an unextended one is" '! grep -q "delete namespace tenant-ovr" "$FAKE_LOG" && grep -q "delete namespace tenant-none" "$FAKE_LOG"'

echo "# 18 platform admins are never trials (signal: authn.krateo.io/groups on the user's own <user>-clientconfig)"
# gsec NAME UID USERNAME STRATEGY GROUPS(newline-separated, or "-" for no annotation)
gsec(){ python3 - "$@" <<'PYX'
import json,sys
n,u,user,strat,groups=sys.argv[1:6]
a={"authn.krateo.io/strategy":strat,"authn.krateo.io/username":user}
if groups!="-": a["authn.krateo.io/groups"]=groups
print('"krateo-system/%s":%s' % (n,json.dumps({"metadata":{"name":n,"namespace":"krateo-system","uid":u,"annotations":a}})),end="")
PYX
}
astate(){ # $1 namespaces, $2 secret metadata (claims), $3 ledger data JSON
  printf '{"namespaces":{%s},"claims":{%s},"configmaps":{"krateo-system/tenant-onboarding":{"metadata":{"name":"tenant-onboarding"},"data":{"default-llm-plan":"trial","trial-duration-hours":"168"}},"krateo-system/trial-ledger":{"metadata":{"name":"trial-ledger"},"data":%s}},"ssk":[]}' "$1" "$2" "$3" > "$FAKE_STATE"; : > "$FAKE_LOG"; }
ledger_keys(){ python3 -c 'import json,sys; print(" ".join(sorted(json.load(open(sys.argv[1]))["configmaps"]["krateo-system/trial-ledger"].get("data",{}))))' "$FAKE_STATE"; }
NSS="$(ns tenant-root '{"krateo.io/tenant-username":"root"}' "$(kyv root uid-root)"),$(ns tenant-multi '{"krateo.io/tenant-username":"multi"}' "$(kyv multi uid-multi)"),$(ns tenant-bob '{"krateo.io/tenant-username":"bob"}' "$(kyv bob uid-bob)"),$(ns tenant-noann '{"krateo.io/tenant-username":"noann"}' "$(kyv noann uid-noann)"),$(ns tenant-gone '{"krateo.io/tenant-username":"gone"}' "$(kyv gone uid-gone)"),$(ns tenant-empty '{"krateo.io/tenant-username":"empty"}' "$(kyv empty uid-empty)"),$(ns tenant-robot '{"krateo.io/tenant-username":"robot"}' "$(kyv robot uid-robot)")"
SECS="$(gsec root-clientconfig uid-root root oidc admins),$(gsec multi-clientconfig uid-multi multi oidc $'tenants\nadmins\nsales'),$(gsec bob-clientconfig uid-bob bob oidc tenants),$(gsec noann-clientconfig uid-noann noann oidc -),$(gsec empty-clientconfig uid-empty empty oidc ''),$(gsec robot-clientconfig uid-robot robot serviceaccount -)"
astate "$NSS" "$SECS" '{}'
ONESHOT=1 DRY_RUN=0 RECONCILE_INTERVAL=1 CREDITS_ENABLED=0 bash "$FILES/trial-reaper.sh" > "$WORK/out" 2>&1; rc=$?
check "exit 0" '[ $rc = 0 ]'
check "expired admin: not torn down, logged as exempt" '! grep -q "tenant-root" "$FAKE_LOG" && grep -q "ns/tenant-root: a platform admin -- exempt" "$WORK/out"'
check "admin group among several lines: exempt" '! grep -q "tenant-multi" "$FAKE_LOG" && grep -q "ns/tenant-multi: a platform admin" "$WORK/out"'
check "admin not ledgered (the reaped non-admin is)" '[ "$(ledger_keys)" = "bob" ]'
check "control: expired non-admin still reaped" 'grep -q "delete namespace tenant-bob" "$FAKE_LOG" && grep -q "ns/tenant-bob: EXPIRED" "$WORK/out"'
check "no groups annotation: nothing says that the person is no administrator, kept and reported" '! grep -q "tenant-noann" "$FAKE_LOG" && grep -q "WARN ns/tenant-noann: EXPIRED .*NOT torn down" "$WORK/out"'
kept_count(){ grep -qF "[reap] pass: $1 expired tenant namespace(s) kept" "$WORK/out"; }
check "an empty groups annotation: the same, kept and reported" '! grep -q "tenant-empty" "$FAKE_LOG" && grep -q "WARN ns/tenant-empty: EXPIRED .*NOT torn down" "$WORK/out"'
check "a machine without groups: exempt, not one of the kept ones" '! grep -q "tenant-robot" "$FAKE_LOG" && grep -q "ns/tenant-robot: identity robot is a serviceaccount" "$WORK/out" && ! grep -q "WARN ns/tenant-robot" "$WORK/out"'
check "the pass counts the kept ones: no groups, empty groups, no Secret" 'kept_count 3'
check "no clientconfig at all (cannot tell): kept and reported" '! grep -q "tenant-gone" "$FAKE_LOG" && grep -q "WARN ns/tenant-gone: EXPIRED .*NOT torn down" "$WORK/out"'
check "logs name no user (only the namespace)" '! grep -E "a platform admin -- exempt" "$WORK/out" | grep -vE "ns/tenant-(root|multi):|trial-ledger:" | grep -q .'
check "the admin check reads annotations by metadata jsonpath" 'grep -q "^get secret krateo-system/root-clientconfig -o jsonpath=" "$FAKE_LOG"'

echo "# 18b an admin already in the ledger is released; every other entry is untouched"
astate "$NSS" "$SECS" '{"root":"2026-01-02T00:00:00Z","multi":"2026-01-02T00:00:00Z","bob":"2026-01-02T00:00:00Z","stranger":"2026-01-02T00:00:00Z","tenant-root":"2026-01-02T00:00:00Z"}'
ONESHOT=1 DRY_RUN=0 RECONCILE_INTERVAL=1 CREDITS_ENABLED=0 bash "$FILES/trial-reaper.sh" > "$WORK/out" 2>&1
check "admin entries removed (user-keyed and namespace-keyed), others kept" '[ "$(ledger_keys)" = "bob stranger" ]'
check "removal is logged without a name" 'grep -c "trial-ledger: removed an entry of a platform admin" "$WORK/out" | grep -qx 3'
check "the admin namespaces are still not torn down" '! grep -qE "delete namespace tenant-(root|multi)" "$FAKE_LOG"'
check "the ledgered non-admin is still reaped" 'grep -q "delete namespace tenant-bob" "$FAKE_LOG"'
astate "$NSS" "$SECS" '{"root":"2026-01-02T00:00:00Z","bob":"2026-01-02T00:00:00Z"}'
ONESHOT=1 DRY_RUN=1 bash "$FILES/trial-reaper.sh" > "$WORK/out" 2>&1
check "dry run: reported, nothing changed" '[ "$(ledger_keys)" = "bob root" ] && grep -q "would remove" "$WORK/out" && ! grep -q "patch configmap" "$FAKE_LOG"'
astate "$NSS" "$(gsec root-clientconfig uid-root root oidc tenants)" '{"root":"2026-01-02T00:00:00Z"}'
ONESHOT=1 DRY_RUN=0 bash "$FILES/trial-reaper.sh" > "$WORK/out" 2>&1
check "a user without the admin group keeps their entry" 'ledger_keys | grep -qw root'
astate "$NSS" "$(gsec root-clientconfig uid-root someone-else oidc admins)" '{"root":"2026-01-02T00:00:00Z"}'
ONESHOT=1 DRY_RUN=0 bash "$FILES/trial-reaper.sh" > "$WORK/out" 2>&1
check "a Secret that names another user is no proof: entry kept" 'ledger_keys | grep -qw root'
astate "$NSS" "$SECS" '{"root":"2026-01-02T00:00:00Z"}'
ONESHOT=1 DRY_RUN=0 ADMIN_GROUPS=$'ops\nplatform' bash "$FILES/trial-reaper.sh" > "$WORK/out" 2>&1
check "ADMIN_GROUPS is configurable: admins is no longer the admin group" 'ledger_keys | grep -qw root'

echo "# 18c an administrator whose group is stored with the full path (/admins) is exempt like one stored as admins"
NSS2="$(ns tenant-slash '{"krateo.io/tenant-username":"slash"}' "$(kyv slash uid-slash)"),$(ns tenant-slash2 '{"krateo.io/tenant-username":"slash2"}' "$(kyv slash2 uid-slash2)"),$(ns tenant-bob '{"krateo.io/tenant-username":"bob"}' "$(kyv bob uid-bob)")"
SECS2="$(gsec slash-clientconfig uid-slash slash oidc /admins),$(gsec slash2-clientconfig uid-slash2 slash2 oidc $'dev\n/admins'),$(gsec bob-clientconfig uid-bob bob oidc /tenants)"
astate "$NSS2" "$SECS2" '{}'
ONESHOT=1 DRY_RUN=0 RECONCILE_INTERVAL=1 CREDITS_ENABLED=0 bash "$FILES/trial-reaper.sh" > "$WORK/out" 2>&1
check "an expired administrator with /admins (alone or among other groups) is not torn down, nor ledgered" '! grep -qE "tenant-slash" "$FAKE_LOG" && grep -q "ns/tenant-slash: a platform admin -- exempt" "$WORK/out" && grep -q "ns/tenant-slash2: a platform admin" "$WORK/out" && ! ledger_keys | grep -qw slash'
check "control: an expired non-admin with a slash group is still reaped" 'grep -q "delete namespace tenant-bob" "$FAKE_LOG"'
astate "$NSS2" "$SECS2" '{"slash":"2026-01-02T00:00:00Z"}'
ONESHOT=1 DRY_RUN=0 ADMIN_GROUPS=admins bash "$FILES/trial-reaper.sh" > "$WORK/out" 2>&1
check "an administrator with /admins in the ledger is released when ADMIN_GROUPS says admins" '! ledger_keys | grep -qw slash'
astate "$NSS2" "$SECS2" '{}'
ONESHOT=1 DRY_RUN=0 ADMIN_GROUPS=/admins bash "$FILES/trial-reaper.sh" > "$WORK/out" 2>&1
check "ADMIN_GROUPS written with a slash matches too" '! grep -qE "tenant-slash" "$FAKE_LOG"'
mkdir -p "$WORK/mutr"; cp -R "$FILES"/. "$WORK/mutr"; sed -i.bak 's|bool(admin_groups \& {norm(g) for g in groups})|bool(admin_groups \& set(groups))|' "$WORK/mutr/trial-reaper.sh"; rm -f "$WORK/mutr/trial-reaper.sh.bak"
cmp -s "$FILES/trial-reaper.sh" "$WORK/mutr/trial-reaper.sh" && ko "reaper mutation changed nothing"
astate "$NSS2" "$SECS2" '{}'
ONESHOT=1 DRY_RUN=0 RECONCILE_INTERVAL=1 CREDITS_ENABLED=0 bash "$WORK/mutr/trial-reaper.sh" > "$WORK/out" 2>&1
check "mutation: the old comparison (as written) reaps an administrator whose group is /admins (caught)" 'grep -q "delete namespace tenant-slash" "$FAKE_LOG"'
rm -rf "$WORK/mutr"

echo "# 18d who a tenant is, by both objects a namespace can be generated from (the Secret, the Person); only a proven person is torn down"
# person USER UID STATE STRATEGY PRINCIPAL GROUPS(newline-separated, "" = missing, "[]" = an empty list) [cut] -> an entry of "people"
person(){ python3 - "$@" <<'PYX'
import hashlib,json,sys
u,uid,state,strat,principal,groups=sys.argv[1:7]
n="person-"+hashlib.sha256(u.encode()).hexdigest()[:16]
s={"state":state,"strategy":strat,"principal":principal}
if groups: s["issuedGroups"]=[] if groups=="[]" else groups.split("\n")
if sys.argv[7:]==["cut"]: s["issuedGroupsIncomplete"]=True
print('"authn-people/%s":%s' % (n,json.dumps({"metadata":{"name":n,"namespace":"authn-people","uid":uid},"spec":{"username":u},"status":s})),end="")
PYX
}
kyvp(){ printf '{"krateo.io/tenant":"true","krateo.io/tenant-user":"%s","generate.kyverno.io/trigger-kind":"Person","generate.kyverno.io/trigger-namespace":"authn-people","generate.kyverno.io/trigger-uid":"%s"}' "$1" "$2"; }
people(){ python3 -c 'import json,sys; p=sys.argv[1]; st=json.load(open(p)); st["people"]=json.loads("{"+sys.argv[2]+"}"); json.dump(st,open(p,"w"))' "$FAKE_STATE" "$1"; }
usr(){ printf '{"krateo.io/tenant-username":"%s"}' "$1"; }
who(){ ONESHOT=1 DRY_RUN=0 RECONCILE_INTERVAL=1 CREDITS_ENABLED=0 PEOPLE_NAMESPACE="${PN-authn-people}" bash "${1:-$FILES}/trial-reaper.sh" > "$WORK/out" 2>&1; }
gone(){ grep -q "^delete namespace tenant-$1$" "$FAKE_LOG"; }
untouched(){ ! grep -Eq "^(delete|patch|create|apply) .*[ /-]$1( |-|$)" "$FAKE_LOG" && [ "$(ledger "$1")" = "$2" ]; }
reported(){ grep -q "WARN ns/tenant-$1: .*NOT torn down" "$WORK/out"; }
LED='2026-01-02T00:00:00Z'

echo "# 18d1 planted: the label's uid differs (the Secret was recreated), the user is in the ledger"
D1NS="$(ns tenant-adm "$(usr adm)" "$(kyv adm uid-old-1)"),$(ns tenant-mach "$(usr mach)" "$(kyv mach uid-old-2)"),$(ns tenant-pers "$(usr pers)" "$(kyv pers uid-old-3)"),$(ns tenant-legacy '{}' "$(kyv legacy uid-old-4)")"
D1SEC="$(gsec adm-clientconfig uid-new-1 adm oidc admins),$(gsec mach-clientconfig uid-new-2 mach serviceaccount -),$(gsec pers-clientconfig uid-new-3 pers oidc dev),$(gsec legacy-clientconfig uid-new-4 legacy oidc dev)"
d1(){ astate "$D1NS" "$D1SEC" "{\"mach\":\"$LED\",\"pers\":\"$LED\",\"legacy\":\"$LED\"}"; people ""; }
d1; who
check "administrator: exempt" 'grep -q "ns/tenant-adm: a platform admin -- exempt" "$WORK/out" && untouched adm ""'
check "machine in the ledger: kept" 'grep -q "ns/tenant-mach: identity mach is a serviceaccount" "$WORK/out" && untouched mach "$LED"'
check "control: a person named by the exact username is still torn down" 'gone pers'
check "a name from the older label alone is no proof (it may be a rewritten one): kept and reported" 'reported legacy && untouched legacy "$LED"'
check "the pass counts that one and no exempt one" 'kept_count 1'
astate "$D1NS" "$(gsec adm-clientconfig uid-new-1 adm oidc -),$(gsec pers-clientconfig uid-new-3 pers oidc dev)" '{}'; people ""; who
check "the uid differs and the Secret lists no groups: an administrator's area is kept and reported" 'reported adm && untouched adm ""'
check "control: no ledger entry, only expired: the proven person is torn down" 'gone pers && grep -q "ns/tenant-pers: EXPIRED" "$WORK/out"'

echo "# 18d2 planted: the Secret is missing"
D2NS="$(ns tenant-adm "$(usr adm)" "$(kyv adm uid-1)"),$(ns tenant-mach "$(usr mach)" "$(kyv mach uid-2)"),$(ns tenant-left '{"krateo.io/tenant-username":"left","krateo.io/tenant-retired":"2026-06-01T00:00:00Z"}' "$(kyv left uid-9)"),$(ns tenant-pers "$(usr pers)" "$(kyv pers uid-3)"),$(ns tenant-padm "$(usr padm)" "$(kyvp padm uid-p1)"),$(ns tenant-pmach "$(usr pmach)" "$(kyvp pmach uid-p2)"),$(ns tenant-ppers "$(usr ppers)" "$(kyvp ppers uid-p3)"),$(ns tenant-pblock "$(usr pblock)" "$(kyvp pblock uid-p4)"),$(ns tenant-pnogr "$(usr pnogr)" "$(kyvp pnogr uid-p5)"),$(ns tenant-pres "$(usr pres)" "$(kyvp pres uid-p6)")"
D2PEO="$(person padm uid-p1 Active oidc human $'dev\n/admins'),$(person pmach uid-p2 Active oidc service dev),$(person ppers uid-p3 Active oidc human dev),$(person pblock uid-p4 Blocked oidc human ''),$(person pnogr uid-p5 Active oidc human ''),$(person pres uid-p6 Reserved '' '' '')"
D2LED="{\"adm\":\"$LED\",\"mach\":\"$LED\",\"left\":\"$LED\",\"pers\":\"$LED\",\"pmach\":\"$LED\",\"ppers\":\"$LED\",\"pblock\":\"$LED\",\"pnogr\":\"$LED\",\"pres\":\"$LED\"}"
d2(){ astate "$D2NS" "" "$D2LED"; people "$D2PEO"; }
d2; who
check "no Secret, no Person: an administrator and a person look the same, both kept and reported" 'reported adm && reported pers && untouched adm "$LED" && untouched pers "$LED"'
check "the same for a machine, and for a user marked as retired: kept and reported" 'reported mach && reported left && untouched mach "$LED" && untouched left "$LED"'
check "the Person proves an administrator (group with the full path): exempt" 'grep -q "ns/tenant-padm: a platform admin -- exempt" "$WORK/out" && untouched padm ""'
check "the Person proves a machine: kept" 'grep -q "ns/tenant-pmach: identity pmach is a service, not a person" "$WORK/out" && untouched pmach "$LED"'
check "control: the Person proves a person who is no administrator: torn down" 'gone ppers'
check "a blocked Person holds no groups: cannot tell, kept and reported" 'reported pblock && untouched pblock "$LED"'
check "a Person without groups: cannot tell, kept and reported" 'reported pnogr && untouched pnogr "$LED"'
check "a reserved name: cannot tell, kept and reported" 'reported pres && untouched pres "$LED"'

echo "# 18d2b the Person's list of groups: cut, empty, missing (no Secret)"
D2B="$(ns tenant-pcut "$(usr pcut)" "$(kyvp pcut uid-c1)"),$(ns tenant-pcadm "$(usr pcadm)" "$(kyvp pcadm uid-c2)"),$(ns tenant-pempty "$(usr pempty)" "$(kyvp pempty uid-c3)"),$(ns tenant-pmiss "$(usr pmiss)" "$(kyvp pmiss uid-c4)"),$(ns tenant-pwhole "$(usr pwhole)" "$(kyvp pwhole uid-c5)"),$(ns tenant-pcsec "$(usr pcsec)" "$(kyvp pcsec uid-c6)")"
D2BP="$(person pcut uid-c1 Active oidc human dev cut),$(person pcadm uid-c2 Active oidc human $'dev\n/admins' cut),$(person pempty uid-c3 Active oidc human '[]'),$(person pmiss uid-c4 Active oidc human ''),$(person pwhole uid-c5 Active oidc human dev),$(person pcsec uid-c6 Active oidc human dev cut)"
d2b(){ astate "$D2B" "$(gsec pcsec-clientconfig uid-s1 pcsec oidc dev)" "{\"pcut\":\"$LED\",\"pempty\":\"$LED\",\"pmiss\":\"$LED\",\"pwhole\":\"$LED\",\"pcsec\":\"$LED\"}"; people "$D2BP"; }
d2b; who
check "a cut list: cannot tell, kept and reported" 'reported pcut && untouched pcut "$LED"'
check "a cut list that still shows the administrators' group: exempt" 'grep -q "ns/tenant-pcadm: a platform admin -- exempt" "$WORK/out" && untouched pcadm ""'
check "an empty list: kept and reported" 'reported pempty && untouched pempty "$LED"'
check "a missing list: kept and reported" 'reported pmiss && untouched pmiss "$LED"'
check "control: the same list, not cut, proves the person: torn down" 'gone pwhole'
check "control: a cut list takes no proof away that the Secret gives: torn down" 'gone pcsec'

echo "# 18d3 planted: both (the label's uid differs and the Secret is missing or another user's), trigger Person"
D3NS="$(ns tenant-adm "$(usr adm)" "$(kyvp adm uid-old-1)"),$(ns tenant-pers "$(usr pers)" "$(kyvp pers uid-old-2)"),$(ns tenant-none "$(usr none)" "$(kyvp none uid-old-3)"),$(ns tenant-johndoe '{}' "$(kyvp johndoe uid-old-4)"),$(ns tenant-sadm "$(usr sadm)" "$(kyvp sadm uid-p5)"),$(ns tenant-spers "$(usr spers)" "$(kyvp spers uid-p6)")"
D3PEO="$(person adm uid-new-1 Active oidc human admins),$(person pers uid-new-2 Active oidc human dev),$(person johndoe uid-new-4 Active oidc human dev),$(person spers uid-p6 Active oidc human '')"
D3SEC="$(gsec sadm-clientconfig uid-s5 sadm oidc admins),$(gsec spers-clientconfig uid-s6 spers oidc dev)"
d3(){ astate "$D3NS" "$D3SEC" "{\"pers\":\"$LED\",\"none\":\"$LED\",\"johndoe\":\"$LED\",\"spers\":\"$LED\"}"; people "$D3PEO"; }
d3; who
check "a recreated Person still proves the administrator" 'grep -q "ns/tenant-adm: a platform admin -- exempt" "$WORK/out" && untouched adm ""'
check "control: a recreated Person still proves the person: torn down" 'gone pers'
check "nothing left to read: kept and reported" 'reported none && untouched none "$LED"'
check "another user's Person under a rewritten name is no proof: kept and reported" 'reported johndoe && untouched johndoe "$LED"'
check "generated from the Person, the Secret alone proves the administrator" 'grep -q "ns/tenant-sadm: a platform admin -- exempt" "$WORK/out" && untouched sadm ""'
check "control: generated from the Person, the Secret alone proves the person: torn down, session gone (it holds no name claim)" 'gone spers && grep -q "deleted spers-clientconfig" "$WORK/out"'

echo "# 18d4 a record that cannot be read, a record that does not say how the user signed in, and the ledger"
astate "$(ns tenant-pers "$(usr pers)" "$(kyv pers uid-3)")" "$(gsec pers-clientconfig uid-3 pers oidc dev)" "{\"pers\":\"$LED\"}"; who
check "the Person kind is not installed although it is configured: skipped this pass, nothing torn down" 'grep -q "ns/tenant-pers: cannot read" "$WORK/out" && untouched pers "$LED"'
PN="" who
check "control: the same with no people namespace configured: the Secret proves the person" 'gone pers'
astate "$(ns tenant-unk "$(usr unk)" "$(kyv unk uid-1)"),$(ns tenant-nostrat "$(usr nostrat)" "$(kyv nostrat uid-2)"),$(ns tenant-other "$(usr other)" "$(kyv other uid-3)")" \
  "$(gsec unk-clientconfig uid-1 unk unknown dev),$(claim nostrat-clientconfig uid-2 nostrat),$(gsec other-clientconfig uid-3 somebody oidc dev)" "{\"unk\":\"$LED\",\"nostrat\":\"$LED\",\"other\":\"$LED\"}"; PN="" who
check "sign-in method unknown, absent, or a Secret that names somebody else: kept and reported" 'reported unk && reported nostrat && reported other && ! grep -q "^delete" "$FAKE_LOG"'
astate "$(ns tenant-hand '{"trial.krateo.io/duration-hours":"1"}' '{}'),$(ns tenant-plain '{}' '{}')" "" '{}'; PN="" who
check "a namespace without a user ends by its own duration annotation only" 'gone hand && ! gone plain && grep -q "WARN ns/tenant-plain: EXPIRED .*NOT torn down" "$WORK/out"'
d3; python3 - "$FAKE_STATE" <<'PYX'
import json,sys
p=sys.argv[1]; st=json.load(open(p)); st["configmaps"]["krateo-system/trial-ledger"]["data"]={"adm":"2026-01-02T00:00:00Z","pers":"2026-01-02T00:00:00Z"}; json.dump(st,open(p,"w"))
PYX
who
check "an administrator proven by the Person alone is released from the ledger, a person is not" '[ -z "$(ledger adm)" ] && [ "$(ledger pers)" = "$LED" ]'

echo "# 18d5 mutations: each broken copy must do the harm the checks above look for"
whomut(){ rm -rf "$WORK/mutw"; cp -R "$FILES" "$WORK/mutw"; python3 - "$WORK/mutw/trial-reaper.sh" "$1" "$2" <<'PYX' || { ko "mutation '$1' does not apply exactly once"; return 1; }
import sys
p,a,b=sys.argv[1:4]; s=open(p).read()
if s.count(a)!=1: sys.exit(1)
open(p,"w").write(s.replace(a,b))
PYX
}
whomut '    if not person:' '    if False:' && { d2; who "$WORK/mutw"; check "mutation: tearing down without proof ends the administrator whose Secret is missing (caught)" 'gone adm'; }
whomut ' or (uname==user and (exact or not trig))' '' && { d1; who "$WORK/mutw"; check "mutation: the uid alone no longer recognises the administrator and the machine (caught)" '! grep -q "ns/tenant-adm: a platform admin" "$WORK/out" && ! grep -q "identity mach is" "$WORK/out"'; }
whomut 'return None,False,False' 'pass' && { astate "$(ns tenant-pers "$(usr pers)" "$(kyv pers uid-3)")" "$(gsec pers-clientconfig uid-3 pers oidc dev)" "{\"pers\":\"$LED\"}"; who "$WORK/mutw"; check "mutation: an unreadable Person taken for none tears down (caught)" 'gone pers'; }
whomut ' and bool(groups)' '' && { astate "$D1NS" "$(gsec adm-clientconfig uid-new-1 adm oidc -)" '{}'; people ""; who "$WORK/mutw"; check "mutation: a Secret without groups taken for a person who is no administrator (caught)" 'gone adm'; }
whomut ' and 0<len(groups)<256' '' && { d2; who "$WORK/mutw"; check "mutation: a Person without groups taken for a person who is no administrator (caught)" 'gone pnogr'; }
whomut ' and not cut)' ')' && { d2b; who "$WORK/mutw"; check "mutation: a cut list taken for a whole one tears down (caught)" 'gone pcut'; }
whomut '((trig!="" and uid==trig) or exact)' 'True' && { d3; who "$WORK/mutw"; check "mutation: a rewritten name taken for the exact one tears down (caught)" 'gone johndoe'; }
rm -rf "$WORK/mutw"

echo "# 19 preview (TRIAL_PREVIEW_HOURS / TRIAL_PREVIEW_PLAN): a read-only pass for a length that is not configured yet"
# dstate: tenant-onboarding says trial/168; tenant-recent is 2h old, the others were created 2026-01-01.
dstate "" '{}'
writes(){ grep -E '^(delete|apply|patch|create) ' "$FAKE_LOG"; }   # the fake logs reads too: only mutations count
snap(){ { cat "$FAKE_STATE"; echo; writes; ls "$WORK" | grep -v '^out$' | sort; } | sha256sum | cut -c1-16; }
pv(){ ONESHOT=1 DRY_RUN=1 "$@" bash "$FILES/trial-reaper.sh" > "$WORK/out" 2>&1; }
dpass; check "control: with the configured 168h a 2h-old tenant is not expired" '! grep -q "ns/tenant-recent: EXPIRED" "$WORK/out" && grep -q "ns/tenant-none: EXPIRED" "$WORK/out"'
before="$(snap)"
pv env TRIAL_PREVIEW_HOURS=1; rc=$?
check "preview 1h: exit 0, says it is a preview and writes nothing" '[ $rc = 0 ] && grep -q "PREVIEW: tenant-onboarding is replaced for this pass by hours=1" "$WORK/out" && grep -q "nothing is written" "$WORK/out"'
check "preview 1h: the 2h-old tenant would now end (the configured length alone keeps it)" 'grep -q "ns/tenant-recent: EXPIRED .*DRY_RUN (would tear down)" "$WORK/out"'
check "preview leaves the state, the mutation log and the work directory exactly as they were" '[ "$(snap)" = "$before" ] && [ -z "$(writes)" ]'
pv env TRIAL_PREVIEW_HOURS=100000; rc=$?
check "preview: a length above 87600 is refused before any read" '[ $rc = 2 ] && grep -q "REFUSED" "$WORK/out" && ! grep -q "ns/tenant" "$WORK/out"'
pv env TRIAL_PREVIEW_HOURS=0; check "preview: 0 is refused" '[ $? = 2 ]'
pv env TRIAL_PREVIEW_HOURS=1,5; check "preview: 1,5 is refused" '[ $? = 2 ]'
pv env TRIAL_PREVIEW_PLAN=unmetered; check "preview: a plan other than trial or standard is refused" '[ $? = 2 ]'
pv env TRIAL_PREVIEW_PLAN=standard; rc=$?
check "preview plan standard: no tenant would end on the default (tenant-ann has its own 1h annotation, which wins)" '[ $rc = 0 ] && ! grep -q "ns/tenant-none: EXPIRED" "$WORK/out" && grep -q "ns/tenant-ann: EXPIRED" "$WORK/out"'
ONESHOT=1 DRY_RUN=0 TRIAL_PREVIEW_HOURS=1 bash "$FILES/trial-reaper.sh" > "$WORK/out" 2>&1; rc=$?
check "preview with DRY_RUN off is refused and tears nothing down" '[ $rc = 2 ] && grep -q "a preview needs DRY_RUN=1" "$WORK/out" && [ -z "$(writes)" ]'
pv env TRIAL_PREVIEW_HOURS=1 CREDITS_ENABLED=1; rc=$?
check "preview with credits on: the credit pass is skipped, no credit state written" '[ $rc = 0 ] && [ -z "$(writes)" ] && ! grep -q "\[credit\]" "$WORK/out"'
# the loop and the preview share a pod: a preview run while a pass has its files must not touch them
mkdir -p "$WORK/loop" && echo '{"keep":1}' > "$WORK/ns.json"
pv env TRIAL_PREVIEW_HOURS=1; check "preview does not touch the running pass's files in the shared TMPDIR" '[ "$(cat "$WORK/ns.json")" = "{\"keep\":1}" ]'
rm -rf "$WORK/loop" "$WORK/ns.json"

echo "# 19b mutations of the preview: each broken copy of the script must be caught by the symptom the checks above look for"
mutant(){ rm -rf "$WORK/mut"; cp -R "$FILES" "$WORK/mut"; sed -i.bak "$1" "$WORK/mut/trial-reaper.sh"; rm -f "$WORK/mut/trial-reaper.sh.bak"
  if cmp -s "$FILES/trial-reaper.sh" "$WORK/mut/trial-reaper.sh"; then ko "mutation '$1' changed nothing (the test proves nothing)"; return 1; fi; }
mrun(){ dstate "" '{}'; ONESHOT=1 DRY_RUN="${DR:-1}" TRIAL_PREVIEW_HOURS=1 "$@" bash "$WORK/mut/trial-reaper.sh" > "$WORK/out" 2>&1; }
mutant 's|^  TMP="$(mktemp -d)".*$|  :|' && { echo '{"keep":1}' > "$WORK/ns.json"; mrun env
  check "mutation: a preview that works in the shared directory overwrites the loop's files (caught)" '[ "$(cat "$WORK/ns.json")" != "{\"keep\":1}" ]'; rm -f "$WORK/ns.json"; }
mutant 's|if \[ "$DRY" != 1 \]; then echo "\[reap\] REFUSED: a preview needs DRY_RUN=1" >&2; exit 2; fi|:|' && { DR=0 mrun env
  check "mutation: a preview that does not insist on DRY_RUN=1 tears tenants down (caught)" '[ -n "$(writes)" ]'; }
mutant 's|onboarding\["trial-duration-hours"\]=os.environ\["TRIAL_PREVIEW_HOURS"\]|pass|' && { mrun env
  check "mutation: a preview that ignores its length reports the configured one (caught)" '! grep -q "ns/tenant-recent: EXPIRED" "$WORK/out"'; }
rm -rf "$WORK/mut"

echo "# 20 a strip refused by the reaper's delete policy does not stop the teardown; any other error still does"
state "$(ns tenant-john '{"krateo.io/tenant-username":"john"}' "$(kyv john uid-j)")" \
  "$(claim john-clientconfig uid-j john | sed 's/"annotations"/"_patch_error":"policy","annotations"/'),$(claim john-clientconfig-stepup uid-js john)" '{}'
teardown tenant-john; rc=$?
check "policy refusal: exit 0, the teardown goes on and deletes the namespace" '[ $rc = 0 ] && logged "delete namespace tenant-john"'
check "policy refusal: warned, nothing hidden; the step-up (not refused) is deleted" 'grep -q "john-clientconfig left in place: refused by the reaper.s delete policy" "$WORK/out" && logged "delete secret krateo-system/john-clientconfig-stepup"'
check "policy refusal: the ledger holds the user (the next sign-in is refused by the re-login policy)" '[ -n "$(ledger john)" ]'
state "$(ns tenant-jane '{"krateo.io/tenant-username":"jane"}' "$(kyv jane uid-n)")" \
  "$(claim jane-clientconfig uid-n jane | sed 's/"annotations"/"_patch_error":"Forbidden","annotations"/')" '{}'
teardown tenant-jane; rc=$?
check "any other error: exit 1, the namespace is NOT deleted, the next pass retries" '[ $rc = 1 ] && ! logged "delete namespace tenant-jane"'
mutant_td(){ rm -rf "$WORK/mutd"; cp -R "$FILES" "$WORK/mutd"; sed -i.bak "$1" "$WORK/mutd/trial-teardown.sh"; rm -f "$WORK/mutd/trial-teardown.sh.bak"; cmp -s "$FILES/trial-teardown.sh" "$WORK/mutd/trial-teardown.sh" && { ko "teardown mutation changed nothing"; return 1; }; return 0; }
mutant_td "s|elif grep -q \"ValidatingAdmissionPolicy 'trial-reaper-delete'\" \"\$TMPD/err\"; then|elif false; then|" && {
  state "$(ns tenant-john '{"krateo.io/tenant-username":"john"}' "$(kyv john uid-j)")" "$(claim john-clientconfig uid-j john | sed 's/"annotations"/"_patch_error":"policy","annotations"/')" '{}'
  HOSTNS=tenant-john CHILDREN="" bash "$WORK/mutd/trial-teardown.sh" > "$WORK/out" 2>&1; rc=$?
  check "mutation: a teardown that treats the policy refusal as any error stops (caught)" '[ $rc = 1 ] && ! logged "delete namespace tenant-john"'; }
rm -rf "$WORK/mutd"

echo "# 20b the CRs are deleted through the version they run (an unversioned write goes through the oldest served version)"
state "$(ns tenant-john '{"krateo.io/tenant-username":"john"}' "$(kyv john uid-j)")" "$(claim john-clientconfig uid-j john)" '{}'
python3 - "$FAKE_STATE" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
st["ssk"] = [{"metadata": {"name": "john-cr", "namespace": "tenant-john", "labels": {"krateo.io/composition-version": "v0-3-74"}}}]
json.dump(st, open(sys.argv[1], "w"))
PY
HOSTNS=tenant-john CHILDREN="john-cr:john-cluster" bash "$FILES/trial-teardown.sh" > "$WORK/out" 2>&1; rc=$?
check "the CR is deleted through the version of its label" '[ $rc = 0 ] && logged "delete ssk tenant-john/john-cr via selfservicekrateoes.v0-3-74.composition.krateo.io"'
check "no delete names the CR without a version" '! grep -q "via selfservicekrateoes.composition.krateo.io" "$FAKE_LOG"'
state "$(ns tenant-john '{"krateo.io/tenant-username":"john"}' "$(kyv john uid-j)")" "$(claim john-clientconfig uid-j john)" '{}'
python3 - "$FAKE_STATE" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
st["ssk"] = [{"metadata": {"name": "john-cr", "namespace": "tenant-john", "labels": {}}}]
json.dump(st, open(sys.argv[1], "w"))
PY
HOSTNS=tenant-john CHILDREN="john-cr:john-cluster" bash "$FILES/trial-teardown.sh" > "$WORK/out" 2>&1; rc=$?
check "a CR without the version label is NOT deleted, the pass fails and the namespace stays" '[ $rc = 1 ] && ! grep -q "^delete ssk" "$FAKE_LOG" && ! logged "delete namespace tenant-john" && grep -q "no usable krateo.io/composition-version label" "$WORK/out"'

echo "# 21 the end of a trial strips the session Secret and keeps the claim; it never deletes it"
state "$(ns tenant-john '{"krateo.io/tenant-username":"john"}' "$(kyv john uid-j)")" \
  "$(claim john-clientconfig uid-j john),$(claim john-clientconfig-stepup uid-js john)" '{}'
teardown tenant-john; rc=$?
check "exit 0, namespace deleted" '[ $rc = 0 ] && logged "delete namespace tenant-john"'
check "the session Secret is still there with its claim, username and groups, and has no certificate and no key" 'stripped john-clientconfig && python3 -c "import json,sys; a=json.load(open(sys.argv[1]))[\"claims\"][\"krateo-system/john-clientconfig\"][\"metadata\"][\"annotations\"]; sys.exit(0 if a.get(\"authn.krateo.io/username\")==\"john\" and a.get(\"authn.krateo.io/groups\")==\"dev\" else 1)" "$FAKE_STATE"'
check "the session Secret was patched, never deleted; the step-up Secret was deleted" 'logged "patch secret krateo-system/john-clientconfig" && ! logged "delete secret krateo-system/john-clientconfig" && logged "delete secret krateo-system/john-clientconfig-stepup"'
check "the ledger holds the user (it refuses the sign-in while the entry exists)" '[ -n "$(ledger john)" ]'
: > "$FAKE_LOG"; teardown tenant-john
check "a second pass over a stripped Secret writes nothing more to it" '[ "$(grep -c "^patch secret krateo-system/john-clientconfig$" "$FAKE_LOG")" = 0 ] && grep -q "john-clientconfig is already stripped" "$WORK/out"'
state "$(ns tenant-kim '{"krateo.io/tenant-username":"kim"}' "$(kyv kim uid-k)")" \
  "$(claim kim-clientconfig uid-k kim)" '{}'
python3 - "$FAKE_STATE" <<'PY'
import json, sys
st = json.load(open(sys.argv[1])); a = st["claims"]["krateo-system/kim-clientconfig"]["metadata"]["annotations"]
a.pop("authn.krateo.io/claim", None); json.dump(st, open(sys.argv[1], "w"))
PY
teardown tenant-kim; rc=$?
check "a session Secret without a claim is deleted (there is no name to keep and no certificate may outlive the trial); never patched; the teardown goes on" '[ $rc = 0 ] && logged "delete secret krateo-system/kim-clientconfig" && ! logged "patch secret krateo-system/kim-clientconfig" && grep -q "deleted kim-clientconfig: it holds no name claim" "$WORK/out" && logged "delete namespace tenant-kim"'
mutant_td "s|else \"strip\"|else \"delete\"|" && {
  state "$(ns tenant-john '{"krateo.io/tenant-username":"john"}' "$(kyv john uid-j)")" "$(claim john-clientconfig uid-j john)" '{}'
  HOSTNS=tenant-john CHILDREN="" bash "$WORK/mutd/trial-teardown.sh" > "$WORK/out" 2>&1
  check "mutation: a teardown that deletes the session Secret again loses the claim (caught)" '! stripped john-clientconfig && logged "delete secret krateo-system/john-clientconfig"'; }
mutant_td "s|if not claim or|if False or|" && {
  state "$(ns tenant-kim '{"krateo.io/tenant-username":"kim"}' "$(kyv kim uid-k)")" "$(claim kim-clientconfig uid-k kim)" '{}'
  python3 - "$FAKE_STATE" <<'PY'
import json, sys
st = json.load(open(sys.argv[1])); st["claims"]["krateo-system/kim-clientconfig"]["metadata"]["annotations"].pop("authn.krateo.io/claim"); json.dump(st, open(sys.argv[1], "w"))
PY
  HOSTNS=tenant-kim CHILDREN="" bash "$WORK/mutd/trial-teardown.sh" > "$WORK/out" 2>&1
  check "mutation: a teardown that strips a Secret without a claim instead of deleting it is caught" 'logged "patch secret krateo-system/kim-clientconfig"'; }
mutant_td "s|\"authn.krateo.io/credential-stripped-at\": now|\"x\": now|" && {
  state "$(ns tenant-john '{"krateo.io/tenant-username":"john"}' "$(kyv john uid-j)")" "$(claim john-clientconfig uid-j john)" '{}'
  HOSTNS=tenant-john CHILDREN="" bash "$WORK/mutd/trial-teardown.sh" > "$WORK/out" 2>&1
  check "mutation: a strip that does not mark the time is caught" '! stripped john-clientconfig'; }
mutant_td "s|\"data\": {\"client-certificate-data\": None, \"client-key-data\": None}|\"data\": {}|" && {
  state "$(ns tenant-john '{"krateo.io/tenant-username":"john"}' "$(kyv john uid-j)")" "$(claim john-clientconfig uid-j john)" '{}'
  HOSTNS=tenant-john CHILDREN="" bash "$WORK/mutd/trial-teardown.sh" > "$WORK/out" 2>&1
  check "mutation: a strip that does not remove the certificate and the key is caught" '! stripped john-clientconfig'; }
rm -rf "$WORK/mutd"

echo "# 20b the reaper asks for a Secret's metadata only, never its content"
state "$(ns tenant-john '{"krateo.io/tenant-username":"john"}' "$(kyv john uid-j)")" "$(claim john-clientconfig uid-j john)" '{}'
teardown tenant-john; rc=$?
check "the teardown asks for six named fields of the session Secret, never the whole metadata, never json/yaml/.data" '[ $rc = 0 ] && grep -q "^get secret krateo-system/john-clientconfig -o jsonpath={.metadata.uid}.*.*username-label}$" "$FAKE_LOG" && ! grep -Eq "^get secret .* -o (json$|yaml$|jsonpath=.*\.data|jsonpath=\{\.metadata\}|jsonpath=\{\.metadata\.annotations\})" "$FAKE_LOG"'
mutant_td "s|-o \"\$JP\" > \"\$TMPD/s.tsv\"|-o json > \"\$TMPD/s.tsv\"|" && {
  state "$(ns tenant-john '{"krateo.io/tenant-username":"john"}' "$(kyv john uid-j)")" "$(claim john-clientconfig uid-j john)" '{}'
  HOSTNS=tenant-john CHILDREN="" bash "$WORK/mutd/trial-teardown.sh" > "$WORK/out" 2>&1; rc=$?
  check "mutation: a teardown that asks for the whole Secret is stopped by the fake (caught)" '[ $rc != 0 ] && grep -q "asked for a Secret.s content" "$WORK/out"'; }
mutant_td "s|-o \"\$JP\" > \"\$TMPD/s.tsv\"|-o 'jsonpath={.metadata}' > \"\$TMPD/s.tsv\"|" && {
  state "$(ns tenant-john '{"krateo.io/tenant-username":"john"}' "$(kyv john uid-j)")" "$(claim john-clientconfig uid-j john)" '{}'
  HOSTNS=tenant-john CHILDREN="" bash "$WORK/mutd/trial-teardown.sh" > "$WORK/out" 2>&1; rc=$?
  check "mutation: a teardown that asks for the whole metadata (last-applied-configuration with it) is stopped by the fake (caught)" '[ $rc != 0 ] && grep -q "asked for a Secret.s content" "$WORK/out"'; }
rm -rf "$WORK/mutd"

echo "# 22 a Secret made with kubectl apply carries its whole old contents in last-applied-configuration: the strip removes that too, and nothing is printed"
plant(){ python3 - "$FAKE_STATE" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
st["claims"]["krateo-system/john-clientconfig"]["metadata"]["annotations"]["kubectl.kubernetes.io/last-applied-configuration"] = '{"data":{"client-key-data":"PLANTED-SECRET-VALUE"}}'
json.dump(st, open(sys.argv[1], "w"))
PY
}
state "$(ns tenant-john '{"krateo.io/tenant-username":"john"}' "$(kyv john uid-j)")" "$(claim john-clientconfig uid-j john)" '{}'
plant
check "before: the planted value is in the Secret" 'grep -q PLANTED-SECRET-VALUE "$FAKE_STATE"'
teardown tenant-john; rc=$?
check "after: the planted value is nowhere in the Secret, the log or the output, and the Secret is stripped" '[ $rc = 0 ] && stripped john-clientconfig && ! grep -q PLANTED "$FAKE_STATE" "$FAKE_LOG" "$WORK/out"'
mutant_td "s|\"kubectl.kubernetes.io/last-applied-configuration\": None|\"x\": None|" && {
  state "$(ns tenant-john '{"krateo.io/tenant-username":"john"}' "$(kyv john uid-j)")" "$(claim john-clientconfig uid-j john)" '{}'; plant
  HOSTNS=tenant-john CHILDREN="" bash "$WORK/mutd/trial-teardown.sh" > "$WORK/out" 2>&1
  check "mutation: a strip that leaves last-applied-configuration behind keeps the old contents (caught)" 'grep -q PLANTED-SECRET-VALUE "$FAKE_STATE"'; }
rm -rf "$WORK/mutd"

echo "# 19 two switches: blocking over-limit customers and tearing down expired trials are decided apart"
# a fake showback of its own (the one of section 12 was stopped in section 16)
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
python3 "$HERE/fake/showback.py" "$PORT" "$SBCFG" "$SBLOG" & SBPID=$!
trap 'kill $SBPID 2>/dev/null; rm -rf "$WORK"' EXIT
for _ in $(seq 1 50); do (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null && break; sleep 0.1; done
printf 'tok-reaper' > "$WORK/token"
# tenant-a (alice, trial, spent 9.0 of 7.5, so over) is ALSO an expired trial (annotated 1 h, created 2026-01-01); tenant-b (bob) is within his allowance.
sw_state(){ credit_state '{"tenant-b":"standard"}'
  python3 - "$FAKE_STATE" <<'PY'
import json,sys
p=sys.argv[1]; st=json.load(open(p))
st["namespaces"]["tenant-a"]["metadata"]["annotations"]={"trial.krateo.io/duration-hours":"1"}
json.dump(st,open(p,"w"))
PY
  sb '{"records":{"alice":[{"start":"2026-12-02T00:00:00Z","usd":9.0}],"bob":[{"start":"2026-12-02T00:00:00Z","usd":3.0}]}}'; : > "$FAKE_LOG"; }
sw(){ # env assignments as arguments: DRY_RUN=.. DRY_TEARDOWN=.. DRY_CREDITS=..
  sw_state
  env -u DRY_RUN -u DRY_TEARDOWN -u DRY_CREDITS CREDITS_ENABLED=1 CREDIT_NOW="$NOW" SHOWBACK_URL="http://127.0.0.1:$PORT" SHOWBACK_TOKEN_FILE="$WORK/token" ONESHOT=1 RECONCILE_INTERVAL=1 "$@" \
    bash "$FILES/trial-reaper.sh" > "$WORK/out" 2>&1; }
sw DRY_RUN=false DRY_TEARDOWN=true DRY_CREDITS=false
check "blocking on, tearing down off: the over-limit customer is suspended in the state" '[ "$(field tenant-a state)" = suspended ] && [ "$(field tenant-b state)" = active ]'
check "blocking on, tearing down off: the expired trial is only reported, nothing is deleted" '! grep -q "delete namespace" "$FAKE_LOG" && grep -q "ns/tenant-a: EXPIRED .* -> DRY_RUN (would tear down)" "$WORK/out"'
check "blocking on, tearing down off: the expired trial is still metered (it stays a live customer)" 'grep -q "ns/tenant-a: plan trial, spend 9.0000 of 7.50" "$WORK/out"'
sw DRY_RUN=false DRY_TEARDOWN=false DRY_CREDITS=true
check "tearing down on, blocking off: the expired trial is torn down" 'grep -q "delete namespace tenant-a" "$FAKE_LOG"'
check "tearing down on, blocking off: the figures are kept current but nobody is suspended" '[ "$(field tenant-b state)" = active ] && [ -n "$(entry tenant-b)" ] && grep -q "blocking is OFF" "$WORK/out"'
check "the two switches are booleans in the schema, with no default (a string such as \"false\" is refused, a key left out follows dryRun)" 'python3 -c "import json,sys; p=json.load(open(sys.argv[1]))[\"properties\"]; sys.exit(0 if all(p[k][\"type\"]==\"boolean\" and \"default\" not in p[k] for k in (\"blockOverLimit\",\"tearDownExpired\")) else 1)" "$HERE/../values.schema.json"'
sw DRY_RUN=true DRY_TEARDOWN=false DRY_CREDITS=false
check "DRY_RUN true is the master: both off whatever the two say, nothing written or deleted" '! grep -Eq "^(apply|delete|patch|create)" "$FAKE_LOG" && grep -q "DRY_RUN (would tear down)" "$WORK/out"'
sw DRY_RUN=false
check "DRY_RUN false alone (an environment from before the switches): both live, as it was" 'grep -q "delete namespace tenant-a" "$FAKE_LOG" && [ "$(field tenant-b state)" = active ] && [ -n "$(entry tenant-b)" ]'
sw
check "nothing set at all: both in practice mode (the default is the safe one)" '! grep -Eq "^(apply|delete|patch|create)" "$FAKE_LOG"'
sw DRY_RUN=true
check "practice mode counts, without names: the SUMMARY line says who is at or over (1 of 2 metered) and that nobody is blocked" 'grep -q "SUMMARY: 2 metered tenant(s) read, 1 at or over their allowance (trial_exhausted 1)" "$WORK/out" && grep -q "blocking is OFF" "$WORK/out" && ! grep "SUMMARY" "$WORK/out" | grep -q "alice\|bob\|tenant-a"'
sw DRY_RUN=false DRY_TEARDOWN=true DRY_CREDITS=false
check "live blocking: the SUMMARY line says it is ON" 'grep -q "SUMMARY: .*blocking is ON" "$WORK/out"'
# the preview exec on a live reaper: DRY_RUN=1 on top of a live environment must still write and delete nothing
sw DRY_RUN=1 DRY_TEARDOWN=0 DRY_CREDITS=0 TRIAL_PREVIEW_HOURS=1
check "a preview forced with DRY_RUN=1 on a live reaper changes nothing" '! grep -Eq "^(apply|delete|patch|create)" "$FAKE_LOG"'
kill $SBPID 2>/dev/null

echo "# $pass passed, $fail failed"
[ "$fail" = 0 ]
