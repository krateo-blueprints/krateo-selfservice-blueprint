#!/usr/bin/env python3
"""LOCAL ONLY. Writes chart/ci/assistants-tool-servers.yaml: every tool server (and the database) that the assistants' components
bring, with the pod labels and the port a caller connects to, read from the charts the child installer pins.

The charts live in private repositories, so CI cannot render them (no credential is added to CI). This script needs an
authenticated `git` that can read github.com/krateo-agentiko, and `helm`. It reads no token itself. Run it from the
repository root after the child installer pin or a component pin moves, and commit the result:

    python3 -I hack/gen-assistants-tool-servers.py

hack/check-assistants-tool-servers.sh (CI) then holds the inventory to the pins and the rules to the inventory.

How a server is found: each component's chart is rendered with the values the child installer gives it, every RemoteMCPServer with an
in-cluster URL names a Service, the Service's selector picks the workload, and the workload's pod labels and the URL's port are
recorded. The database, the controller and the dashboard are Services named in SERVICES (no RemoteMCPServer names them); the assistants' own pods are AGENT_PODS. The script STOPS, it never skips, when a RemoteMCPServer in the cluster names a Service the chart does not render, when a component is not an MCP backend in the pins, or when the installer pins an MCP backend it does not know.
"""
import io, json, os, re, subprocess, sys, tarfile, tempfile, urllib.request
import yaml

# component -> (repository, chart directory, helm --set values the child installer gives it)
COMPONENTS = {
    "kagent": ("kagent", "charts/kagent", ["perUserRbac.enabled=true", "kagentapp.kagent-tools.enabled=false"]),
    "clickhouse-mcp-server": ("clickhouse-mcp-server", "charts/clickhouse-mcp-server", []),
    "repo-mcp-server": ("repo-mcp-server", "chart", []),
    "config-refs-mcp-server": ("config-refs-mcp-server", "chart", []),
    "agentiko-portal-mcp-server": ("agentiko-portal-mcp-server", "chart", []),
    "core-provider-agent": ("core-provider-agent", "helm/core-provider-agent", []),
    "structure-graph-mcp-server": ("structure-graph-mcp-server", "chart", []),
    "web-search-mcp-server": ("web-search-mcp-server", "chart", []),
}
# Services of a component that are not MCP servers but are ruled all the same: kind, Service name. Nothing in a render names them.
SERVICES = {"kagent": [("database", "kagent-postgresql"), ("controller", "kagent-controller"), ("ui", "kagent-ui")]}
# The pods the kagent controller creates for each assistant carry these two labels (no chart renders them: the controller makes them;
# agentgateway-policies 0.8.30 selects them by the same pair). Port: the A2A port every assistant serves on.
AGENT_PODS = {"component": "kagent", "kind": "agents", "service": "(the pods kagent creates for each assistant)", "port": 8080,
              "podLabels": {"app.kubernetes.io/managed-by": "kagent", "app.kubernetes.io/part-of": "kagent"}}
# Components that are not flagged mcpBackend in the installer's pins but whose server the gateway fronts all the same.
NOT_FLAGGED_OK = {"structure-graph-mcp-server"}


def run(*a, cwd=None):
    r = subprocess.run(a, cwd=cwd, capture_output=True, text=True)
    if r.returncode:
        raise SystemExit(f"{' '.join(a[:3])} failed: {r.stderr.strip()[:400]}")
    return r.stdout


def installer_pins():
    prof = yaml.safe_load(open("child-platform-profile/values.yaml"))
    ver = prof["childKrateo"]["installer"]["version"]
    base = "https://ghcr.io"
    tok = json.load(urllib.request.urlopen(f"{base}/token?scope=repository:krateo-platformops/charts/installer:pull"))["token"]

    def get(url, accept=None):
        req = urllib.request.Request(url, headers={"Authorization": f"Bearer {tok}", **({"Accept": accept} if accept else {})})
        return urllib.request.urlopen(req).read()

    man = json.loads(get(f"{base}/v2/krateo-platformops/charts/installer/manifests/{ver}", "application/vnd.oci.image.manifest.v1+json"))
    blob = get(f"{base}/v2/krateo-platformops/charts/installer/blobs/{man['layers'][0]['digest']}")
    with tarfile.open(fileobj=io.BytesIO(blob)) as t:
        pins = yaml.safe_load(t.extractfile("installer/files/component-pins.min.yaml"))["components"]
    return ver, {c["name"]: c for c in pins}


def render(name, version, tmp):
    repo, chart, sets = COMPONENTS[name]
    src = os.path.join(tmp, name)
    run("git", "-c", "advice.detachedHead=false", "clone", "-q", "--depth", "1", "--branch", version,
        f"https://github.com/krateo-agentiko/{repo}", src)
    cdir = os.path.join(src, chart)
    p = os.path.join(cdir, "Chart.yaml")
    text = open(p).read().replace("CHART_VERSION", "0.0.1")
    open(p, "w").write(text)
    if not os.path.isdir(os.path.join(cdir, "charts")):   # a chart that commits its dependencies is rendered as it is
        subprocess.run(["helm", "dependency", "build"], cwd=cdir, capture_output=True)
    args = ["helm", "template", name, cdir, "-n", "krateo-system"]
    for s in sets:
        args += ["--set", s]
    return [d for d in yaml.safe_load_all(run(*args)) if d]


def workload_for(docs, selector):
    for d in docs:
        if d["kind"] in ("Deployment", "StatefulSet", "DaemonSet"):
            labels = d["spec"]["template"]["metadata"].get("labels", {})
            if all(labels.get(k) == v for k, v in selector.items()):
                return labels
    raise SystemExit(f"no workload selected by {selector}")


def main():
    ver, pins = installer_pins()
    out = {"generatedFrom": {"childInstaller": ver, "components": {}}, "servers": []}
    names = sorted(set(COMPONENTS) | {n for n, c in pins.items() if c.get("mcpBackend")})
    missing = [n for n in names if n not in COMPONENTS]
    if missing:
        raise SystemExit(f"the installer pins MCP backends this script does not know: {missing}; add them to COMPONENTS")
    unflagged = [n for n in COMPONENTS if n in pins and not pins[n].get("mcpBackend") and n not in NOT_FLAGGED_OK]
    if unflagged:
        raise SystemExit(f"{unflagged} are in COMPONENTS but the installer does not pin them as mcpBackend: say why in NOT_FLAGGED_OK or remove them")
    with tempfile.TemporaryDirectory() as tmp:
        for name in sorted(COMPONENTS):
            if name not in pins:
                raise SystemExit(f"{name} is not a component of installer {ver}")
            version = str(pins[name]["version"])
            out["generatedFrom"]["components"][name] = version
            docs = render(name, version, tmp)
            svcs = {d["metadata"]["name"]: d for d in docs if d["kind"] == "Service"}
            found = []
            for d in docs:
                if d["kind"] != "RemoteMCPServer":
                    continue
                url = d["spec"]["url"]
                m = re.match(r"^https?://([a-z0-9-]+)\.krateo-system(?:\.svc[a-z.]*)?:(\d+)(/.*)?$", url)
                if not m:
                    if re.match(r"^https?://[a-z0-9-]+\.krateo-system[:/.]", url):
                        raise SystemExit(f"{name}: cannot read the in-cluster URL {url}")
                    continue   # an external server (another host): there is no pod in the child to select
                if m.group(1) not in svcs:
                    raise SystemExit(f"{name}: the RemoteMCPServer {d['metadata']['name']} points at the Service {m.group(1)}, which this chart does not render: its pod labels are in another chart; add that chart to COMPONENTS")
                svc = svcs[m.group(1)]
                found.append(("mcp", svc["metadata"]["name"], svc["spec"]["selector"], int(m.group(2))))
            for kind, svcname in SERVICES.get(name, []):
                svc = svcs[svcname]
                found.append((kind, svcname, svc["spec"]["selector"], svc["spec"]["ports"][0]["port"]))
            if not found and not SERVICES.get(name):
                raise SystemExit(f"{name}: no in-cluster tool server found in its render")
            for kind, svcname, sel, port in found:
                out["servers"].append({"component": name, "kind": kind, "service": svcname, "port": port,
                                       "podLabels": dict(sorted(workload_for(docs, sel).items()))})
    out["servers"].append(dict(AGENT_PODS))
    hdr = ("# Generated by hack/gen-assistants-tool-servers.py (local, authenticated git): do not edit by hand.\n"
           "# Every tool server and database the assistants' components bring, with the pod labels and the port a caller uses, as the\n"
           "# child installer's pinned charts render them. hack/check-assistants-tool-servers.sh holds it to the pins and the rules to it.\n")
    open("chart/ci/assistants-tool-servers.yaml", "w").write(hdr + yaml.safe_dump(out, sort_keys=False))


main()
