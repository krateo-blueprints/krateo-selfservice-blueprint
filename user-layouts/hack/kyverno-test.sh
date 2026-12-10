#!/usr/bin/env bash
# Runs the kyverno CLI suites against the policy AS RENDERED by this chart (at its defaults), with
# the kyverno CLI on PATH (CI pins v1.19.2).
#
#   tests/kyverno             five people (plain, dotted, UPPERCASE, non-ASCII, an admin): the exact
#                             ConfigMap (layout policy) and Role and RoleBinding (access policy) each gets,
#                             with the hash vectors
#   tests/kyverno-negatives   a control (alice) beside six Secrets that must generate nothing
# The CLI cannot assert "nothing generated": when a policy generates nothing it reports only the
# trigger row and ignores generatedResource. So the negatives are a differential test: the control
# must list its 3 objects, and no other dashboard-* object may appear in the output.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$here" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
helm template user-layouts "$work/chart" --show-only templates/policy.yaml > "$work/policy.yaml"
# Not `kyverno version | head -1` (SIGPIPE under pipefail): read all of it, print the first line.
kv="$(kyverno version)"; echo "${kv%%$'\n'*}"
suite(){ cp -R "$here/tests/$1" "$work/$1"; cp "$work/policy.yaml" "$work/$1/policy.yaml"; kyverno test "$work/$1" --detailed-results; }

# Independent check of the expected names: the vectors in the suite's generated files must equal
# python's sha256 over the UTF-8 username, first 16 hex characters.
python3 - "$here" <<'PY'
import hashlib, sys, glob, re
root = sys.argv[1]
users = {"alice": None, "john.doe": None, "Alice.Smith": None, "Zoë.Müller": None, "admin": None}
text = "".join(open(f, encoding="utf-8").read() for f in glob.glob(root + "/tests/kyverno/generated/*.yaml"))
for u in users:
    hx = hashlib.sha256(u.encode("utf-8")).hexdigest()[:16]
    assert f"name: dashboard-{hx}\n" in text and f'krateo.io/layout-username: "{u}"' in text, f"{u}: expected dashboard-{hx} missing"
    acc = open(f"{root}/tests/kyverno/generated-access/{hx}.yaml", encoding="utf-8").read()
    assert acc.count(f"name: dashboard-{hx}\n") == 3 and f'name: "{u}"' in acc, f"{u}: access objects for dashboard-{hx} missing"
print("ok: generated names match python sha256[:16] for", ", ".join(users))
PY

suite kyverno | tee "$work/main.out"
[ "$(grep -cE '/dashboard-[0-9a-f]{16} ' "$work/main.out")" = 15 ] || { echo "FAIL: expected 15 generated objects (5 people x 3)"; exit 1; }
suite kyverno-negatives | tee "$work/neg.out"
ctl="dashboard-$(python3 -c 'import hashlib;print(hashlib.sha256(b"alice").hexdigest()[:16])')"
[ "$(grep -cE "/${ctl} " "$work/neg.out")" = 3 ] || { echo "FAIL: the control did not generate its 3 objects"; exit 1; }
if grep -E '/dashboard-[0-9a-f]{16} ' "$work/neg.out" | grep -vq "/${ctl} "; then
  echo "FAIL: a Secret that must not match generated a layout"; exit 1
fi
for s in svc nolabel johndoe alice-clientconfig-stepup outside; do
  grep -qE "Secret/.*/${s}(-clientconfig)? .*Pass" "$work/neg.out" || { echo "FAIL: negative ${s} was not evaluated"; exit 1; }
done
echo "ok: control generated its 3 objects; the negatives generated none"
