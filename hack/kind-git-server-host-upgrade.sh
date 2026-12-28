#!/usr/bin/env bash
# Proves that the upgrade which introduced the server annotation on the Git token's Secret leaves the Vcluster spec unchanged.
# Usage: hack/kind-git-server-host-upgrade.sh OLD_COMMIT   (the last commit without the annotation, e.g. the merge base with main). Not run in CI:
# once main carries the annotation there is no such upgrade to repeat. Needs kind, helm, kubectl, docker, python3 with PyYAML.
#
# What is real: External Secrets Operator 2.14.0 (the version the platform pins) with its CRDs and controllers; a REAL vcluster 0.37.9 (loft chart)
# installed with the Vcluster CR spec rendered by THIS chart and by the chart at OLD_COMMIT (helm template --dry-run=server, so every lookup reads the
# cluster); the git-provider-token chart's own objects; the ClusterSecretStore that only tenant namespaces may use; the vcluster sync.
# What is a stand-in, said plainly: GitHub (the chart's GithubAccessToken generator is replaced by ESO's `Fake` generator under the same name; the
# value it makes is a made-up string, not a credential), Google Secret Manager (a placeholder Secret stands in for the App key), and the
# composition controller (it hands the Vcluster CR spec to the loft chart as values, which is what `helm upgrade -f` does here). Only
# experimental.deploy (the nested Krateo installer), the control plane's resource requests and the step-up authentication-config
# volume are dropped from the values, to fit a CI node; etcd is deployed as the chart renders it. The ExternalSecret is applied with two Helm ownership annotations added, because the composition's
# ExternalSecret carries them, and External Secrets copies an ExternalSecret's own annotations onto the Secret when its target has no template.
# The token is compared only by hash and never printed.
#
# Steps (each prints a PASS line; any FAIL names the cause and the diagnostics):
#   1  the parent's token Secret carries git.krateo.io/server-host (github.com by default); the chart refuses a differing platform key (live lookup)
#   2  the two Vcluster specs (OLD_COMMIT and this checkout) are identical, and the two ExternalSecrets differ only in target.template
#   3  an existing platform: the token reaches krateo-system/git-provider-credentials in the child; its labels and annotations are recorded
#   4  this branch's ExternalSecret and a vcluster upgrade with this branch's values: the host copy and the Secret INSIDE the platform carry the
#      annotation; data is exactly `token`; the labels that arrived before still arrive; the token hash is unchanged on both sides;
#      the vcluster config Secret, the control plane's and etcd's workload generation, pod template and pods (uid, restarts) are identical before and after
#   5  the host changes (platform key and serverHost set to two hosts): the annotation follows on both sides, same control-plane state, same token hash
old_arg="${1:-}"
[ -n "$old_arg" ] || { echo "FAIL: OLD_COMMIT is missing: hack/kind-git-server-host-upgrade.sh OLD_COMMIT"; exit 1; }
here="$(cd "$(dirname "$0")/.." && pwd)"
old_ref="$(git -C "$here" rev-parse --verify -q "$old_arg^{commit}")" || { echo "FAIL: OLD_COMMIT $old_arg is not a commit of this checkout"; exit 1; }
new_ref="$(git -C "$here" rev-parse HEAD)"
[ "$old_ref" != "$new_ref" ] || { echo "FAIL: OLD_COMMIT is HEAD itself, the comparison would prove nothing"; exit 1; }
source "$here/hack/lib-git-server-host.sh"

[ -f "$root/chart/ci/render-values.yaml" ] || die "chart/ci missing"
git -C "$root" worktree add --detach "$work/old" "$old_ref" >/dev/null 2>&1 || die "cannot check out $old_ref"
echo "old chart: $old_ref; new chart: $new_ref (working tree)"
start_cluster
step1

echo "STEP 2: render the old and the new customer chart against the same cluster"
cp -R "$work/old/chart" "$work/oldchart"; render "$work/oldchart" "$work/old-render.yaml"
cp -R "$root/chart" "$work/newchart"; render "$work/newchart" "$work/new-render.yaml"
extract "$work/old-render.yaml" "$work/old-values.yaml" "$work/old-es.yaml" "$work/old-spec.yaml"
extract "$work/new-render.yaml" "$work/new-values.yaml" "$work/new-es.yaml" "$work/new-spec.yaml"
cmp -s "$work/old-spec.yaml" "$work/new-spec.yaml" || { diff "$work/old-spec.yaml" "$work/new-spec.yaml" | head -20 || true; die "the Vcluster spec differs between the old and the new chart"; }
python3 -I - "$work" <<'PY' || die "the two ExternalSecrets differ in more than target.template"
import sys, yaml, copy
w = sys.argv[1]
o, n = yaml.safe_load(open(f"{w}/old-es.yaml")), yaml.safe_load(open(f"{w}/new-es.yaml"))
assert "template" not in o["spec"]["target"], "control: the old ExternalSecret already has a target template"
assert n["spec"]["target"]["template"]["metadata"]["annotations"] == {"git.krateo.io/server-host": "github.com"}, n["spec"]["target"]["template"]
n2 = copy.deepcopy(n); del n2["spec"]["target"]["template"]
assert o == n2, "the ExternalSecrets differ beyond target.template"
print("labels the template carries:", sorted(n["spec"]["target"]["template"]["metadata"]["labels"]))
assert n["spec"]["target"]["template"]["metadata"]["labels"] == o["metadata"]["labels"], "the template does not repeat the ExternalSecret's labels"
assert n["spec"]["data"] == [{"secretKey": "token", "remoteRef": {"key": "git-token", "property": "token"}}]
PY
pass "STEP 2: the Vcluster spec is byte-identical; the ExternalSecrets differ only in target.template (the annotation, and the labels repeated)"

echo "STEP 3: an existing platform on the OLD chart: vcluster 0.37.9, the old ExternalSecret"
install_platform "$work/old-values.yaml"
apply_es "$work/old-es.yaml"
wait_token
H0="$(host_hash)"; C0="$(child_hash)"
[ "$H0" = "$C0" ] && [ -n "$H0" ] || die "host and child token hashes differ before the change"
[ -z "$(host_ann)" ] && [ -z "$(child_ann)" ] || die "control: the old chart already annotates the Secret"
L0="$(host_labels)"; CL0="$(child_labels)"; HA0="$(host_annotation_keys)"; CA0="$(child_annotation_keys)"; U0="$(untouched)"
pass "STEP 3: old chart: token reached the platform (host hash = child hash, not printed); host labels=$L0 annotation keys=$HA0; child labels=$CL0 annotation keys=$CA0"
echo "control-plane state before: $U0"
! incomplete || die "the control-plane state is incomplete, a comparison would prove nothing: [$U0]"

echo "STEP 4: the update: this branch's ExternalSecret and vcluster values"
apply_es "$work/new-es.yaml"
H upgrade "$name" vcluster --repo https://charts.loft.sh --version 0.37.9 -n "$ns" -f "$work/new-values.yaml" --wait --timeout 5m >/dev/null || die "the vcluster upgrade failed"
poll 60 host_ann_is github.com || die "the host Secret never got the annotation: [$(host_ann)]"
poll 90 child_ann_is github.com || die "the Secret inside the platform never got the annotation: [$(child_ann)]"
[ "$(host_keys)" = '["token"]' ] || die "the host Secret's data is not exactly [token]: $(host_keys)"
[ "$(C -n "$cns" get secret "$childsecret" -o json | python3 -I -c 'import json,sys; print(json.dumps(sorted(json.load(sys.stdin)["data"])))')" = '["token"]' ] || die "the platform's Secret data is not exactly [token]"
H1="$(host_hash)"; C1="$(child_hash)"
[ "$H1" = "$H0" ] && [ "$C1" = "$C0" ] || die "the token changed across the update (hashes differ)"
L1="$(host_labels)"; CL1="$(child_labels)"
python3 -I - "$L0" "$L1" "$CL0" "$CL1" <<'PY' || die "a label that arrived before no longer arrives"
import sys, json
l0, l1, c0, c1 = (json.loads(a) for a in sys.argv[1:])
miss = {k: v for k, v in l0.items() if l1.get(k) != v}
cmiss = {k: v for k, v in c0.items() if c1.get(k) != v}
assert not miss, ("host labels lost or changed", miss)
assert not cmiss, ("child labels lost or changed", cmiss)
PY
HA1="$(host_annotation_keys)"; CA1="$(child_annotation_keys)"
echo "annotation keys on the host copy: before=$HA0 after=$HA1"
echo "annotation keys inside the platform: before=$CA0 after=$CA1"
U1="$(untouched)"; echo "control-plane state after:  $U1"
[ "$U0" = "$U1" ] || die "the control plane changed: before=[$U0] after=[$U1]"
pass "STEP 4: both sides carry git.krateo.io/server-host=github.com; data exactly [token]; every label that arrived before still arrives; token hash unchanged on both sides; config Secret, control-plane and etcd workload generation, pod template, pod uids and restarts identical"

host_change 5
echo "all upgrade checks passed ($DATASTORE)"
