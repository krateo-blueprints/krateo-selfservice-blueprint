#!/usr/bin/env bash
# Runs the kyverno CLI suites against the policy AS RENDERED by this chart (at its defaults), with
# the kyverno CLI on PATH (CI pins v1.19.2). The Secrets' username-label values are the vectors
# pinned in plumbing's usernames.Bounded tests, so the policy and the Go helper agree.
#
#   tests/kyverno                 who is onboarded, and exactly what is generated
#   tests/kyverno-guard-control   mallory, no namespace in the way: all 5 objects generated
#   tests/kyverno-guard           mallory, tenant-mallory owned by someone else: NOTHING generated
# The CLI cannot assert "nothing generated": when a policy generates nothing it reports only the
# trigger row and ignores generatedResource. So the guard is a differential test: the same
# expectation, and the control must list the 5 generated objects while the guard lists none.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
cp -R "$here" "$work/chart"
sed -i.bak 's/CHART_VERSION/0.0.0-ci/' "$work/chart/Chart.yaml"
# Drift guard: the surge cap (values.yaml resourceQuota.etcdSurge.max) must not be lower than what the
# selfservice chart asks for the control plane (child-platform-profile/values.yaml, vcluster.controlPlane.statefulSet
# .resources.requests), or every etcd child's surge would be cut short. Fails loudly if either moved.
python3 - "$here" <<'PY'
import re, sys
root = sys.argv[1] + "/.."
def q(v):
    m = re.fullmatch(r"([0-9.]+)(m|Ki|Mi|Gi)?", v.strip().strip('"'))
    assert m, f"unparsable quantity {v!r}"
    n, u = float(m.group(1)), m.group(2)
    return n * {"m": 0.001, None: 1, "Ki": 1024, "Mi": 1024**2, "Gi": 1024**3}[u]
chart = open(root + "/child-platform-profile/values.yaml").read()
m = re.search(r"statefulSet:.*?resources:\s*\n\s*requests:\s*\n\s*cpu: (\S+)\s*\n\s*memory: (\S+)", chart, re.S)
assert m, "control-plane requests not found in child-platform-profile/values.yaml: update this guard"
vals = open(root + "/tenant-onboarding/values.yaml").read()
c = re.search(r"max:\s*\n\s*cpu: (\S+)\s*\n\s*memory: (\S+)", vals)
assert c, "etcdSurge.max not found in tenant-onboarding/values.yaml"
for i, name in ((1, "cpu"), (2, "memory")):
    assert q(c.group(i)) >= q(m.group(i)), f"etcdSurge.max.{name} {c.group(i)} is below the control plane's request {m.group(i)}"
print("ok: etcdSurge.max covers the control plane's requests", m.group(1), m.group(2))
PY
helm template tenant-onboarding "$work/chart" --show-only templates/policy.yaml > "$work/policy.yaml"
# Not `kyverno version | head -1`: head exits after one line and, under pipefail, kyverno's SIGPIPE
# on its next write fails the script with 141 whenever it still has output to write (a timing race:
# it passed on the PR and failed on main). Read all of it, print the first line.
kv="$(kyverno version)"; echo "${kv%%$'\n'*}"
suite(){ cp -R "$here/tests/$1" "$work/$1"; cp "$work/${2:-policy.yaml}" "$work/$1/policy.yaml"; kyverno test "$work/$1" --detailed-results; }
suite kyverno
# Rounding, measured at values the default cap would hide: see tests/kyverno-rounding/context.yaml.
helm template tenant-onboarding "$work/chart" --set-string resourceQuota.etcdSurge.max.cpu=64 --show-only templates/policy.yaml > "$work/policy-rounding.yaml"
suite kyverno-rounding policy-rounding.yaml
objects='/tenant-(composition-role|composition-rolebinding|default-requests|quota|mallory) '
suite kyverno-guard-control | tee "$work/control.out"
[ "$(grep -cE "$objects" "$work/control.out")" = 5 ] || { echo "FAIL: the control did not generate mallory's 5 objects"; exit 1; }
suite kyverno-guard | tee "$work/guard.out"
grep -q 'v1/Secret/krateo-system/mallory-clientconfig .*Pass' "$work/guard.out" || { echo "FAIL: the guard suite did not evaluate mallory"; exit 1; }
if grep -qE "$objects" "$work/guard.out"; then
  echo "FAIL: the ownership guard let mallory into a namespace owned by someone else"; exit 1
fi
echo "ok: control generated mallory's 5 objects; with tenant-mallory owned by someone else, none"
