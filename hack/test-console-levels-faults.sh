#!/usr/bin/env bash
# The planted faults of the console levels (platform-writers/internal/gatewriter/consoles.go): each changes the program in one place, and exactly the named rows of
# consoles_test.go must fail. A row that no fault turns red makes the script fail too. Needs go and python3; works on a copy. Run in CI or on a test machine.
set -uo pipefail
export LC_ALL=C
here="$(cd "$(dirname "$0")/.." && pwd)"; work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$here/platform-writers" "$work/w"; cd "$work/w" || exit 1
f=internal/gatewriter/consoles.go; cp "$f" "$work/orig.go"; fail=0
tests() { go test -count=1 -run '^TestConsole' ./internal/gatewriter 2>&1; }
rows() { grep -oE '^ +--- FAIL: TestConsole[A-Za-z]+/[a-z-]+' | sed 's/.*TestConsole//' | sort -u | tr '\n' ' '; }
tests > "$work/clean.txt" || { cat "$work/clean.txt"; echo "FAIL the tests are not green without a fault"; exit 1; }
: > "$work/killed"
plant() { # <rows that must fail, sorted> <what is changed> <old text> <new text>
  cp "$work/orig.go" "$f"
  python3 - "$f" "$3" "$4" <<'P' || { echo "FAIL planted: $2: the change did not apply"; fail=1; return; }
import sys
p, a, b = sys.argv[1:]; t = open(p).read()
sys.exit(1) if t.count(a) != 1 else open(p, "w").write(t.replace(a, b))
P
  tests > "$work/out.txt"; got="$(rows < "$work/out.txt")"
  if [ "$got" = "$1 " ]; then echo "PASS planted: $2: exactly '$1'"; echo "$1" | tr ' ' '\n' >> "$work/killed"
  else echo "FAIL planted: $2: red are '$got', expected '$1 '"; tail -5 "$work/out.txt"; fail=1; fi
}
E_=Enforced/; M_=Mark/; C_=CheckedAt/; P_=Platform/; A_=Applies/
plant "${C_}fresh-is-kept ${E_}confirmed ${E_}fixed-list ${E_}former-name ${E_}older-approval ${E_}unmarked ${E_}unmarked-no-submitter ${E_}unused" "nothing is ever in force" 'd.Enforced, d.Why = EnforcedYes, ""' 'd.Enforced, d.Why = EnforcedNo, ""'
plant "${E_}former-name" "the former name is not known" 'm.ClientID == "horizon"' 'm.ClientID == "x"'
plant "${E_}unmarked ${E_}unmarked-no-submitter" "without a mark a level is asked for" 'case marked && len(open) > 0:' 'case len(open) > 0:'
plant "${E_}not-confirmed ${E_}unlisted-with-report" "written is enough" 'r.written != l.Mark || r.confirmed != l.Mark' 'r.written != l.Mark'
plant "${E_}not-written" "confirmed is enough" 'r.written != l.Mark || r.confirmed != l.Mark' 'r.confirmed != l.Mark'
plant "${E_}bad-mark ${E_}no-submitter ${E_}older-approval-other-version ${E_}older-approval-same-person ${E_}same-person" "an approval that does not count is not said" 'case fault != "":' 'case false && fault != "":'
plant "${E_}no-writer" "a console nobody reports counts as unverified" 'd.Enforced, d.Why = EnforcedNo, "noWriter"' 'd.Enforced, d.Why = EnforcedNotVerified, "noWriter"'
plant "${E_}two-consoles" "any console of the blueprint will do" 'if len(own) == 1 {' 'if len(own) > 0 {'
plant "${E_}rule-not-set" "no rule in the chart counts as a rule" 'if w.Consoles.Rule == nil {
		return nil' 'if w.Consoles.Rule == nil {
		return &time.Time{}'
plant "${E_}rule-gone" "a missing policy counts as a rule" 'if err != nil || p.DeletionTimestamp != nil {
		return nil' 'if err != nil || p.DeletionTimestamp != nil {
		return &time.Time{}'
plant "${E_}rule-unbound" "a missing binding counts as a rule" 'if err != nil || b.DeletionTimestamp != nil {
		return nil' 'if err != nil || b.DeletionTimestamp != nil {
		return &time.Time{}'
plant "${E_}rule-not-denying" "any binding counts, whatever it does" 'if bindingChanged(b) {' 'if false && bindingChanged(b) {'
plant "${E_}rule-edited" "any policy of that name counts" 'if !sameSpec(p.Spec, *w.Consoles.Rule) {' 'if false {'
plant "${E_}reports-unreadable" "reports that cannot be read are no reports" 'case reportsErr != nil:' 'case false && reportsErr != nil:'
plant "${E_}no-list" "no list is an empty list" 'return nil, errors.New("no list of customers is set")' '_ = errors.New; return nil, nil'
plant "${E_}list-key-absent" "a missing key is an empty list" 'if !ok {' 'if false && !ok {'
plant "${E_}list-broken" "an entry that is none is left out" 'return nil, fmt.Errorf("%s: an entry is not <owner>.<instance>", e.Customers.Key)' 'continue'
plant "${E_}list-empty" "no customer reads as in force" 'case d.Customers == 0:' 'case false:'
plant "${C_}new-answer ${E_}listed-without-report" "only the customers with a report are looked at" 'if len(have[n]) == 0 {
			missing = append(missing, n)' 'if len(have[n]) == 0 {'
plant "${E_}report-before-rule" "the time of the report does not matter" 'case !r.created.After(since.Add(ruleSettle)):' 'case false:'
plant "${E_}unlisted-with-report" "only listed customers are looked at" 'have[key] = append(have[key], r)' 'if _, ok := have[key]; ok {
			have[key] = append(have[key], r)
		}'
plant "${E_}unused" "a customer with the sign-in off is a fault" 'case r.found == "unused":' 'case false:'
plant "${E_}client-missing" "a client that is not there is only not confirmed" 'case r.found != "yes":' 'case false:'
plant "${E_}fixed-list" "a fixed list is not read" 'if len(e.Reports) == 0 {' 'if true {'
plant "${C_}fresh-is-kept ${M_}approved" "the mark does not name its version" 'Version: r.Approved.Version, Digest: r.Approved.Digest}, ""' 'Digest: r.Approved.Digest}, ""'
plant "${M_}withdrawn" "a mark that is taken away stays" 'if next.Mark != "" && next.Mark != MarkNone {' 'if false {'
plant "${M_}withdrawn-stays" "the version that took it away moves on" 'if next.Mark != "" && next.Mark != MarkNone {' 'if next.Mark != "" {'
plant "${A_}unset-unmarked ${E_}unmarked-no-submitter ${M_}damaged-key ${M_}never-marked" "a record that never had a mark gets none" 'if next.Mark != "" && next.Mark != MarkNone {' 'if next.Mark != MarkNone {'
plant "${M_}unusable-keeps" "a mark that cannot be used takes the last one away" 'return next, "mark"' 'return ConsoleLevel{}, "mark"'
plant "${C_}fresh-is-kept" "the time is written every round" 'now.Sub(at) < renewAfter' 'false'
plant "${C_}renewed" "the time is written too late" 'renewAfter = 5 * time.Minute' 'renewAfter = 6 * time.Minute'
plant "${C_}ahead-is-corrected" "a time ahead is kept" ' && !at.After(now)' ''
plant "${C_}new-answer" "a new answer keeps the old time" 'next == prev && ' ''
plant "${C_}records-unreadable-ages" "the time is renewed although nothing was judged" 'rs, err := w.Records.List(ctx)
	if err != nil {
		return nil, err
	}' 'rs, err := w.Records.List(ctx)
	if err != nil {
		rs = []*record.Record{{Name: "openstack"}}
	}'
plant "${E_}no-submitter ${E_}older-approval-other-version ${M_}set-no-submitter ${M_}withdrawn-no-submitter" "a record that does not name the submitter counts" 's != "" && ' ''
plant "${E_}older-approval" "an approval from before the record named the submitter never counts" 's := r.Submitter()' 's := r.Approved.SubmittedBy'
plant "${E_}older-approval-same-person ${E_}same-person ${M_}set-same-person ${M_}withdrawn-same-person" "the submitter may approve" ' && s != r.Approved.By' ''
plant "${M_}withdrawn-no-submitter ${M_}withdrawn-same-person" "one person may take a level away" 'if next.Mark != "" && next.Mark != MarkNone {
		if !secondPerson(r) {' 'if next.Mark != "" && next.Mark != MarkNone {
		if false {'
plant "${P_}differs ${P_}other-level ${P_}partly" "any level in force is enough" 'r.written != l.Mark || r.confirmed != l.Mark' 'r.written == "off" || r.confirmed != r.written'
plant "${P_}other-level" "the level that applies is not named" 'EnforcedNo, "platformLevel", otherLevel(at)' 'EnforcedNo, "platformLevel", ""'
plant "${E_}not-confirmed ${E_}not-written ${E_}unlisted-with-report ${P_}differs ${P_}new-customer ${P_}partly ${P_}unconfirmed" "one console at a level speaks for all" 'len(at) == 1 && ' ''
plant "${E_}not-confirmed ${E_}unlisted-with-report ${P_}unconfirmed" "a written level counts as the one that applies" 'if r.written == r.confirmed {
					confirmed = r.confirmed' 'if true {
					confirmed = r.written'
plant "${P_}off-everywhere" "asking for none is a level" 'l != "off" && ' ''
plant "${E_}not-confirmed ${E_}not-written ${E_}unlisted-with-report ${P_}new-customer ${P_}partly" "one console in force is enough" 'case marked && len(open) > 0:' 'case marked && len(open) == d.Customers:'
plant "${A_}on" "always is not read" 'case c.Apply == ApplyAlways:' 'case false:'
plant "${A_}off ${C_}fresh-is-kept" "never is not read" 'case c.Apply == ApplyNever:' 'case false:'
plant "${A_}unset-stays" "a setting that is left out takes the level away" 'case prev == AppliesYes:' 'case false:'
plant "${A_}unset ${A_}unset-after-never ${A_}unset-unmarked" "a setting that is left out is a no" 'return AppliesNotSet' 'return AppliesNo'
plant "${A_}unset ${A_}unset-after-never ${A_}unset-stays" "nobody hears that the setting is left out" 'd.Apply = AppliesNotSet' 'd.Apply = ""'
plant "${A_}unset-unmarked" "it is reported although nothing is marked" 'if c.Apply == "" && next.Mark != "" {' 'if c.Apply == "" {'
plant "${A_}broken" "any other word counts as left out" 'return nil, errors.New("console levels: apply is always, never or empty")' '_ = errors.New'
cp "$work/orig.go" "$f"
go test -count=1 -v -run '^TestConsole' ./internal/gatewriter | grep -oE '^ +--- PASS: TestConsole[A-Za-z]+/[a-z-]+' | sed 's/.*TestConsole//' | sort -u > "$work/all"
sort -u "$work/killed" | comm -23 "$work/all" - > "$work/left"
[ -s "$work/all" ] && [ ! -s "$work/left" ] && echo "PASS every one of the $(wc -l < "$work/all" | tr -d ' ') rows has a fault that turns it red" || { echo "FAIL rows without a fault: $(tr '\n' ' ' < "$work/left")"; fail=1; }
exit $fail
