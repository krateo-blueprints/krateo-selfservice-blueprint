#!/usr/bin/env bash
# Controls for the typed-values guard's CLI cases (tests/kyverno/values-cases.json and credential-cases.json): each mutant of the RENDERED
# policy is one deliberate defect, and the cases must fail on it. A mutant that survives means no case watches that line. Run with the
# kyverno CLI on PATH, from anywhere. A mutation that changes nothing, or that matches twice, is itself a failure (the text drifted from the
# policy). Mutations are literal replacements (hack/mutate.py), not regular expressions.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$here" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
helm template blueprint-sandbox "$work/chart" --show-only templates/values-guard.yaml --set valuesGuard.enabled=true \
  --set valuesGuard.stepUpGroup=krateo:loa:2 > "$work/values-guard.yaml"
run() { # <dir> -> exit status of the cases against the policy in <dir>
  local d="$1"; mkdir -p "$d/cases" "$d/cred"
  python3 "$here/hack/kyverno_cases.py" "$here/tests/kyverno/values-cases.json" "$d" "$d/cases" > "$d/out.txt" 2>&1 || return 1
  python3 "$here/hack/kyverno_cases.py" "$here/tests/kyverno/credential-cases.json" "$d" "$d/cred" >> "$d/out.txt" 2>&1 || return 1
}
run "$work" || { echo "FAIL: the cases do not pass on the unmutated policy"; cat "$work/out.txt"; exit 1; }
n=0; bad=0
mutant() { # <name> <old> <new>: every occurrence of the literal <old> becomes <new>
  local name="$1" d="$work/m$n"; n=$((n+1)); mkdir -p "$d"
  if ! python3 "$here/hack/mutate.py" "$work/values-guard.yaml" "$d/values-guard.yaml" "$2" "$3"; then echo "FAIL  $name: the mutation does not apply"; bad=$((bad+1)); return; fi
  if run "$d"; then echo "FAIL  $name: SURVIVED (every case still passes)"; bad=$((bad+1)); else echo "ok    $name: killed"; fi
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
mutant "create-name never refused"     'variables.isCreate && variables.isApprover && ' ''
mutant "record prefix refused too"     ' && !object.metadata.name.startsWith("blueprint-record-")' ''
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
echo "$n mutants, $bad survived"
[ "$bad" = 0 ]
