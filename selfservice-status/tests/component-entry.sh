#!/usr/bin/env bash
# The component entry the platform installer registers SelfserviceKrateo with (apiRef, upgradePolicy and the fifteen statusDataTemplate
# entries) is ONE file: selfservice-status/component-entry/selfservice-krateo.component-entry.yaml. It is attached to every release
# as the asset selfservice-krateo.component-entry.yaml (release.yaml, job release-assets). This script is its test:
#
#   a. every one of the fifteen expressions equals its tests/*-expression.jq file, ignoring white space and the outer ${ }; there are exactly
#      fifteen entries, each forPath maps to one file, and no file is left over;
#   b. the five portal-route expressions (url, plan, expiresAt, assistant, assistantReason) are run with jq against the portal route the
#      chart really renders (the matchSnapshot entries of the chart/tests suites that fake the cluster: assistant on, off for each of the
#      three reasons, a trial with its expiry date), and against NO route, which gives empty strings, not an error; the five
#      stage-fed expressions are covered by filters.sh;
#   c. every entry has a scalar `type` or an object `schema`, and every stage an expression reads (.api.<stage>) exists in the RESTAction
#      selfservice-status renders (with childAccess.enabled), and apiRef names that RESTAction;
#   d. the docs pages carry no second copy of the entry (they point to the file), and release.yaml attaches the file by that name.
#
# Planted controls: the same checks run on copies that are broken on purpose (an annotation renamed, a schema removed, a stage renamed,
# an entry dropped, a docs copy, a file not attached); each MUST fail, so the checks can fail.
# Needs helm, jq, yq (mikefarah v4), python3 with PyYAML. No cluster. Run from anywhere.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
entry_rel=selfservice-status/component-entry/selfservice-krateo.component-entry.yaml
entry="$repo/$entry_rel"

cp -R "$repo/selfservice-status" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"; rm -f "$work/chart/Chart.yaml.bak"
helm template selfservice-status "$work/chart" --namespace krateo-system --set childAccess.enabled=true > "$work/rendered.yaml"
stages=$(yq '.spec.api[].name' "$work/rendered.yaml" | sort | tr '\n' ' ')
ra_name=$(yq '.metadata.name' "$work/rendered.yaml"); ra_ns=$(yq '.metadata.namespace' "$work/rendered.yaml")
[ -n "$stages" ] || { echo "FAIL: the RESTAction rendered no stage"; exit 1; }

want_paths="assistant assistantReason childAccess childPlatform console expiresAt gitLogin health ownerMembership plan runningImages runningImagesByComposition tenantIsolation tenantSeparation url"
jq_for() { # forPath -> the file that holds its expression
  case "$1" in
    url) echo url-expression.jq;; plan) echo plan-expression.jq;; expiresAt) echo expires-at-expression.jq;;
    assistant) echo assistant-expression.jq;; assistantReason) echo assistant-reason-expression.jq;;
    gitLogin) echo git-login-expression.jq;;
    health) echo health-expression.jq;; runningImages) echo fleet-images-expression.jq;;
    runningImagesByComposition) echo fleet-bycomposition-expression.jq;; childPlatform) echo fleet-platform-expression.jq;;
    childAccess) echo child-access-expression.jq;; console) echo console-expression.jq;; ownerMembership) echo owner-membership-expression.jq;; tenantIsolation) echo tenant-isolation-expression.jq;; tenantSeparation) echo tenant-separation-expression.jq;; *) echo "";;
  esac
}
# Same text, ignoring white space: runs of white space are one space, none next to a bracket; the outer ${ } is dropped.
norm() {
  tr '\n' ' ' | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//; s/^\$\{ ?//; s/ ?\}$//; s/\( /(/g; s/ \)/)/g; s/\{ /{/g; s/ \}/}/g; s/\[ /[/g; s/ \]/]/g; s/^ //; s/ $//'
}

# The portal item a route renders to, from a chart snapshot: <snap file> <test name> -> {metadata:{annotations}, spec:{hostnames}}.
route_item() {
  python3 -I -c '
import json, sys, yaml
snap = yaml.safe_load(open(sys.argv[1]))[sys.argv[2]]
print(json.dumps({"metadata": {"annotations": yaml.safe_load(snap[1])}, "spec": {"hostnames": yaml.safe_load(snap[2])}}))' "$1" "$2"
}
snapdir="$repo/chart/tests/__snapshot__"
declare_cases() { # name|snapshot|test|url|plan|expiresAt|assistant|assistantReason
  cat <<'EOF'
assistant on|agents_tenants_status_on_test.yaml.snap|the portal route says On|https://acme.cmp.example.test|trial||On|
off for the platform|agents_tenants_status_platform_off_test.yaml.snap|the portal route says Off and why|https://acme.cmp.example.test|trial||Off|switched off for the platform (agents-enabled)
off, not on the list|agents_tenants_status_unlisted_test.yaml.snap|the portal route says Off and why|https://acme.cmp.example.test|trial||Off|this tenant isn't on the platform's list (agents-tenants)
off in the tenant's own settings|agents_tenants_status_own_off_test.yaml.snap|the portal route says Off and why|https://acme.cmp.example.test|trial||Off|switched off in the tenant's own settings
trial with an expiry date|portal_route_status_test.yaml.snap|publishes the plan and the deadline the trial-reaper enforces|https://acme.cmp.example.test|trial|2026-11-03T00:00:00Z|Off|switched off in the tenant's own settings
EOF
}

fails=0
bad() { echo "FAIL $*"; fails=$((fails+1)); }
ok()  { [ "${QUIET:-}" = 1 ] || echo "ok   $*"; }

verify() { # <entry file> <tests dir> <docs dir> <release.yaml>; counts failures in $fails
  local e="$1" td="$2" dd="$3" rel="$4" p f got want n

  # (a) fifteen entries, each equal to its .jq file
  n=$(yq '.statusDataTemplate | length' "$e")
  [ "$n" = 15 ] && ok "a: fifteen statusDataTemplate entries" || bad "a: $n statusDataTemplate entries, want 15"
  got=$(yq '.statusDataTemplate[].forPath' "$e" | sort | tr '\n' ' ')
  [ "$got" = "$(echo $want_paths | tr ' ' '\n' | sort | tr '\n' ' ')" ] && ok "a: the forPaths are the expected fifteen" || bad "a: forPaths are '$got', want '$want_paths'"
  for p in $want_paths; do
    f=$(jq_for "$p")
    if [ ! -f "$td/$f" ]; then bad "a: $f (for $p) does not exist"; continue; fi
    got=$(P=$p yq '.statusDataTemplate[] | select(.forPath == strenv(P)) | .expression' "$e" | norm)
    want=$(norm < "$td/$f")
    if [ -z "$got" ]; then bad "a: no expression for $p"
    elif [ "$got" = "$want" ]; then ok "a: $p equals $f"
    else bad "a: $p differs from $f"; echo "       entry: $got"; echo "       file:  $want"; fi
  done

  # (b) the portal-route expressions against what the chart renders, and against no route
  local line name snap test url plan exp asst why item out p2
  while IFS='|' read -r name snap test url plan exp asst why; do
    item=$(route_item "$snapdir/$snap" "$test") || { bad "b: cannot read the route of '$name' from $snap"; continue; }
    for p in url plan expiresAt assistant assistantReason; do
      case $p in url) want=$url;; plan) want=$plan;; expiresAt) want=$exp;; assistant) want=$asst;; assistantReason) want=$why;; esac
      # the entry's own expression is what runs (a makes it equal to the .jq file)
      local ex; ex=$(P=$p yq '.statusDataTemplate[] | select(.forPath == strenv(P)) | .expression' "$e" | norm)
      out=$(jq -nc --argjson i "$item" '{api:{portal:{items:[$i]}}}' | jq -r "$ex" 2>&1) || out="jq error: $out"
      [ "$out" = "$want" ] && ok "b: $name: $p = '$want'" || bad "b: $name: $p is '$out', want '$want'"
    done
  done < <(declare_cases)
  # gitLogin: the annotation the chart writes on that route, read back (its four texts: chart/tests/child_git_login_status_test.yaml)
  local key gl; key=$(sed -n 's/^ *\(krateo.io\/git-login\): .*/\1/p' "$repo/chart/templates/ingress.yaml")
  gl=$(yq '.statusDataTemplate[] | select(.forPath == "gitLogin") | .expression' "$e" | norm)
  out=$(jq -nc --arg k "$key" '{api:{portal:{items:[{metadata:{annotations:{($k):"handed over"}}}]}}}' | jq -r "$gl" 2>&1) || out="jq error: $out"
  [ -n "$key" ] && [ "$out" = "handed over" ] && ok "b: gitLogin reads the annotation the chart writes" || bad "b: gitLogin is '$out', want 'handed over' (annotation '$key')"
  for p in url plan expiresAt assistant assistantReason gitLogin; do
    local ex; ex=$(P=$p yq '.statusDataTemplate[] | select(.forPath == strenv(P)) | .expression' "$e" | norm)
    for none in '{"api":{"portal":{"items":[]}}}' '{"api":{"portal":{}}}' '{"api":{}}'; do
      out=$(echo "$none" | jq -r "$ex" 2>&1) || out="jq error: $out"
      [ "$out" = "" ] && ok "b: no route ($none): $p is empty, no error" || bad "b: no route ($none): $p gives '$out', want empty"
    done
  done

  # (c) type or schema, the stages read exist, apiRef
  for p in $want_paths; do
    got=$(P=$p yq '.statusDataTemplate[] | select(.forPath == strenv(P)) | ((.type // "") + "|" + (has("schema") | tostring))' "$e")
    case "$got" in
      "string|false") ok "c: $p is a scalar of type string";;
      "|true") ok "c: $p declares a schema";;
      *) bad "c: $p has neither type string nor a schema ('$got')";;
    esac
  done
  local read_stages s
  read_stages=$(yq '.statusDataTemplate[].expression' "$e" | grep -oE '\.api\.[A-Za-z]+' | sed 's/^\.api\.//' | sort -u)
  for s in $read_stages; do
    case " $stages" in *" $s "*) ok "c: stage $s exists in the RESTAction";; *) bad "c: an expression reads .api.$s, the RESTAction has no such stage (has: $stages)";; esac
  done
  [ -n "$read_stages" ] || bad "c: no stage read found: the extraction is broken"
  [ "$(yq '.apiRef.name' "$e")" = "$ra_name" ] && [ "$(yq '.apiRef.namespace' "$e")" = "$ra_ns" ] \
    && ok "c: apiRef names the RESTAction $ra_ns/$ra_name" || bad "c: apiRef does not name the RESTAction $ra_ns/$ra_name"
  [ "$(yq '.upgradePolicy' "$e")" = Manual ] && ok "c: upgradePolicy is Manual" || bad "c: upgradePolicy is not Manual"

  # (d) the docs carry no second copy; they name the file. The release attaches it.
  for f in child-readiness child-composition-status child-access; do
    if grep -qE 'forPath:|statusDataTemplate:' "$dd/$f.md"; then bad "d: docs/$f.md carries a copy of the entry (forPath: / statusDataTemplate:); it must point to the file"
    else ok "d: docs/$f.md carries no copy of the entry"; fi
    if grep -qF "$entry_rel" "$dd/$f.md"; then ok "d: docs/$f.md points to the file"; else bad "d: docs/$f.md does not name $entry_rel"; fi
  done
  if grep -qF "selfservice-krateo.component-entry.yaml" "$rel" && grep -qF "$entry_rel" "$rel"; then ok "d: release.yaml attaches the file by its name"
  else bad "d: release.yaml does not attach $entry_rel as selfservice-krateo.component-entry.yaml"; fi
}

# 1. the real files must pass
verify "$entry" "$here" "$repo/docs" "$repo/.github/workflows/release.yaml"
real_fails=$fails
echo "-- $real_fails failure(s) on the real files"

# 2. planted controls: each broken copy MUST fail
planted() { # <description> <function that breaks the copy in $work/p>
  local desc="$1" before after; shift
  rm -rf "$work/p"; mkdir -p "$work/p/tests" "$work/p/docs"
  cp "$entry" "$work/p/entry.yaml"; cp "$here"/*.jq "$work/p/tests/"; cp "$repo"/docs/child-*.md "$work/p/docs/"; cp "$repo/.github/workflows/release.yaml" "$work/p/release.yaml"
  "$@"
  before=$fails; QUIET=1 verify "$work/p/entry.yaml" "$work/p/tests" "$work/p/docs" "$work/p/release.yaml" >"$work/p/out" 2>&1 || true
  after=$fails; fails=$before
  if [ "$after" -gt "$before" ]; then echo "ok   planted: $desc is refused"; else echo "FAIL planted: $desc was NOT refused"; fails=$((fails+1)); fi
}
sub() { sed -i.b "$1" "$2"; rm -f "$2.b"; }
c_annotation() { sub 's#krateo.io/plan#krateo.io/plan-x#' "$work/p/entry.yaml"; }
c_assistant()  { sub 's#krateo.io/assistant-reason#krateo.io/assistant-why#' "$work/p/entry.yaml"; }
c_gitlogin()   { sub 's#krateo.io/git-login#krateo.io/git-log-in#' "$work/p/entry.yaml"; }
c_schema()     { yq -i 'del(.statusDataTemplate[] | select(.forPath == "health") | .schema)' "$work/p/entry.yaml"; }
c_childaccess_schema() { yq -i 'del(.statusDataTemplate[] | select(.forPath == "childAccess") | .schema)' "$work/p/entry.yaml"; }
c_stage()      { sub 's#\.api\.childFleet#.api.childFleets#g' "$work/p/entry.yaml"; }
c_drop()       { yq -i 'del(.statusDataTemplate[] | select(.forPath == "expiresAt"))' "$work/p/entry.yaml"; }
c_jqfile()     { echo '"x"' > "$work/p/tests/url-expression.jq"; }
c_apiref()     { yq -i '.apiRef.name = "other-status"' "$work/p/entry.yaml"; }
c_docs()       { printf '\nstatusDataTemplate:\n  - forPath: health\n' >> "$work/p/docs/child-readiness.md"; }
c_nopointer()  { sub "s#$entry_rel#the-file#g" "$work/p/docs/child-access.md"; }
c_release()    { sub 's#selfservice-krateo.component-entry.yaml#other.yaml#g' "$work/p/release.yaml"; }
c_trial()      { sub 's#krateo.io/trial-expires-at#krateo.io/trial-ends-at#' "$work/p/entry.yaml"; }
planted "a renamed plan annotation" c_annotation
planted "a renamed assistant-reason annotation" c_assistant
planted "a renamed trial-expiry annotation" c_trial
planted "a renamed git-login annotation" c_gitlogin
planted "a missing schema on health" c_schema
planted "a missing schema on childAccess" c_childaccess_schema
planted "a stage the RESTAction does not have" c_stage
planted "an entry dropped" c_drop
planted "a .jq file that differs" c_jqfile
planted "an apiRef naming another RESTAction" c_apiref
planted "a docs page that carries a copy of the entry" c_docs
planted "a docs page that does not point to the file" c_nopointer
planted "a release that does not attach the file" c_release

[ "$fails" -eq 0 ] && echo "all checks passed" || echo "$fails check(s) failed"
exit $([ "$fails" -eq 0 ] && echo 0 || echo 1)
