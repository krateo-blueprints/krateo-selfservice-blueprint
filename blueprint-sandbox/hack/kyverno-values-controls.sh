#!/usr/bin/env bash
# Controls for the typed-values guard's CLI cases (tests/kyverno/values-cases.json and credential-cases.json): each mutant of the RENDERED
# policy is one deliberate defect, and the cases must fail on it. A mutant that survives means no case watches that line. Run with the
# kyverno CLI on PATH, from anywhere. A mutation that changes nothing, or that matches twice, is itself a failure (the text drifted from the
# policy). The exit status of the cases is 0 (all pass), 1 (a case fails: the mutant is killed) or 3 (a kyverno call did not answer within its
# limit: no verdict, so the mutant is NOT counted as killed and the run fails). Shards: SHARD=<i>/<n> (default 0/1, all) runs the mutants whose position in this file is congruent to i modulo n; SHARD_JOB_INDEX
# (set by the workflow) must equal i; LIST=1 prints every mutant. Every mutant and the whole shard print how long they took. Mutations are literal replacements (hack/mutate.py), not regular expressions.
set -euo pipefail
shard="${SHARD:-0/1}"; shard_i="${shard%/*}"; shard_n="${shard#*/}"
case "$shard_i$shard_n" in ''|*[!0-9]*) echo "FAIL: SHARD must be <i>/<n>, got '$shard'"; exit 1;; esac
[ "$shard_n" -ge 1 ] && [ "$shard_i" -lt "$shard_n" ] || { echo "FAIL: SHARD $shard is out of range"; exit 1; }
[ -z "${SHARD_JOB_INDEX:-}" ] || [ "$SHARD_JOB_INDEX" = "$shard_i" ] || { echo "FAIL: this is job $SHARD_JOB_INDEX of the matrix but SHARD names shard $shard_i"; exit 1; }
if [ "${LIST:-}" = 1 ]; then grep -E '^mutant "' "$0" | awk -F'"' '{printf "%d %s\n", NR-1, $2}'; exit 0; fi
t0=$SECONDS
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$here" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
helm template blueprint-sandbox "$work/chart" --show-only templates/values-guard.yaml --set valuesGuard.enabled=true \
  --set valuesGuard.stepUpGroup=krateo:loa:2 > "$work/values-guard.yaml"
run() { # <dir> -> exit status of the cases against the policy in <dir>
  local d="$1"; mkdir -p "$d/cases" "$d/cred"
  python3 "$here/hack/kyverno_cases.py" "$here/tests/kyverno/values-cases.json" "$d" "$d/cases" > "$d/out.txt" 2>&1 || return $?
  python3 "$here/hack/kyverno_cases.py" "$here/tests/kyverno/credential-cases.json" "$d" "$d/cred" >> "$d/out.txt" 2>&1 || return $?
}
run "$work" || { echo "FAIL: the cases do not pass on the unmutated policy"; cat "$work/out.txt"; exit 1; }
echo "baseline: $((SECONDS - t0)) s"
n=0; bad=0; ran=0
mutant() { # <name> <old> <new>: every occurrence of the literal <old> becomes <new>
  local name="$1" k="$n" d="$work/m$n" t1=$SECONDS; n=$((n+1))
  [ $((k % shard_n)) = "$shard_i" ] || return 0
  ran=$((ran+1)); mkdir -p "$d"
  if ! python3 "$here/hack/mutate.py" "$work/values-guard.yaml" "$d/values-guard.yaml" "$2" "$3"; then echo "FAIL  $name: the mutation does not apply"; bad=$((bad+1)); return; fi
  rc=0; run "$d" || rc=$?
  if [ "$rc" = 0 ]; then echo "FAIL  $name: SURVIVED (every case still passes) ($((SECONDS - t1)) s)"; bad=$((bad+1))
  elif [ "$rc" = 3 ]; then echo "FAIL  $name: no answer within the limit, not counted ($((SECONDS - t1)) s)"; bad=$((bad+1))
  else echo "ok    $name: killed ($((SECONDS - t1)) s)"; fi
}
mutant "a delegated credential may write the values" ' && !("krateo:principal:delegated" in variables.groups)' ''
mutant "an item may start with & * ! ?"       '[^\s\[{,&*!?"'"'"'#][^\s\[{,]*' '[^\s\[{,"'"'"'#][^\s\[{,]*'
mutant "double quotes are not recognised"  '"(?:[^"\\]|\\.)*"|' ''
mutant "an escaped quote ends the string"  '"(?:[^"\\]|\\.)*"' '"(?:[^"])*"'
mutant "a lone quote is a separator"       '|[\[{,])' '|[\[{,"'"'"'])'
mutant "a string may start inside a word"  '[^\s\[{,]*|' '[^\s\[{,"'"'"']*|'
mutant "limit 4800 -> 4801"            'size(bytes(variables.doc)) > 4800' 'size(bytes(variables.doc)) > 4801'
mutant "limit 4800 -> 4799"            'size(bytes(variables.doc)) > 4800' 'size(bytes(variables.doc)) > 4799'
mutant "bytes counted as characters"   'size(bytes(variables.doc)) > 4800' 'size(variables.doc) > 4800'
mutant "depth never refused"           'variables.lv17.exists(e, type(e.v) == map || type(e.v) == list)' 'false'
mutant "step-up never asked"           '!variables.hasStepUp' 'false'
mutant "not-approver never asked"      ': !variables.isApprover' ': false'
mutant "no-record never asked"         ': variables.record == null' ': false'
mutant "shape never asked"             ': !variables.shapeOk' ': false'
mutant "stamps never checked"          ': !variables.stampsOk' ': false'
mutant "create-name never refused"     'variables.isCreate && variables.isApprover' 'false'
mutant "50-char cap -> 51"             'size(variables.bp) <= 50' 'size(variables.bp) <= 51'
mutant "not-a-map accepted"            ': variables.notAMap' ': false'
# The credential rule: one planted defect per decision of the rule.
mutant "credential: PEM never refused"        "e.v.matches('-----BEGIN ') ||" 'false ||'
mutant "credential: Bearer needs 80 chars"    'S{8,}' 'S{80,}'
mutant "credential: JWT never refused"        "e.v.matches('eyJ[A-Za-z0-9_-]{10,}" "e.v.matches('zzz[A-Za-z0-9_-]{10,}"
mutant "credential: userinfo never refused"   "|| e.v.matches('://[^/\\\\s:@]*:[^/\\\\s@]+@')" ''
mutant "credential: userinfo needs a user"    "'://[^/\\\\s:@]*:" "'://[^/\\\\s:@]+:"
mutant "credential: inert braces refused"     " || e.v.matches('(?s)^\\\\{\\\\{.*\\\\}\\\\}\$')" ''
mutant "credential: inert dollar refused"     " || e.v.matches('^\\\\\$\\\\{[^}]*\\\\}\$')" ''
mutant "credential: passwords allowed"        '(?i:password|passwd|passphrase|pwd)' '(?i:passw0rd)'
mutant "credential: pwd is not a password"    'passphrase|pwd)' 'passphrase)'
mutant "credential: pass whole word allowed"  '|(^|[-_.])(?i:pass)$' ''
mutant "credential: camel Pass allowed"       '|[a-z0-9]Pass$' ''
mutant "credential: bypass is a password"     '(^|[-_.])(?i:pass)$' '(?i:pass)$'
mutant "credential: password= never refused"  " || e.v.matches('(?i)(password|pwd)\\\\s*=\\\\s*[^\\\\s;]')" ''
mutant "credential: ASIA never refused"       " || e.v.matches('(^|[^A-Z0-9])ASIA[0-9A-Z]{16}')" ''
mutant "credential: AIza never refused"       " || e.v.matches('AIza[0-9A-Za-z_-]{35}')" ''
mutant "credential: sk- never refused"        " || e.v.matches('(^|[^A-Za-z0-9])sk-[A-Za-z0-9_-]{20,}')" ''
mutant "credential: sk- inside a word"        "'(^|[^A-Za-z0-9])sk-" "'sk-"
mutant "credential: npm_ never refused"       " || e.v.matches('(^|[^A-Za-z0-9])npm_[A-Za-z0-9]{20,}')" ''
mutant "credential: xox never refused"        " || e.v.matches('(^|[^A-Za-z0-9])xox[abprs]-[A-Za-z0-9-]{10,}')" ''
mutant "credential: Basic never refused"      " || e.v.matches('^Basic\\\\s+\\\\S{8,}')" ''
mutant "credential: Slack webhook allowed"    " || e.v.matches('hooks\\\\.slack\\\\.com/services/\\\\S+')" ''
mutant "credential: weak words never asked"   '(secret|token|credential)' '(sekret)'
mutant "credential: a reference key with a secret value passes"  "algorithm)\$') ? (((" "algorithm)\$') ? false && ((("
mutant "credential: no absolute path is allowed"      '^/[A-Za-z0-9._/-]+$' '^/zzz$'
mutant "credential: any key may hold a path"          "(?i)(file|path)\$')" "(?i)(.*)\$')"
mutant "credential: a relative path is allowed"       '^/[A-Za-z0-9._/-]+$' '^[A-Za-z0-9._/-]+$'
mutant "credential: references refused"       '(name|names|ref|refs|key|keys|' '(zzname|zznames|zzref|zzrefs|zzkey|zzkeys|'
mutant "credential: parent key ignored"      'e.pk != "" ? e.pk : e.k' 'e.k'
mutant "credential: apiKey needs no name"     '(api[-_]?key|private[-_]?key|access[-_]?key)$' '(zzz)$'
mutant "credential: hex run is a name"        "!e.v.matches('^[a-f0-9]{16,}\$') && " ''
mutant "credential: long run is a name"       "&& !(size(e.v) >= 32 && !e.v.contains('-') && !e.v.contains('.'))" ''
declared="$(grep -cE '^mutant "' "$0")"
echo "shard $shard_i/$shard_n: $ran of $n mutants run, $bad survived, $((SECONDS - t0)) s in all"
[ "$n" = "$declared" ] || { echo "FAIL: $n mutants were reached but the file declares $declared"; exit 1; }
[ "$bad" = 0 ]
