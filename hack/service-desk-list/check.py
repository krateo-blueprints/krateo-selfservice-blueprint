#!/usr/bin/env python3
"""Helper of hack/check-service-desk-list.sh.

  check.py floor CHART VERSION     write VERSION as the first inner installer that accepts the list's settings into a COPY of the chart
  check.py readers TESTS OUT       write the suite that pins who reads the list: the platforms of existing suites, the list switched on
  check.py plant NAME CHART PROFILE   plant one fault into the copies; prints the test that must turn red
  check.py names                   the faults
"""
import json, pathlib, re, sys

# Who reads the list today, on the platforms of these suites (chart/tests). The groups come from selfservice-krateo.customerAdminGroups.
# That helper names the group of ALL members of a customer: right while every member is an administrator. A change here means that
# other people read every request of the organization: decide it, do not only adjust the expectation.
READERS = {
    "admin_groups_default_test.yaml": ["admins"],
    "admin_groups_set_test.yaml": ["admins", "/admins"],
    "child_group_claim_default_test.yaml": ["admins", "child:alpha.dev:member"],
    "child_group_claim_dual_form_test.yaml": ["admins", "child:alpha.dev:member", "/child:alpha.dev:member"],
    "admin_group_bare_test.yaml": ["admins", "child:alpha.dev:member", "child:alpha.dev:admin"],
    "child_tenancy_on_test.yaml": ["admins", "child:alpha.dev:member"],
}
ORG = "define \"selfservice-krateo.deskOrganization\""
PROFILE = "templates/_profile.tpl"
VC = "templates/vcluster.yaml"
# name: (file, text the fault is searched after, old, new, the test that must turn red)
FAULTS = {
    "entry-any-namespace": (PROFILE, ORG, "(eq (toString $e.namespace) $.Release.Namespace)", "true", "same name, other namespace: not this platform's entry"),
    "entry-any-name": (PROFILE, ORG, "(eq (toString $e.name) $cluster)", "true", "same namespace, other name: not this platform's entry"),
    "entry-first-of-two": (PROFILE, ORG, "if gt (len $own) 1", "if gt (len $own) 9", "two entries for this platform"),
    "number-unchecked": (PROFILE, ORG, "if not (and (or (kindIs", "if and false (and (or (kindIs", "a number written as text"),
    "no-entry-accepted": (VC, "", "if not $sdOrgId", "if false", "no list of organizations at all"),
    "old-installer-accepted": (VC, "", "(semver $minInstallerDeskList)) 0", "(semver $minInstallerDeskList)) -5", "an inner installer just below the first that accepts it"),
    "kind-not-awaited": (VC, "", "if $sdList -}}{{- $serviceDeskComponent", "if false -}}{{- $serviceDeskComponent", "zendesk-organisations waits for the kind of the list too"),
    "on-by-default": (VC, "", '$sdList := eq (toString $sd.list) "true"', "$sdList := true", "off: nothing of it, with the same profile"),
    "requesters-read-it": (VC, "", '$sdOrgId (include "selfservice-krateo.customerAdminGroups" $)', "$sdOrgId ($sdGroups | toJson)", "requesterGroups of the order does not decide who reads the list"),
    "helper-loses-a-group": ("templates/_helpers.tpl", 'define "selfservice-krateo.customerAdminGroups"', "concat $groups ($sso.adminClaimGroups | default list)", "$groups", "readers: admin_group_bare_test.yaml"),
    "helper-gains-a-group": ("templates/_helpers.tpl", 'define "selfservice-krateo.customerAdminGroups"', "($sso.claimGroups | default list)", "(concat ($sso.claimGroups | default list) ($sso.tenantClaimGroups | default list))", "readers: child_tenancy_on_test.yaml"),
}
# the same for the schema of the profile: (key, rule removed, the test of child-platform-profile/tests that must turn red)
SCHEMA_FAULTS = {
    "schema-namespace-free-text": ("namespace", "pattern", "refuses a namespace of several lines in organizations"),
    "schema-name-free-text": ("name", "pattern", "refuses a cluster name of several lines in organizations"),
    "schema-number-zero": ("organizationId", "minimum", "refuses organization number 0"),
    "schema-number-text": ("organizationId", "type", "refuses an organization number written as text"),
}


def replace(path, after, old, new):
    text = path.read_text()
    at = text.index(after)
    n = text[at:].count(old)
    if after and n > 1:  # the first one after the anchor
        n = 1
    if n != 1:
        sys.exit(f"{path}: expected one {old!r}, found {n}")
    path.write_text(text[:at] + text[at:].replace(old, new, 1))


mode = sys.argv[1]
if mode == "names":
    print("\n".join([*FAULTS, *SCHEMA_FAULTS]))
elif mode == "floor":
    p = pathlib.Path(sys.argv[2]) / PROFILE
    text, n = re.subn(r'(define "selfservice-krateo\.deskListMinInstaller" -\}\}\{\{- )"[^"]*"', lambda m: m.group(1) + json.dumps(sys.argv[3]), p.read_text())
    if n != 1:
        sys.exit("selfservice-krateo.deskListMinInstaller is not one text in one place")
    p.write_text(text)
elif mode == "readers":
    import yaml  # needed by this mode alone
    out = []
    for name, groups in READERS.items():
        suite = next(d for d in yaml.safe_load_all((pathlib.Path(sys.argv[2]) / name).read_text()) if d)
        suite["suite"] = "who reads the list, on the platform of " + name
        suite["set"]["childKrateo.serviceDesk.list"] = True
        suite["profile"].update({"childKrateo.installer.version": "0.3.2000", "childKrateo.serviceDesk.platform.organizations": [
            {"namespace": suite["release"]["namespace"], "name": suite["set"]["instanceName"], "organizationId": 7001}]})
        suite["tests"] = [{"it": "readers: " + name, "template": VC, "documentSelector": {"path": "kind", "value": "Vcluster"}, "asserts": [
            {"matchRegex": {"path": 'spec.experimental.deploy.vcluster.helm[?(@.release.name == "installer")].values',
                            "pattern": "\n      organizationId: 7001\n      listReaderGroups: " + re.escape(json.dumps(groups, separators=(",", ":"))) + "\n"}}]}]
        out.append(suite)
    pathlib.Path(sys.argv[3]).write_text(yaml.safe_dump_all(out, sort_keys=False, width=10**6))
elif mode == "plant":
    name, chart, profile = sys.argv[2], pathlib.Path(sys.argv[3]), pathlib.Path(sys.argv[4])
    if name in FAULTS:
        f, after, old, new, test = FAULTS[name]
        replace(chart / f, after, old, new)
    else:
        key, rule, test = SCHEMA_FAULTS[name]
        p = profile / "values.schema.json"
        s = json.loads(p.read_text())
        del s["properties"]["childKrateo"]["properties"]["serviceDesk"]["properties"]["platform"]["properties"]["organizations"]["items"]["properties"][key][rule]
        p.write_text(json.dumps(s))
    print(test)
