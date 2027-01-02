#!/usr/bin/env bash
# The planted faults of the report for approvers (platform-writers/internal/gatewriter/report.go and the lines in run.go that feed it): each changes the program in one
# place, and exactly the named rows of report_test.go must fail. A row that no fault turns red makes the script fail too. Needs go and python3; works on a copy. Run in
# CI or on a test machine.
set -uo pipefail
export LC_ALL=C
here="$(cd "$(dirname "$0")/.." && pwd)"; work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$here/platform-writers" "$work/w"; cd "$work/w" || exit 1
d=internal/gatewriter; cp -R "$d" "$work/orig"; fail=0
tests() { go test -count=1 "$@" -run '^TestReport' ./$d 2>&1; }
rows() { grep -oE "^ +--- $1: TestReport[A-Za-z]+/[a-z-]+" | sed 's#.*/##' | sort -u | tr '\n' ' '; }
tests -v > "$work/clean.txt" || { cat "$work/clean.txt"; echo "FAIL the tests are not green without a fault"; exit 1; }
: > "$work/killed"
plant() { # <file> <rows that must fail, sorted> <what is changed> <old text> <new text>
  cp "$work/orig/report.go" "$work/orig/run.go" "$d/"
  python3 - "$d/$1" "$4" "$5" <<'P' || { echo "FAIL planted: $3: the change did not apply"; fail=1; return; }
import sys
p, a, b = sys.argv[1:]; t = open(p).read()
sys.exit(1) if t.count(a) != 1 else open(p, "w").write(t.replace(a, b))
P
  tests > "$work/out.txt"; got="$(rows FAIL < "$work/out.txt")"
  if [ "$got" = "$2 " ]; then echo "PASS planted: $3: exactly '$2'"; echo "$2" | tr ' ' '\n' >> "$work/killed"
  else echo "FAIL planted: $3: red are '$got', expected '$2 '"; tail -5 "$work/out.txt"; fail=1; fi
}
plant report.go "binding-by-hand new-rule rule-by-hand" "what was written in this round is not told from what was read" 'now = ActPending' 'return ActInForce'
plant report.go "first-round" "a rule that was just written is unknown" '	case written:' '	case false:'
plant report.go "binding-by-hand new-rule rule-by-hand" "a slot that was written to is unknown" 'case changed[sl.Name]:' 'case false:'
plant report.go "binding-by-hand digest-unusable foreign in-force new-digest new-rule no-room one-released rule-by-hand" "nothing is ever in force" 'return ActInForce' 'return ActUnknown'
plant report.go "foreign" "another record's rule counts as this one's" '== record.ReasonForeignObject:' '== "x":'
plant report.go "no-room" "a full house is not said" 'if f.Reason == SlotsFull && f.Owner == owner {' 'if f.Reason == "x" && f.Owner == owner {'
plant report.go "one-released" "a release of one action is not said" '|| s.released.Gates[owner]' ''
plant report.go "all-released" "a release of everything is not said" 's.released.All != "" || ' ''
plant report.go "not-approved record-gone unusable unusable-by-hand" "a rule without an approval behind it is unknown" 'now = ActEarlier' 'now = ActUnknown'
plant report.go "unusable-by-hand" "a rule somebody changed counts as the earlier one" 'case want == nil && sl.Want != "" && sl.Print == sl.Want:' 'case want == nil:'
plant report.go "unusable unusable-by-hand" "a declaration that cannot be used looks usable" 'rr.Declaration = DeclUnusable' 'rr.Declaration = DeclUsable'
plant report.go "record-gone" "a record that is gone looks like one without an approval" 'rr.Declaration = DeclRecordGone' 'rr.Declaration = DeclNotApproved'
plant report.go "waiting" "a submission that waits is listed" 'case len(held[n]) == 0:' 'case false:'
plant report.go "no-action too-many-records-are-not-complete" "a record without a critical action is left out" '		out = append(out, rr)' '		if len(rr.Actions) > 0 {
			out = append(out, rr)
		}'
plant report.go "digest-unusable" "any text is a digest" 'digestRe.MatchString(r.Digest)' 'len(r.Digest) > 7'
plant report.go "new-digest" "the digest is not the one of this round" 'rr.ApprovedDigest = r.Digest' 'rr.ApprovedDigest = "sha256:" + strings.Repeat("a", 64)'
plant report.go "owner-by-hand" "an owner that is no name is left out without a word" 'complete = false // an owner' '// an owner'
plant report.go "owner-by-hand write-fails" "a half round keeps its states" '	if !complete {
		for i' '	if false {
		for i'
plant report.go "all-released-unread records-unread slot-unread" "records that were not read are no records" '		return out, false
	}
	known' '		return out, true
	}
	known'
plant report.go "write-fails" "a round that stopped counts as whole" 'w.Levels, rd.Abstained == "")' 'w.Levels, true)'
plant report.go "too-many-records-are-not-complete" "a list that was cut counts as whole" 'out, complete = out[:maxReportRecords], false' 'out = out[:maxReportRecords]'
plant report.go "every-round" "the time of the round is not the time it ended" 'EndedAt: ended.UTC()' 'EndedAt: started.UTC()'
plant report.go "only-the-status-and-strictly" "an unknown field is dropped instead of refused" 'metav1.UpdateOptions{FieldValidation: metav1.FieldValidationStrict}' 'metav1.UpdateOptions{}'
plant report.go "a-failure-changes-no-gate-and-is-in-the-next-status" "a report that was not written is not said" 'w.lastReportError = err.Error()' '_ = err'
plant run.go "all-released" "with everything released the records are not read" 'listed: err == nil, released' 'listed: err == nil && false, released'
plant run.go "all-released-unread" "with everything released unread records are no records" 'listed: err == nil, released' 'listed: err == nil || true, released'
grep -oE "^ +--- PASS: TestReport[A-Za-z]+/[a-z-]+" "$work/clean.txt" | sed 's#.*/##' | sort -u > "$work/all"
sort -u "$work/killed" | comm -23 "$work/all" - > "$work/left"
[ -s "$work/all" ] && [ ! -s "$work/left" ] && echo "PASS every one of the $(wc -l < "$work/all" | tr -d ' ') rows has a fault that turns it red" || { echo "FAIL rows without a fault: $(tr '\n' ' ' < "$work/left")"; fail=1; }
exit $fail
