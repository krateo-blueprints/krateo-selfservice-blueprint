#!/usr/bin/env bash
# Live check, on a throw-away kind cluster this script creates and deletes (trap), that the Git token's Secret names the server it is for, on the
# chart of this checkout.
# Run by .github/workflows/git-provider-token-kind.yaml (or by hand on a machine with kind, helm, kubectl, docker, python3 with PyYAML).
#
# What is real: External Secrets Operator 2.14.0 (the version the platform pins) with its CRDs and controllers; a REAL vcluster 0.37.9 (loft chart)
# installed with the Vcluster CR spec rendered by this chart (helm template --dry-run=server, so every lookup reads the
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
#   2  the customer chart's ExternalSecret writes the annotation and its own labels through target.template, and only the key `token`
#   3  a platform on this chart: the host copy and the Secret INSIDE the platform carry the annotation and the labels; data is exactly `token`
#   4  the host changes (platform key and serverHost set to two hosts): the annotation follows on both sides; the Vcluster spec, the control plane,
#      etcd and the token hash stay the same
# The upgrade from a chart without the annotation is a different script, hack/kind-git-server-host-upgrade.sh.
source "$(dirname "$0")/lib-git-server-host.sh"

[ -f "$root/chart/ci/render-values.yaml" ] || die "chart/ci missing"
start_cluster
step1

echo "STEP 2: render the customer chart against the cluster"
cp -R "$root/chart" "$work/newchart"; render "$work/newchart" "$work/new-render.yaml"
extract "$work/new-render.yaml" "$work/new-values.yaml" "$work/new-es.yaml" "$work/new-spec.yaml"
python3 -I - "$work" <<'PY' || die "the ExternalSecret of this chart does not write the annotation as expected"
import sys, yaml
es = yaml.safe_load(open(sys.argv[1] + "/new-es.yaml"))
meta = es["spec"]["target"].get("template", {}).get("metadata", {})
assert meta.get("annotations") == {"git.krateo.io/server-host": "github.com"}, ("template annotations", meta.get("annotations"))
assert meta.get("labels") == es["metadata"]["labels"], "the template does not repeat the ExternalSecret's labels"
assert es["spec"]["data"] == [{"secretKey": "token", "remoteRef": {"key": "git-token", "property": "token"}}], es["spec"]["data"]
PY
pass "STEP 2: target.template writes git.krateo.io/server-host=github.com and the ExternalSecret's labels; the data is the key token alone"

echo "STEP 3: a platform on this chart: vcluster 0.37.9"
install_platform "$work/new-values.yaml"
apply_es "$work/new-es.yaml"
wait_token
poll 60 host_ann_is github.com || die "the host Secret never got the annotation: [$(host_ann)]"
poll 90 child_ann_is github.com || die "the Secret inside the platform never got the annotation: [$(child_ann)]"
[ "$(host_keys)" = '["token"]' ] || die "the host Secret's data is not exactly [token]: $(host_keys)"
[ "$(C -n "$cns" get secret "$childsecret" -o json | python3 -I -c 'import json,sys; print(json.dumps(sorted(json.load(sys.stdin)["data"])))')" = '["token"]' ] || die "the platform's Secret data is not exactly [token]"
H0="$(host_hash)"; C0="$(child_hash)"
[ "$H0" = "$C0" ] && [ -n "$H0" ] || die "host and child token hashes differ"
python3 -I - "$work/new-es.yaml" "$(host_labels)" <<'PY' || die "a label of the ExternalSecret is not on the host Secret"
import sys, json, yaml
want, got = yaml.safe_load(open(sys.argv[1]))["metadata"]["labels"], json.loads(sys.argv[2])
miss = {k: v for k, v in want.items() if got.get(k) != v}
assert want and not miss, ("missing or changed", miss)
PY
echo "labels on the host copy: $(host_labels); inside the platform: $(child_labels)"
U0="$(untouched)"; echo "control-plane state: $U0"
! incomplete || die "the control-plane state is incomplete, a comparison would prove nothing: [$U0]"
pass "STEP 3: host copy and the Secret inside the platform carry git.krateo.io/server-host=github.com; data exactly [token]; same token hash (not printed)"

host_change 4
echo "all git-server-host checks passed ($DATASTORE)"
