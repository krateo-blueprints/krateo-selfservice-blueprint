#!/usr/bin/env bash
# Runs the kyverno CLI suites against the policy AS RENDERED by this chart (at its defaults), with
# the kyverno CLI on PATH (CI pins v1.19.2). The Secrets' username-label values are the vectors
# pinned in plumbing's usernames.Bounded tests, so the policy and the Go helper agree.
#
#   tests/kyverno                 who is onboarded, and exactly what is generated
#   tests/kyverno-guard-control   mallory, no namespace in the way: all 5 objects generated
#   tests/kyverno-guard           mallory, tenant-mallory owned by someone else: NOTHING generated
#   tests/kyverno-overrides-a     resourceQuota.overrides: a namespace with an override gets it plus the etcd
#                                 surge; a namespace without one gets exactly the defaults (the control)
#   tests/kyverno-overrides-b     the override is edited: the existing namespace's quota follows
#   tests/kyverno-overrides-removed  the override is removed: back at the defaults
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
r = re.search(r"reserve:\s*\n\s*cpu: (\S+)\s*\n\s*memory: (\S+)", vals)
assert r, "etcdSurge.reserve not found in tenant-onboarding/values.yaml"
for i, name in ((1, "cpu"), (2, "memory")):
    assert q(r.group(i)) == q(m.group(i)), f"etcdSurge.reserve.{name} {r.group(i)} differs from the control plane's request {m.group(i)}: change them together"
print("ok: etcdSurge.reserve equals the control plane's requests", r.group(1), r.group(2))
PY
helm template tenant-onboarding "$work/chart" --show-only templates/policy.yaml > "$work/policy.yaml"
# Not `kyverno version | head -1`: head exits after one line and, under pipefail, kyverno's SIGPIPE
# on its next write fails the script with 141 whenever it still has output to write (a timing race:
# it passed on the PR and failed on main). Read all of it, print the first line.
kv="$(kyverno version)"; echo "${kv%%$'\n'*}"
suite(){ cp -R "$here/tests/$1" "$work/$1"; cp "$here/tests/vclusters-crd.yaml" "$work/$1/"; cp "$work/${2:-policy.yaml}" "$work/$1/policy.yaml"; python3 "$here/hack/kyverno-cases.py" "$work/$1"; }
# Without a Vcluster in their context these run in `kyverno test`, which also says who was evaluated.
gsuite(){ cp -R "$here/tests/$1" "$work/$1"; cp "$work/policy.yaml" "$work/$1/policy.yaml"; kyverno test "$work/$1" --detailed-results; }
suite kyverno
# The account marks: a claim stamps the namespace once, a different pair is never written (tests/kyverno-account-marks).
# The expected objects are not kept here: each is tests/kyverno/generated/example-user.yaml with the name replaced and the marks of
# tests/kyverno-account-marks/marks.tsv added to the namespace, built into the working copy before the CLI runs.
cp -R "$here/tests/kyverno-account-marks" "$work/kyverno-account-marks"; cp "$work/policy.yaml" "$work/kyverno-account-marks/policy.yaml"; cp "$here/tests/vclusters-crd.yaml" "$work/kyverno-account-marks/"
rm -rf "$work/kyverno-account-marks/generated"; mkdir -p "$work/kyverno-account-marks/generated"
python3 - "$here/tests/kyverno/generated/example-user.yaml" "$here/tests/kyverno-account-marks/marks.tsv" "$work/kyverno-account-marks/generated" <<'PY'
import sys
base, marks, out = sys.argv[1:4]
text = open(base).read()
for line in open(marks):
    if line.startswith("#") or not line.strip():
        continue
    user, issuer, ident, conflict = (line.rstrip("\n").split("\t") + ["", "", ""])[:4]
    lines = text.replace("example-user", user).split("\n")
    at = next(i for i, l in enumerate(lines) if l.strip().startswith("krateo.io/tenant-username:"))
    add = []
    if issuer: add.append("    krateo.io/tenant-account-issuer: " + issuer)
    if ident: add.append("    krateo.io/tenant-account-id: " + ident)
    if conflict: add.append("    krateo.io/tenant-account-conflict: 'true'")
    lines[at + 1:at + 1] = add
    open(out + "/" + user + ".yaml", "w").write("\n".join(lines))
PY
python3 "$here/hack/kyverno-cases.py" "$work/kyverno-account-marks"
# Planted controls for the count of etcd children: each broken copy of the policy must FAIL the suite.
planted(){ # <name> <text that stands exactly once> <its replacement> [the text it must fail with; default: an object that differs]
  cp -R "$here/tests/kyverno" "$work/planted-$1"; cp "$here/tests/vclusters-crd.yaml" "$work/planted-$1/"
  python3 - "$work/policy.yaml" "$work/planted-$1/policy.yaml" "$2" "$3" <<'PY' || { echo "FAIL: the planted fault '$1' does not apply exactly once"; exit 1; }
import sys
s = open(sys.argv[1]).read()
if s.count(sys.argv[3]) != 1: sys.exit(1)
open(sys.argv[2], "w").write(s.replace(sys.argv[3], sys.argv[4]))
PY
  if python3 "$here/hack/kyverno-cases.py" "$work/planted-$1" >"$work/planted-$1.out" 2>&1; then echo "FAIL: the suite passed with the planted fault '$1'"; exit 1; fi
  grep -q "${4:-^RED .*different:}" "$work/planted-$1.out" || { cat "$work/planted-$1.out"; echo "FAIL: '$1' broke the run instead of a case"; exit 1; }
  echo "ok: the suite fails with the planted fault '$1'"
}
planted any-pair-counts ' variables.nsReleases.exists(r, r == d.metadata.name))' ' true)'
# Reading through a version that isn't a real one: the context holds no object of it, which the CLI answers with this error.
wrongversion='failed to list resource: vclusters.composition.krateo.io resource not found'
planted placeholder-version ' && v.name != "vacuum"' '' "$wrongversion"
planted unserved-version 'v.served && v.name' 'v.name' "$wrongversion"
planted another-namespace '"vclusters", variables.ns)' '"vclusters", "tenant-elsewhere")'
# Rounding, measured at values the default cap would hide: see tests/kyverno-rounding/context.yaml.
helm template tenant-onboarding "$work/chart" --set-string resourceQuota.etcdSurge.max.cpu=64 --show-only templates/policy.yaml > "$work/policy-rounding.yaml"
suite kyverno-rounding policy-rounding.yaml
objects='/tenant-(composition-role|composition-rolebinding|default-requests|quota|mallory) '
gsuite kyverno-guard-control | tee "$work/control.out"
[ "$(grep -cE "$objects" "$work/control.out")" = 5 ] || { echo "FAIL: the control did not generate mallory's 5 objects"; exit 1; }
gsuite kyverno-guard | tee "$work/guard.out"
grep -q 'v1/Secret/krateo-system/mallory-clientconfig .*Pass' "$work/guard.out" || { echo "FAIL: the guard suite did not evaluate mallory"; exit 1; }
if grep -qE "$objects" "$work/guard.out"; then
  echo "FAIL: the ownership guard let mallory into a namespace owned by someone else"; exit 1
fi
echo "ok: control generated mallory's 5 objects; with tenant-mallory owned by someone else, none"

# Per-tenant quota overrides (docs/tenant-onboarding.md, "Per-tenant quota"). The policy is a literal of
# the values, regenerated on every sign-in and background scan, so "an existing tenant's quota follows an
# edit" is: render the policy from the edited values and generate for the SAME existing namespace. Each
# suite reuses tests/kyverno's Secrets and namespace context (tenant-etcdone, one etcd child; and
# tenant-example-user, no override) and the generated files it already pins for the defaults.
osuite(){ # <suite dir> <policy file> [pvc,pods,cpu,memory <expected file name>]
  mkdir -p "$work/$1/generated"
  cp -R "$here/tests/$1/." "$work/$1/"
  cp "$here/tests/kyverno/resources.yaml" "$here/tests/kyverno/context.yaml" "$here/tests/kyverno/values.yaml" "$here/tests/vclusters-crd.yaml" "$work/$1/"
  cp "$here/tests/kyverno/generated/etcdone.yaml" "$here/tests/kyverno/generated/example-user.yaml" "$work/$1/generated/"
  cp "$work/$2" "$work/$1/policy.yaml"
  # The expected objects are tests/kyverno's own, with only the quota's four figures changed ($3: the
  # four sed substitutions, in order: persistentvolumeclaims, pods, requests.cpu, requests.memory).
  if [ -n "${3:-}" ]; then
    IFS=, read -r pvc pods cpu mem <<<"$3"
    sed -e "s/persistentvolumeclaims: '10'/persistentvolumeclaims: '$pvc'/" -e "s/pods: '121'/pods: '$pods'/" \
        -e "s/requests.cpu: 18050m/requests.cpu: $cpu/" -e "s/requests.memory: '28991029248'/requests.memory: '$mem'/" \
        "$here/tests/kyverno/generated/etcdone.yaml" > "$work/$1/generated/$4"
  fi
  python3 "$here/hack/kyverno-cases.py" "$work/$1"
}
helm template tenant-onboarding "$work/chart" -f "$here/tests/kyverno-overrides-a/overrides.yaml" --show-only templates/policy.yaml > "$work/policy-ov-a.yaml"
helm template tenant-onboarding "$work/chart" -f "$here/tests/kyverno-overrides-b/overrides.yaml" --show-only templates/policy.yaml > "$work/policy-ov-b.yaml"
# (a) override + etcd surge for tenant-etcdone (cpu 20000m + 2050m, memory 32Gi + the reserve 3Gi, its child asking less; pods 160 + 1, pvc 16);
# the control tenant-example-user, named by no override, gets exactly the defaults (with the reserve).
osuite kyverno-overrides-a policy-ov-a.yaml 16,161,22050m,37580963840 etcdone-override-a.yaml
# (c) the override is edited and the policy re-rendered: the same existing namespace now gets memory 40Gi
# and the defaults for everything else.
osuite kyverno-overrides-b policy-ov-b.yaml 10,121,18050m,46170898432 etcdone-override-b.yaml
# (d) the override is removed (the default render): the same namespace is back at the defaults.
osuite kyverno-overrides-removed policy.yaml
# Planted control for (a): the policy as it renders WITHOUT overrides (main's behaviour: it has no such key)
# must FAIL the (a) expectation, or the suite proves nothing about the override.
if osuite kyverno-overrides-a policy.yaml 16,161,22050m,37580963840 etcdone-override-a.yaml >"$work/planted.out" 2>&1; then
  cat "$work/planted.out"; echo "FAIL: the override expectation passed against a policy with no override, so the suite does not test overrides"; exit 1
fi
echo "ok: the override suite fails against a policy with no overrides (planted control), passes against the override render"
echo "ok: overrides applied with the etcd surge on top, the control tenant kept the defaults, an edit and a removal both reached the existing namespace"
