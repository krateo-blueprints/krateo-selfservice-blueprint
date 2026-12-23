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
recorded. A database is a Service named in DATABASES (it is no MCP server, so nothing in a render names it).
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
DATABASES = {"kagent": ["kagent-postgresql"]}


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
                m = re.match(r"^https?://([a-z0-9-]+)\.[a-z0-9.-]+?:(\d+)(/.*)?$", d["spec"]["url"])
                if not m or m.group(1) not in svcs:
                    continue   # an external server (another host): nothing in the child to select
                svc = svcs[m.group(1)]
                found.append(("mcp", svc["metadata"]["name"], svc["spec"]["selector"], int(m.group(2))))
            for dbname in DATABASES.get(name, []):
                svc = svcs[dbname]
                found.append(("database", dbname, svc["spec"]["selector"], svc["spec"]["ports"][0]["port"]))
            if not found and not DATABASES.get(name):
                raise SystemExit(f"{name}: no in-cluster tool server found in its render")
            for kind, svcname, sel, port in found:
                out["servers"].append({"component": name, "kind": kind, "service": svcname, "port": port,
                                       "podLabels": dict(sorted(workload_for(docs, sel).items()))})
    hdr = ("# Generated by hack/gen-assistants-tool-servers.py (local, authenticated git): do not edit by hand.\n"
           "# Every tool server and database the assistants' components bring, with the pod labels and the port a caller uses, as the\n"
           "# child installer's pinned charts render them. hack/check-assistants-tool-servers.sh holds it to the pins and the rules to it.\n")
    open("chart/ci/assistants-tool-servers.yaml", "w").write(hdr + yaml.safe_dump(out, sort_keys=False))


main()
