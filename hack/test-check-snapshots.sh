#!/usr/bin/env bash
# The snapshot check must be able to fail: each planted defect on a throwaway copy of chart/tests must be refused, naming the file,
# and the unplanted copy must pass (the control, so a check that fails everything would not pass this test either).
# No helm and no cluster. Run from the repository root.
set -euo pipefail
root="$PWD"; tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
chk() { python3 -I "$root/hack/check-snapshots.py" "$@"; }
fresh() { rm -rf "$tmp/t" "$tmp/run"; cp -R "$root/chart/tests" "$tmp/t"; cp -R "$root/chart/tests" "$tmp/run"; }
expect_fail() { # name, expected substring, command...
  local name="$1" want="$2"; shift 2
  if out="$("$@" 2>&1)"; then echo "FAIL $name: the check passed"; exit 1; fi
  grep -qF -- "$want" <<<"$out" || { echo "FAIL $name: refused, but not naming $want: $out"; exit 1; }
  echo "ok   $name"
}
fresh; chk pre "$tmp/t" >/dev/null; chk post "$tmp/run" "$tmp/t" >/dev/null; echo "ok   control: the committed snapshots pass"
s=child_access_off_test.yaml.snap
fresh; : > "$tmp/t/__snapshot__/$s";                 expect_fail "an empty snapshot file" "$s" chk pre "$tmp/t"
fresh; echo '{}' > "$tmp/t/__snapshot__/$s";         expect_fail "a {} snapshot file" "$s" chk pre "$tmp/t"
fresh; rm "$tmp/t/__snapshot__/$s";                  expect_fail "a deleted snapshot file" "$s" chk pre "$tmp/t"
fresh; printf 'some other test:\n  1: |\n    x\n' > "$tmp/t/__snapshot__/$s"; expect_fail "a snapshot without the test's entry" "$s" chk pre "$tmp/t"
fresh; echo '# changed' >> "$tmp/run/__snapshot__/$s"; expect_fail "a run that rewrote a snapshot" "$s" chk post "$tmp/run" "$tmp/t"
fresh; cp "$tmp/t/__snapshot__/$s" "$tmp/run/__snapshot__/new_test.yaml.snap"; expect_fail "a run that wrote a new snapshot" "new_test.yaml.snap" chk post "$tmp/run" "$tmp/t"
fresh; rm "$tmp/run/__snapshot__/$s";                expect_fail "a run that removed a snapshot" "$s" chk post "$tmp/run" "$tmp/t"
fresh; rm -r "$tmp/t/__snapshot__"; expect_fail "no snapshot directory at all" "missing, but" chk pre "$tmp/t"
echo "snapshot check: refuses every planted defect"
