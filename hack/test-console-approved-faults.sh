#!/usr/bin/env bash
# The planted faults of the OpenStack console's level from an approved blueprint version (selfservice-krateo.consoleLevel in chart/templates/_helpers.tpl): each changes
# the chart in one place, and exactly the named rows of chart/tests/openstack_console_approved_test.yaml must fail. A row that no fault turns red makes the script fail
# too. Needs helm with the unittest plugin, python3 and PyYAML; works on a copy. Run in CI or on a test machine.
set -uo pipefail
export LC_ALL=C
here="$(cd "$(dirname "$0")/.." && pwd)"; work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
mkdir "$work/r"; cp -R "$here/chart" "$here/child-platform-profile" "$here/hack" "$work/r/"; cd "$work/r" || exit 1
suite=tests/openstack_console_approved_test.yaml; H=chart/templates/_helpers.tpl; S=chart/templates/parent-sso.yaml; fail=0
cp "$H" "$work/H"; cp "$S" "$work/S"
rows() { # <failed|all>: the first word of each such row, sorted
  python3 -I - "$work/o.xml" "$1" <<'P'
import sys, xml.etree.ElementTree as E
n = sorted({c.get("name").split(":")[0] for c in E.parse(sys.argv[1]).iter("testcase") if sys.argv[2] == "all" or c.find("failure") is not None or c.find("error") is not None})
print(" ".join(n))
P
}
tests() { rm -f "$work/o.xml"; bash hack/unittest-chart.sh -f "$suite" --output-type JUnit --output-file "$work/o.xml" > "$work/out.txt" 2>&1; }
tests || { tail -60 "$work/out.txt"; echo "FAIL the suite is not green without a fault"; exit 1; }
all="$(rows all)"; [ -n "$all" ] || { echo "FAIL no row was read"; exit 1; }
: > "$work/killed"
plant() { # <file> <rows that must fail, sorted> <what is changed> <old text> <new text>
  cp "$work/H" "$H"; cp "$work/S" "$S"
  python3 -I - "$1" "$4" "$5" <<'P' || { echo "FAIL planted: $3: the change did not apply"; fail=1; return; }
import sys
p, a, b = sys.argv[1:]; t = open(p).read()
sys.exit(1) if t.count(a) != 1 else open(p, "w").write(t.replace(a, b))
P
  tests; got="$(rows failed)" || got="no result"
  if [ "$got" = "$2" ]; then echo "PASS planted: $3: exactly '$2'"; echo "$2" | tr ' ' '\n' >> "$work/killed"
  else echo "FAIL planted: $3: red are '$got', expected '$2'"; tail -5 "$work/out.txt"; fail=1; fi
}
plant $H "platform-wins withdrawn-platform-asks" "an approval goes before the platform key" '{{- if not $acr -}}
{{-   $live := dict -}}' '{{- if true -}}
{{-   $live := dict -}}'
plant $H "console-check-not-applied not-applied not-decided older-writer way-back-without-key" "the switch is not read" 'index $entry "applies" | default "" | toString' '"yes"'
plant $H "way-back-without-key" "switched off counts as unknown" 'if eq $applies "no" -}}' 'if false -}}'
plant $H "not-decided older-writer" "a key that does not say so applies" 'and (eq $applies "yes") $ours (ne $mark "none")' 'and $ours (ne $mark "none")'
plant $H "other-console" "a mark for any console counts" '$ours := eq (index $entry "clientId" | default "" | toString) "keystone"' '$ours := true'
plant $H "foreign-record" "any record's key counts" 'index (.data | default dict) "openstack" |' 'index (.data | default dict) (keys (.data | default dict) | first | default "openstack") |'
plant $H "broken-text in-force-step-up-off in-force-too-old levels-gone mark-vanished none-without-version not-decided older-writer rule-gone withdrawn-first-pass withdrawn-second-pass" "the client does not remember where its level came from" '"krateo.io/console-level-from" "" $live | toString) "approval"' '"krateo.io/console-level-from" "" $live | toString) "x"'
plant $H "federation-too-old foreign-record levels-gone-platform-off no-rule not-a-level older-than-binding older-than-policy openstack-too-old other-console rule-ignoring rule-leaving rule-missing rule-narrowed rule-not-denying rule-other-policy rule-unbound step-up-off withdrawn-never-applied" "every level stays while nothing is known" 'if $was -}}{{- $kept' 'if true -}}{{- $kept'
plant $H "levels-gone-platform-off withdrawn-first-pass" "binding and minimum go in one pass" 'if and $lb $liveMin -}}' 'if false -}}'
plant $H "withdrawn-first-pass withdrawn-second-pass" "a withdrawn level stays" 'if $was -}}{{- $out' 'if false -}}{{- $out'
plant $H "withdrawn-never-applied" "a withdrawal takes away what no approval set" 'if $was -}}{{- $out' 'if true -}}{{- $out'
plant $H "federation-too-old openstack-too-old step-up-off" "a level that cannot be applied stops the render" 'if and $was $liveLevel -}}' 'if true -}}'
plant $H "in-force-step-up-off in-force-too-old" "a level in force that cannot be kept does not stop the render" 'if and $was $liveLevel -}}' 'if false -}}'
plant $H "in-force-step-up-off step-up-off" "the step-up setting is not looked at" 'if or (ne $sso.stepUp "true") (semver' 'if or (semver'
plant $H "in-force-too-old openstack-too-old" "the OpenStack release is not looked at" ' (semverCompare "<0.3.83" ($ck.openstack.version | toString))' ''
plant $H "federation-too-old" "the federation release is not looked at" ' (semverCompare "<0.5.3" ($ck.ssoFederation.chart.version | toString))' ''
plant $H "none-without-version" "a withdrawal that names no version counts" ' (index $entry "version") (index $entry "digest")' ''
plant $H "not-a-level" "any text is a level" '(ne $mark "none") (regexMatch "^[A-Za-z0-9._-]{1,64}$" $mark)' '(ne $mark "none") $mark'
plant $H "console-check" "the release does not follow an approved level" 'dict "level" $mark "keyPresent" true' 'dict "level" $mark "keyPresent" false'
plant $S "broken-text existing-customer first-render levels-gone mark-vanished none-without-version not-decided older-writer rule-gone withdrawn-first-pass withdrawn-second-pass" "the client is not told where its level came from" 'if eq $os.consoleFromApproval "true" }}' 'if false }}'
plant $S "federation-too-old foreign-record levels-gone-platform-off no-rule not-a-level not-applied older-than-binding older-than-policy openstack-too-old other-console platform-wins rule-ignoring rule-leaving rule-missing rule-narrowed rule-not-denying rule-other-policy rule-unbound step-up-off way-back-in-order withdrawn-never-applied withdrawn-platform-asks" "every level is said to come from an approval" 'if eq $os.consoleFromApproval "true" }}' 'if true }}'
plant $H "key-lost-binding-only key-lost-other-level key-lost-same-level withdrawn-not-from-approval" "a platform key that is lost stops nothing" '$out = $platform -}}{{- /* the platform' '$out = dict "level" $liveLevel "keyPresent" true "fromApproval" true -}}{{- /* the platform'
plant $H "key-lost-same-level" "the approval takes over an equal level" '(not $keyPresent) (or $liveLevel $liveBinding)' '(not $keyPresent) (or (and $liveLevel (ne $liveLevel $mark)) $liveBinding)'
plant $H "key-lost-other-level" "the approval takes over another level" '(not $keyPresent) (or $liveLevel $liveBinding)' '(not $keyPresent) (or (and $liveLevel (or (eq $mark "none") (eq $liveLevel $mark))) $liveBinding)'
plant $H "key-lost-binding-only" "a binding that is left is not looked at" '(or $liveLevel $liveBinding)' '$liveLevel'
plant $H "no-rule older-than-binding older-than-policy rule-gone rule-ignoring rule-leaving rule-missing rule-narrowed rule-not-denying rule-other-policy rule-unbound" "the ConfigMap counts without its rule" '{{- if not (and $ruleSince $boundSince (ge $written $ruleSince) (ge $written $boundSince)) -}}' '{{- if false -}}'
plant $H "rule-ignoring rule-leaving rule-missing" "the policy is not looked at" '(and $ruleSince $boundSince (ge' '(and $boundSince (ge'
plant $H "rule-narrowed rule-not-denying rule-other-policy rule-unbound" "the binding is not looked at" '(and $ruleSince $boundSince (ge' '(and $ruleSince (ge'
plant $H "older-than-policy" "an answer from before the policy counts" ' (ge $written $ruleSince)' ''
plant $H "older-than-binding" "an answer from before the binding counts" ' (ge $written $boundSince)' ''
plant $H "rule-leaving" "a policy that is being deleted counts" '(not .metadata.deletionTimestamp) (ne (dig' '(ne (dig'
plant $H "rule-ignoring" "a policy that lets a write through counts" ' (ne (dig "spec" "failurePolicy" "Fail" .) "Ignore")' ''
plant $H "rule-other-policy" "a binding of another policy counts" ' (eq (dig "spec" "policyName" "" .) $rule)' ''
plant $H "rule-not-denying" "a binding that only warns counts" ' (has "Deny" (dig "spec" "validationActions" list .))' ''
plant $H "rule-narrowed" "a binding for a part of the requests counts" ' (not (dig "spec" "matchResources" dict .))' ''
left="$(echo "$all" | tr ' ' '\n' | sort -u | comm -23 - <(sort -u "$work/killed") | tr '\n' ' ')"
[ -z "$left" ] && echo "PASS every one of the $(echo "$all" | wc -w | tr -d ' ') rows has a fault that turns it red" || { echo "FAIL rows without a fault: $left"; fail=1; }
exit $fail
