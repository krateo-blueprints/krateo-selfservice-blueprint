#!/usr/bin/env bash
# Trial expiry RECONCILER (a loop, not a per-trial cron). Platform singleton.
#
# A trial is a TENANT NAMESPACE on the trial plan. Nothing a tenant can edit decides it: tenants
# hold update/patch on the composition CRs in their namespace, so CR annotations are ignored.
# The plan and the trial length come from, in order:
#   - the namespace's own annotations llm.krateo.io/plan and trial.krateo.io/duration-hours
#     (for namespaces an admin creates by hand; tenants cannot edit their namespace);
#   - krateo-system ConfigMaps, which tenants cannot read or edit:
#       tenant-plans       <namespace>: trial | standard   (per-tenant overrides, admin-written)
#       tenant-trial-durations  <namespace>: "<hours>"   (optional, admin-written: ONE tenant's trial length,
#                          decimal allowed e.g. "0.5"; only a trial-plan tenant; an invalid entry is logged and ignored)
#       tenant-onboarding  default-llm-plan, trial-duration-hours   (deploy-time config)
#       tenant-credit-allowances  <owner>: "<usd>"   (credits only: per-owner LLM allowance override)
#   - otherwise the plan is trial with no length, i.e. no expiry.
# They are not stamped on a Kyverno-generated namespace on purpose: onboarding generates it
# with synchronize: true, which rewrites its metadata on every sync.
#
# Trial length precedence: the namespace annotation trial.krateo.io/duration-hours, then
# tenant-trial-durations[<namespace>], then tenant-onboarding trial-duration-hours (the last two on the trial plan only).
# Deadline = namespace creationTimestamp (immutable) + duration-hours, recomputed every pass.
# A tenant whose user (or, for older entries, namespace) is listed in krateo-system/trial-ledger
# has already expired: it is torn down whatever its deadline, which removes a namespace
# onboarding regenerated when the user logged in again.
#
# Env: RECONCILE_INTERVAL (s, default 300); ONESHOT=1 runs one pass; DRY_RUN (default ON:
# 1/true/yes = report only); TENANT_LABEL (default krateo.io/tenant=true) and TENANT_NS_PREFIX
# (default tenant-): only a namespace carrying the label OR the prefix qualifies; CREDIT_NS
# (default krateo-system): where the trial ConfigMaps live; KUBECONFIG optional.
#
# A PLATFORM ADMIN is never a trial. Signal: the groups annotation authn.krateo.io/groups on the user's own
# <user>-clientconfig Secret (written by authn from the client certificate's O=, in krateo-system where tenants
# hold no rights): a group listed in ADMIN_GROUPS (newline-separated, default "admins") exempts the namespace: not
# torn down, not metered, not ledgered. Each pass also removes from trial-ledger any entry whose user is proven
# an admin the same way (an admin wrongly recorded earlier is released), and only those entries.
#
# A trial is a PERSON's. A tenant namespace whose identity is not a person is never a trial and
# never torn down, whatever the plan, the length or the ledger says. NON_PERSON_STRATEGIES (default
# serviceaccount,self) are machines: core-provider, the CDC identities, snowplow-seed, authn itself.
#
# WHO the namespace belongs to is read from what authn wrote about the user, in two places:
#   - the metadata (jsonpath, never the data) of the <user>-clientconfig Secret in CREDIT_NS: strategy and groups;
#   - the user's Person object in PEOPLE_NAMESPACE (empty = not read): strategy, principal and issued groups.
# Either one may be the object the namespace was generated from. A record counts as this namespace's when its uid is
# the namespace's Kyverno trigger-uid, or when it names exactly the user of the annotation krateo.io/tenant-username
# (a record that was recreated has another uid and is still that user's). Either one saying "administrator" or
# "machine" is enough to exempt the namespace.
# ONLY A PROVEN PERSON IS TORN DOWN. When no record proves a person who is not an administrator (it is missing, it is
# another user's, it does not say how the user signed in, it lists no groups), the namespace is NOT torn down and every pass reports
# it, with the number of such namespaces at the end of the pass; its
# LLM credit is still metered. A record that cannot be read for any reason but NotFound skips the namespace for the pass.
# A namespace with no user at all is one an administrator made by hand: it ends only by its own duration annotation.
#
# USD LLM credits (CREDITS_ENABLED=1): for every namespace that is a person's tenant and is not being
# torn down, the pass hands (namespace, plan, signup, owner) to llm-credit.py, which reads the owner's
# spend from the usage ledger (showback >= 0.4.0, GET /v1/usage/sum, metric llm_cost_usd, source gateway) and writes CREDIT_NS/llm-credit-state. It never touches a key
# Secret: the selfservice chart reads the state and the gateway refuses a suspended key. The plan and
# signup are the values computed below, not re-derived. CREDIT_* / SHOWBACK_* env: see llm-credit.py.
set -uo pipefail
K=(kubectl); [ -n "${KUBECONFIG:-}" ] && K+=(--kubeconfig "$KUBECONFIG")
INTERVAL="${RECONCILE_INTERVAL:-300}"
# Two independent switches. DRY_TEARDOWN: 1 = an expired trial is only reported, 0 = it is torn down. DRY_CREDITS: 1 = the over-limit
# customers are only reported (llm-credit-state is not written, so nobody is blocked), 0 = the state is written and the gateway answers 402.
# DRY_RUN is the older single switch and it stays the master: DRY_RUN true (and unset, the default) puts BOTH in practice mode whatever the two
# say, which is what lets `kubectl exec ... env DRY_RUN=1 ...` preview safely on a live reaper. With DRY_RUN false each switch decides for
# itself, and an unset one is live, so an environment written before the switches existed keeps its meaning. The chart sets DRY_RUN true only when
# both are in practice mode.
dry_flag(){ case "$1" in 1|true|True|TRUE|yes) echo 1 ;; *) echo 0 ;; esac; }
if [ "$(dry_flag "${DRY_RUN:-1}")" = 1 ]; then DRY=1; DRY_CREDITS=1
else DRY=$(dry_flag "${DRY_TEARDOWN:-0}"); DRY_CREDITS=$(dry_flag "${DRY_CREDITS:-0}"); fi
MASTER_DRY=$(dry_flag "${DRY_RUN:-1}")   # the whole reaper in practice mode (DRY_RUN): the credit pass then only releases, it does not notify or write the figures
export MASTER_DRY DRY DRY_CREDITS TENANT_NS_PREFIX="${TENANT_NS_PREFIX:-tenant-}" TENANT_LABEL="${TENANT_LABEL:-krateo.io/tenant=true}"
export CREDIT_NS="${CREDIT_NS:-krateo-system}"
export ADMIN_GROUPS="${ADMIN_GROUPS-admins}"
export NON_PERSON_STRATEGIES="${NON_PERSON_STRATEGIES:-serviceaccount,self}"
HERE="$(cd "$(dirname "$0")" && pwd)"
TD="$HERE/trial-teardown.sh"
CP="$HERE/llm-credit.py"
case "${CREDITS_ENABLED:-0}" in 1|true|True|TRUE|yes) CREDITS=1 ;; *) CREDITS=0 ;; esac
export CREDITS DRY DRY_CREDITS
TMP="${TMPDIR:-/tmp}"

# PREVIEW (TRIAL_PREVIEW_HOURS and/or TRIAL_PREVIEW_PLAN, only with DRY_RUN on): ONE read-only pass for a length or plan that is not in
# tenant-onboarding yet, run by hand in the reaper's own pod (kubectl exec ... env ONESHOT=1 DRY_RUN=1 TRIAL_PREVIEW_HOURS=48 ...). The
# values replace the tenant-onboarding ones for this pass only; everything else is read as the running loop reads it, so the report is
# the loop's own. It writes nothing: no teardown, no ledger change, no credit state (the credit pass is skipped), no Secret. It uses a
# private work directory, so the loop running in the same pod never sees its files.
if [ -n "${TRIAL_PREVIEW_HOURS:-}${TRIAL_PREVIEW_PLAN:-}" ]; then
  if [ "$DRY" != 1 ]; then echo "[reap] REFUSED: a preview needs DRY_RUN=1" >&2; exit 2; fi
  if [ -n "${TRIAL_PREVIEW_HOURS:-}" ] && ! python3 -c 'import re,sys; v=sys.argv[1]; sys.exit(0 if re.fullmatch(r"[0-9]+(\.[0-9]+)?",v) and 0<float(v)<=87600 else 1)' "$TRIAL_PREVIEW_HOURS"; then
    echo "[reap] REFUSED: TRIAL_PREVIEW_HOURS must be a decimal above 0 and at most 87600" >&2; exit 2
  fi
  case "${TRIAL_PREVIEW_PLAN:-trial}" in trial|standard) ;; *) echo "[reap] REFUSED: TRIAL_PREVIEW_PLAN must be trial or standard" >&2; exit 2 ;; esac
  TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
  export TRIAL_PREVIEW_HOURS="${TRIAL_PREVIEW_HOURS:-}" TRIAL_PREVIEW_PLAN="${TRIAL_PREVIEW_PLAN:-}"
  CREDITS=0; export CREDITS ONESHOT=1
  echo "[reap] PREVIEW: tenant-onboarding is replaced for this pass by hours=${TRIAL_PREVIEW_HOURS:-(as is)} plan=${TRIAL_PREVIEW_PLAN:-(as is)}; nothing is written" >&2
fi

# configmap NAME: its JSON, or {} when it does not exist; any other error fails the pass.
configmap(){
  if "${K[@]}" get configmap "$1" -n "$CREDIT_NS" -o json > "$TMP/cm-$1.json" 2> "$TMP/err"; then return 0; fi
  grep -q NotFound "$TMP/err" && { echo '{}' > "$TMP/cm-$1.json"; return 0; }
  echo "[reap] ERROR reading configmap ${CREDIT_NS}/$1: $(cat "$TMP/err")" >&2; return 1
}

reconcile(){
  if ! "${K[@]}" get namespaces -o json > "$TMP/ns.json" 2> "$TMP/err"; then
    echo "[reap] ERROR listing namespaces: $(cat "$TMP/err")" >&2; return 1
  fi
  if ! "${K[@]}" get selfservicekrateoes.composition.krateo.io -A -o json > "$TMP/ssk.json" 2> "$TMP/err"; then
    echo "[reap] ERROR listing SelfserviceKrateo: $(cat "$TMP/err")" >&2; return 1
  fi
  configmap tenant-onboarding && configmap tenant-plans && configmap trial-ledger && configmap tenant-trial-durations || return 1
  # Admin allowance overrides, keyed by owner (credits only). Missing = none; any other read error fails the pass.
  rm -f "$TMP/cm-tenant-credit-allowances.json"
  if [ "$CREDITS" = 1 ]; then configmap tenant-credit-allowances || return 1; fi
  rm -f "$TMP/credit-in.json"
  # Python does the date math and emits, per trial namespace to tear down, one line:
  #   TEARDOWN <ns> <cr>:<cluster> <cr>:<cluster> ...
  # <cluster> is the chart's clusterName (lower, trunc 40, trailing "-" trimmed): the
  # vcluster label value and the parent client-key Secret prefix.
  python3 - "$TMP" <<'PY' | while read -r verb ns pairs; do
import json,sys,os,datetime
tmp=sys.argv[1]
load=lambda n: json.load(open(f"{tmp}/{n}.json"))
data=lambda cm: (load(cm).get("data") or {})
now=datetime.datetime.now(datetime.timezone.utc)
import subprocess
nonperson={x.strip() for x in os.environ["NON_PERSON_STRATEGIES"].split(",") if x.strip()}
# authn stores a group as the identity source states it: "admins" or "/admins". Both sides are compared without one leading slash (the chart's helper
# trial-reaper.isAdminGroup does the same in the policies; the env value comes already trimmed from the chart).
norm=lambda g: g[1:] if g.startswith("/") else g
admin_groups={norm(g) for g in os.environ.get("ADMIN_GROUPS","").split("\n") if g}
def kubectl(*a):
    cmd=["kubectl"]+(["--kubeconfig",os.environ["KUBECONFIG"]] if os.environ.get("KUBECONFIG") else [])
    return subprocess.run(cmd+list(a),capture_output=True,text=True)
def read_identity(user):
    """The metadata (never the data) of <user>-clientconfig: (uid, strategy, username, groups), None when the
    Secret does not exist, False when it cannot be read. groups come from authn's annotation, one per line."""
    r=kubectl("get","secret",user+"-clientconfig","-n",os.environ["CREDIT_NS"],"-o",
          'jsonpath={.metadata.uid}{"\\t"}{.metadata.annotations.authn\\.krateo\\.io/strategy}{"\\t"}'
          '{.metadata.annotations.authn\\.krateo\\.io/username}{"\\t"}{.metadata.annotations.authn\\.krateo\\.io/groups}')
    if r.returncode!=0:
        return None if "NotFound" in r.stderr else False
    uid,strat,uname,groups=(r.stdout.split("\t",3)+["","","",""])[:4]
    return uid,strat,uname,[g for g in groups.split("\n") if g]
people_ns=os.environ.get("PEOPLE_NAMESPACE","")
def read_person(user):
    """The user's Person object: (uid, username, state, strategy, principal, issued groups, list cut), None when there is none (or
    PEOPLE_NAMESPACE is empty), False when it cannot be read (a cluster without the kind included)."""
    if not people_ns: return None
    import hashlib
    # authn's name for it: "person-" and the first 16 hex characters of the SHA-256 of the exact username
    name="person-"+hashlib.sha256(user.encode()).hexdigest()[:16]
    r=kubectl("get","people.person.authn.krateo.io",name,"-n",people_ns,"-o",
          'jsonpath={.metadata.uid}{"\\t"}{.spec.username}{"\\t"}{.status.state}{"\\t"}{.status.strategy}{"\\t"}'
          '{.status.principal}{"\\t"}{.status.issuedGroupsIncomplete}{"\\t"}{range .status.issuedGroups[*]}{@}{"\\n"}{end}')
    if r.returncode!=0:
        return None if "NotFound" in r.stderr else False
    uid,uname,state,strat,principal,cut,groups=(r.stdout.split("\t",6)+[""]*7)[:7]
    return uid,uname,state,strat,principal,[g for g in groups.split("\n") if g],cut not in ("","false")
def has_admin_group(groups):
    return bool(admin_groups & {norm(g) for g in groups})
def is_admin(ident,person,user):
    """True only on proof: authn wrote the platform-admin group onto this user's own Secret or Person."""
    return (bool(ident) and ident[2] in ("",user) and has_admin_group(ident[3])) or \
           (bool(person) and person[1]==user and has_admin_group(person[5]))
def says_how(strat):
    """The record says how the user signed in. authn writes "unknown" where it could not prove it."""
    return strat not in ("","unknown")
def identity_kind(m,user):
    """(kind, admin, person): kind = a strategy name for a machine, "" for no machine found, None = a record is unreadable.
    person = True only when a record proves a person who is not an administrator; nothing else may be torn down."""
    labels=m.get("labels") or {}
    trig=labels.get("generate.kyverno.io/trigger-uid","")
    if not user: return "",False,not trig and bool((m.get("annotations") or {}).get("trial.krateo.io/duration-hours"))
    # The annotation holds the exact username. The older label may hold a rewritten one (john.doe -> johndoe), which is
    # also the exact name of another user: with it only the uid is proof.
    exact=bool((m.get("annotations") or {}).get("krateo.io/tenant-username"))
    ident,person=read_identity(user),read_person(user)
    if ident is False or person is False: return None,False,False
    proven=False
    if ident:
        uid,strat,uname,groups=ident
        # a uid match is no proof against a Secret that names somebody else than the exact username
        own=(trig!="" and uid==trig and not (exact and uname not in ("",user))) or (uname==user and (exact or not trig))
        if own or (not trig and uname==""):   # the second: by its name only, enough to exempt, never to tear down
            if strat in nonperson: return strat,False,False
            if has_admin_group(groups): return "",True,False
        # authn writes the groups with every session: a Secret without them does not say that the person is no administrator.
        proven=own and says_how(strat) and bool(groups)
    if person:
        uid,uname,state,strat,principal,groups,cut=person
        if uname==user and ((trig!="" and uid==trig) or exact):
            if strat in nonperson: return strat,False,False
            if principal not in ("","human"): return principal,False,False
            if has_admin_group(groups): return "",True,False
            # authn keeps the groups only when it is told to, none for a blocked person, and at most 256: an empty or a full
            # list, or one that authn says it cut (issuedGroupsIncomplete), does not say that the person is no administrator.
            proven=proven or (state=="Active" and says_how(strat) and 0<len(groups)<256 and not cut)
    return "",False,proven
dry=os.environ["DRY"]=="1"; prefix=os.environ["TENANT_NS_PREFIX"]
lk,_,lv=os.environ["TENANT_LABEL"].partition("=")
onboarding,plans,ledger=data("cm-tenant-onboarding"),data("cm-tenant-plans"),data("cm-trial-ledger")
if os.environ.get("TRIAL_PREVIEW_HOURS") or os.environ.get("TRIAL_PREVIEW_PLAN"):
    onboarding=dict(onboarding)
    if os.environ.get("TRIAL_PREVIEW_HOURS"): onboarding["trial-duration-hours"]=os.environ["TRIAL_PREVIEW_HOURS"]
    if os.environ.get("TRIAL_PREVIEW_PLAN"): onboarding["default-llm-plan"]=os.environ["TRIAL_PREVIEW_PLAN"]
durations=data("cm-tenant-trial-durations")
import re
def override_hours(ns):
    """The admin's per-tenant trial length for ns, or "" (none, or invalid: logged and ignored, never fatal)."""
    v=durations.get(ns)
    if v is None: return ""
    v=str(v).strip()
    # plain decimal, > 0 and at most ten years: a typo must never mean "expire now" or crash the pass
    if re.fullmatch(r"[0-9]+(\.[0-9]+)?",v) and 0<float(v)<=87600: return v
    print("[reap] WARN tenant %s: ignoring an invalid tenant-trial-durations entry (want hours, > 0 and <= 87600)" % ns,file=sys.stderr)
    return ""
children={}; credit_rows=[]; torn=set(); kept=set()
def correct_ledger():
    """Platform admins are never trials: release an admin the ledger wrongly holds. Only an entry whose user's own
    record proves the admin group is removed; every other entry is left as it is."""
    users={}
    for n in load("ns").get("items",[]):
        nm=n["metadata"]
        if nm["name"] in ledger:
            u=(nm.get("annotations") or {}).get("krateo.io/tenant-username") or (nm.get("labels") or {}).get("krateo.io/tenant-user") or ""
            if u: users.setdefault(nm["name"],set()).add(u)
    for key in sorted(ledger):
        for u in sorted(users.get(key,set())|{key}):
            if not is_admin(read_identity(u),read_person(u),u): continue
            if dry: print("[reap] trial-ledger: an entry of a platform admin -- DRY_RUN (would remove)",file=sys.stderr)
            else:
                r=kubectl("patch","configmap","trial-ledger","-n",os.environ["CREDIT_NS"],"--type","merge","-p",json.dumps({"data":{key:None}}))
                if r.returncode!=0:
                    print("[reap] WARN trial-ledger: cannot remove an entry of a platform admin: %s" % r.stderr.strip(),file=sys.stderr); break
                print("[reap] trial-ledger: removed an entry of a platform admin",file=sys.stderr)
            ledger.pop(key,None); break
for i in load("ssk").get("items",[]):
    m=i["metadata"]; spec=i.get("spec") or {}
    cluster=(spec.get("instanceName") or m["name"]).lower()[:40].rstrip("-")
    children.setdefault(m["namespace"],[]).append("%s:%s" % (m["name"],cluster))
def emit(ns,why,person):
    """Tear ns down, or say so in practice mode. False = its identity is not proven: reported, never torn down."""
    kids=children.get(ns,[])
    if not person:
        print("[reap] WARN ns/%s: %s, but nothing proves that its user is a person and not a platform admin or a machine -- NOT torn down, "
              "an administrator decides" % (ns,why),file=sys.stderr)
        kept.add(ns)
        return False
    # Only a tenant that really goes is left out of the credit pass. While tearing down is off the expired trial is still a live customer: its
    # spend is read and its state kept, so it is neither forgotten nor left unblocked.
    if not dry: torn.add(ns)
    print("[reap] ns/%s: %s, %d child(ren) -> %s" % (ns,why,len(kids),"DRY_RUN (would tear down)" if dry else "TEARDOWN"),file=sys.stderr)
    if not dry: print("TEARDOWN %s %s" % (ns," ".join(kids) or "-"))
    return True
correct_ledger()
for n in load("ns").get("items",[]):
    m=n["metadata"]; ns=m["name"]; ann=m.get("annotations") or {}
    if not ((m.get("labels") or {}).get(lk)==lv or ns.startswith(prefix)):
        if ann.get("trial.krateo.io/duration-hours"):
            print("[reap] ns/%s: annotated as a trial but not a tenant namespace -- REFUSED" % ns,file=sys.stderr)
        continue
    # The ledger is keyed by the tenant's USER (what tenant-trial-relogin looks up), read from
    # the namespace like trial-teardown.sh does; older entries are keyed by the namespace name.
    user=ann.get("krateo.io/tenant-username") or (m.get("labels") or {}).get("krateo.io/tenant-user") or ""
    lkey=user if user in ledger else ns
    kind,admin,person=identity_kind(m,user)
    if kind is None:
        print("[reap] ns/%s: cannot read %s-clientconfig or the Person object to tell a person from a machine -- skipped this pass" % (ns,user),file=sys.stderr); continue
    if admin:
        print("[reap] ns/%s: a platform admin -- exempt: never a trial, never metered, never ledgered" % ns,file=sys.stderr); continue
    if kind:
        print("[reap] ns/%s: identity %s is a %s, not a person -- never a trial%s" % (ns,user,kind,
              " (its trial-ledger entry %s is ignored; remove it)" % lkey if lkey in ledger else ""),file=sys.stderr); continue
    if m.get("deletionTimestamp"):
        if lkey in ledger or ann.get("trial.krateo.io/duration-hours"):
            print("[reap] ns/%s: teardown in progress" % ns,file=sys.stderr)
        continue
    # A namespace that stays although it is over (its identity is not proven) goes on to the credit pass like any other live one.
    held=lkey in ledger and not emit(ns,"in trial-ledger as %s (expired %s)" % (lkey,ledger[lkey]),person)
    if lkey in ledger and not held: continue
    plan=ann.get("llm.krateo.io/plan") or plans.get(ns) or onboarding.get("default-llm-plan") or "trial"
    # The ledger attributes LLM cost to the OWNER: the namespace label krateo.io/tenant-user, the same one
    # the selfservice chart renders as `owner` on the gateway key. No label, no owner, no metering.
    owner=(m.get("labels") or {}).get("krateo.io/tenant-user","")
    if owner:
        crow={"namespace":ns,"plan":plan,"created":m["creationTimestamp"],"owner":owner}
        if m.get("uid"): crow["namespaceUID"]=m["uid"]
        credit_rows.append(crow)
    else: print("[reap] ns/%s: no krateo.io/tenant-user label -- its LLM credit is not metered" % ns,file=sys.stderr)
    dur=ann.get("trial.krateo.io/duration-hours") or ((override_hours(ns) or onboarding.get("trial-duration-hours")) if plan=="trial" else "")
    if not dur or held: continue
    try: hours=float(dur)
    except ValueError:
        print("[reap] ns/%s: invalid duration-hours %r -- skip" % (ns,dur),file=sys.stderr); continue
    exp=datetime.datetime.fromisoformat(m["creationTimestamp"].replace("Z","+00:00"))+datetime.timedelta(hours=hours)
    if now < exp:
        print("[reap] ns/%s: plan %s, %d child(ren), expires %s (%.2fh left)" % (ns,plan,len(children.get(ns,[])),exp.isoformat(),(exp-now).total_seconds()/3600),file=sys.stderr)
    else:
        emit(ns,"EXPIRED %.2fh ago" % ((now-exp).total_seconds()/3600),person)
print("[reap] pass: %d expired tenant namespace(s) kept because nothing proves a person who is no platform admin" % len(kept),file=sys.stderr)
if os.environ.get("CREDITS")=="1":
    rows=[r for r in credit_rows if r["namespace"] not in torn]
    allow=data("cm-tenant-credit-allowances") if os.path.exists(f"{tmp}/cm-tenant-credit-allowances.json") else {}
    json.dump({"namespaces":[n["metadata"]["name"] for n in load("ns").get("items",[])],"rows":rows,"allowances":allow},open(f"{tmp}/credit-in.json","w"))
PY
      [ "$verb" = "TEARDOWN" ] || continue
      [ "$pairs" = "-" ] && pairs=""
      HOSTNS="$ns" CHILDREN="$pairs" bash "$TD" \
        || echo "[reap] teardown of ns/${ns} FAILED; retrying next pass" >&2
    done
  if [ "$CREDITS" = 1 ]; then
    python3 "$CP" reconcile "$TMP" || echo "[reap] credit pass FAILED; retrying next pass" >&2
  fi
}

echo "[reap] start: interval=${INTERVAL}s dry_teardown=${DRY} dry_credits=${DRY_CREDITS} tenant=${TENANT_LABEL}|${TENANT_NS_PREFIX}* config=${CREDIT_NS}" >&2
if [ "${ONESHOT:-0}" = "1" ]; then reconcile; else
  # reaper_spend_read_errors_total{code} on :${METRICS_PORT:-9102}/metrics
  if [ "$CREDITS" = 1 ]; then python3 "$CP" metrics & fi
  while true; do reconcile; sleep "$INTERVAL"; done
fi
