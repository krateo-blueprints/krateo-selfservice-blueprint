#!/usr/bin/env python3
"""Tests of tenant-onboarding/files/relabel.py with a stand-in kubectl: no cluster. The same file runs in user-layouts."""
import contextlib, copy, hashlib, importlib.util, io, json, os, types, unittest

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SPEC = importlib.util.spec_from_file_location("relabel", HERE + "/tenant-onboarding/files/relabel.py")
L = "generate.kyverno.io/"
RULE = "ValidatingAdmissionPolicy denied request: the relabel job changes labels only"


def h(u):
    return hashlib.sha256(u.encode()).hexdigest()[:16]


def secret_labels(user, uid="s-1", policy="krateo-tenant-onboarding"):
    return {"app.kubernetes.io/managed-by": "kyverno", L + "policy-name": policy, L + "trigger-name": user + "-clientconfig", L + "trigger-namespace": "krateo-system",
            L + "trigger-uid": uid, L + "trigger-kind": "Secret", L + "trigger-group": "", L + "trigger-version": "v1", "krateo.io/tenant": "true"}


def person(user, uid="p-1", state="Active"):
    return {"metadata": {"name": "person-" + h(user), "namespace": "people", "uid": uid, "labels": {"authn.krateo.io/username-label": user}}, "spec": {"username": user}, "status": {"state": state}}


class Cluster:
    """Answers get and patch from a dict kind -> objects. `refuse` makes one kind unreadable.
    `rule(n)` is the admission policy's answer to the n-th dry run ("" = accepted); None = in force from the start."""

    def __init__(self, objects, refuse=None):
        self.o, self.refuse, self.patches, self.calls, self.rule, self.dry = objects, refuse, [], [], None, 0

    def __call__(self, *a, stdin=None):
        self.calls.append(a)
        done = lambda rc, out="", err="": types.SimpleNamespace(returncode=rc, stdout=out, stderr=err)
        kind = a[1].split(".")[0]
        if a[0] == "get":
            if kind == self.refuse:
                return done(1, err="forbidden")
            if kind == "secret":
                return done(0, self.o.get("secrets", {}).get(a[2], ""))
            found = self.o.get(kind, [])
            if "-l" in a and "policy-name" in a[a.index("-l") + 1]:
                names = a[a.index("-l") + 1].split("(")[1].rstrip(")").split(",")
                found = [x for x in found if (x["metadata"].get("labels") or {}).get(L + "policy-name") in names]
            return done(0, json.dumps({"items": found}))
        if a[0] == "patch" and "--dry-run=server" in a:
            self.dry += 1
            say = self.rule(self.dry) if self.rule else RULE
            return done(1, err=say) if say else done(0, a[2])
        if a[0] == "patch":
            obj = next(x for k in self.o.values() if isinstance(k, list) for x in k if x["metadata"]["name"] == a[2] and x["kind"].lower() == kind)
            for op in json.loads(a[a.index("-p") + 1]):
                *parents, last = [p.replace("~1", "/") for p in op["path"].split("/")[1:]]
                at = obj
                for p in parents:
                    at = at[p]
                if op["op"] == "test" and at.get(last) != op["value"]:
                    return done(1, err="test failed")
                if op["op"] == "add":
                    at[last] = op["value"]
            self.patches.append(a[2])
            return done(0, a[2])
        raise AssertionError("a verb this program must never use: %s" % a[0])


def area(user, **kw):
    ns = "tenant-" + user
    lab = lambda: secret_labels(user, **kw)
    return {"namespaces": [{"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": ns, "uid": "n-" + user, "labels": lab(), "annotations": {"krateo.io/tenant-username": user}}}],
            "roles": [{"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "Role", "metadata": {"name": "tenant-composition-role", "namespace": ns, "uid": "r-" + user, "labels": lab()}, "rules": [{"verbs": ["get"]}]}],
            "resourcequotas": [{"apiVersion": "v1", "kind": "ResourceQuota", "metadata": {"name": "tenant-quota", "namespace": ns, "uid": "q-" + user, "labels": lab()}, "spec": {"hard": {"requests.cpu": "16750m", "pods": "121"}}}]}


def record(source, user, decision="update", reason="", **data):
    d = {"area": "tenant-" + user, "nameLength": str(len(user)), "decision": decision, "reason": reason, "account": "", "objectsSum": "x",
         "rulesSum": hashlib.sha256(b'[{"verbs":["get"]}]').hexdigest(), "quota": '{"pods":"121","requests.cpu":"16750m"}'}
    d.update(data)
    return {"metadata": {"name": "%s-%s" % (source, h(user))}, "data": d}


class Relabel(unittest.TestCase):
    def run_it(self, objects, refuse=None, rule=None, **env):
        mod = importlib.util.module_from_spec(SPEC)
        SPEC.loader.exec_module(mod)
        cluster = Cluster(objects, refuse)
        mod.kubectl = cluster
        cluster.rule = rule
        clock = [0.0]
        mod.time = types.SimpleNamespace(monotonic=lambda: clock[0], time=lambda: clock[0], sleep=lambda s: clock.__setitem__(0, clock[0] + s))
        os.environ.update({"MODE": "apply", "TARGET": "person", "OBJECTS": "areas", "POLICIES": "krateo-tenant-onboarding", "PEOPLE_NAMESPACE": "people",
                           "COMPARE_NAMESPACE": "", "LAYOUTS_NAMESPACE": "layouts", **env})
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = mod.main()
        return rc, out.getvalue(), cluster

    def test_apply_changes_the_trigger_labels_and_nothing_else(self):
        o = {**area("alice"), "people": [person("alice")]}
        before = copy.deepcopy(o)
        rc, out, c = self.run_it(o)
        self.assertEqual((rc, len(c.patches)), (0, 3), out)
        for kind in ("namespaces", "roles", "resourcequotas"):
            a, b = o[kind][0], before[kind][0]
            want = dict(b["metadata"]["labels"], **{L + "trigger-name": "person-" + h("alice"), L + "trigger-namespace": "people", L + "trigger-uid": "p-1",
                        L + "trigger-kind": "Person", L + "trigger-group": "person.authn.krateo.io", L + "trigger-version": "v1alpha1"})
            self.assertEqual(a["metadata"]["labels"], want)
            b["metadata"]["labels"] = want
            self.assertEqual(a, b)

    def test_without_the_rule_nothing_is_changed(self):
        for name, rule in (("accepted", lambda n: ""), ("another reason", lambda n: "forbidden: User cannot patch"), ("only now and then", lambda n: RULE if n % 5 else "")):
            rc, out, c = self.run_it({**area("alice"), "people": [person("alice")]}, rule=rule)
            self.assertEqual((rc, c.patches), (2, []), name + out)
            self.assertIn("NOT IN FORCE", out)

    def test_a_late_rule_is_waited_for(self):
        rc, out, c = self.run_it({**area("alice"), "people": [person("alice")]}, rule=lambda n: RULE if n > 20 else "")
        self.assertEqual((rc, c.dry, len(c.patches)), (0, 25, 3), out)

    def test_the_rule_is_asked_before_the_first_write_only_when_there_is_one(self):
        o = {**area("alice"), "people": [person("alice")]}
        _, _, c = self.run_it(o)
        first = [a[0] for a in c.calls if a[0] == "patch"].index("patch")
        patches = [("--dry-run=server" in a) for a in c.calls if a[0] == "patch"]
        self.assertEqual((first, patches), (0, [True] * 5 + [False] * 3))
        self.assertEqual(self.run_it(o)[2].dry, 0)
        self.assertEqual(self.run_it({**area("bob"), "people": [person("bob")]}, MODE="report")[2].dry, 0)

    def test_a_person_without_the_label_is_named(self):
        bare = lambda st: {"metadata": {"name": "person-bare", "namespace": "people", "uid": "p", "labels": {}}, "spec": {"username": "carol"}, "status": st}
        for st, n in (({"state": "Active", "principal": "human"}, 1), ({"state": "Blocked", "retiredAt": "2026-12-31T10:00:00Z"}, 1),
                      ({"state": "Active", "principal": "service"}, 0), ({"state": "Reserved"}, 0)):
            rc, out, _ = self.run_it({**area("alice"), "people": [person("alice"), bare(st)]}, MODE="report")
            self.assertEqual(out.count("NO LABEL person-bare"), n, out)
            self.assertEqual(rc, n, out)

    def test_a_second_run_changes_nothing(self):
        o = {**area("alice"), "people": [person("alice")]}
        self.run_it(o)
        rc, out, c = self.run_it(o)
        self.assertEqual((rc, c.patches), (0, []), out)
        self.assertIn("3 already", out)

    def test_there_and_back(self):
        o = {**area("alice"), "people": [person("alice")], "secrets": {"alice-clientconfig": "s-1"}}
        before = copy.deepcopy(o)
        self.run_it(o)
        self.assertNotEqual(o, before)
        rc, out, _ = self.run_it(o, TARGET="secret")
        self.assertEqual(rc, 0, out)
        self.assertEqual(o, before)

    def test_report_writes_nothing(self):
        rc, out, c = self.run_it({**area("alice"), "people": [person("alice")]}, MODE="report")
        self.assertEqual((rc, c.patches), (0, []), out)
        self.assertIn("3 to change", out)

    def test_what_is_not_proven_is_left_and_named(self):
        other = area("bob")
        other["namespaces"][0]["metadata"]["labels"][L + "trigger-name"] = "carol-clientconfig"
        for o, text in (({**area("alice"), "people": [person("zoe")]}, "no Person object of this username"),
                        ({**area("alice"), "people": [person("alice"), person("alice", "p-2")]}, "more than one Person"),
                        ({**area("alice"), "people": [person("alice", state="Reserved"), person("zoe")]}, "no Person object of this username"),
                        ({**other, "people": [person("bob")]}, "does not name this username")):
            rc, out, _ = self.run_it(o)
            self.assertEqual(rc, 1, out)
            self.assertIn(text, out)

    def test_another_policys_objects_are_not_looked_at(self):
        rc, out, c = self.run_it({**area("alice", policy="another"), "people": [person("alice")]})
        self.assertEqual((rc, c.patches), (0, []), out)

    def test_a_failed_read_changes_nothing(self):
        for kind in ("people", "namespaces", "roles", "resourcequotas"):
            rc, out, c = self.run_it({**area("alice"), "people": [person("alice")]}, refuse=kind)
            self.assertEqual((rc, c.patches), (2, []), kind + out)

    def test_nobody_found_is_not_success(self):
        self.assertEqual(self.run_it({**area("alice"), "people": []})[0], 2)

    def test_layouts(self):
        n = "dashboard-" + h("alice")
        lab = lambda p: secret_labels("alice", policy=p)
        o = {"people": [person("alice")],
             "configmaps": [{"apiVersion": "v1", "kind": "ConfigMap", "data": {"layout": "mine"}, "metadata": {"name": n, "namespace": "layouts", "uid": "c", "labels": lab("krateo-user-layouts"), "annotations": {"krateo.io/layout-username": "alice"}}}],
             "roles": [{"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "Role", "metadata": {"name": n, "namespace": "layouts", "uid": "r", "labels": lab("krateo-user-layouts-grant")}}]}
        rc, out, c = self.run_it(o, OBJECTS="layouts", POLICIES="krateo-user-layouts,krateo-user-layouts-grant")
        self.assertEqual((rc, c.patches), (0, [n, n]), out)
        self.assertEqual(o["configmaps"][0]["data"], {"layout": "mine"})

    def compare(self, *records):
        return self.run_it({**area("alice"), "people": [person("alice")], "configmaps": list(records)}, MODE="report", COMPARE_NAMESPACE="cmp")

    def test_compare_the_same(self):
        rc, out, _ = self.compare(record("secret", "alice"), record("person", "alice"))
        self.assertEqual(rc, 0, out)
        self.assertIn("1 the same, 0 explained, 0 UNEXPLAINED", out)

    def test_compare_explained(self):
        rc, out, _ = self.compare(record("secret", "alice"), record("person", "alice"), record("secret", "bob", "create"), record("person", "bob", "nothing", "credential-expired"))
        self.assertEqual(rc, 0, out)
        self.assertIn("1 explained", out)

    def test_compare_finds_every_planted_difference(self):
        a = record("secret", "alice"), record("person", "alice")
        for extra, text in (((record("secret", "bob", "create"),), "no record of the Person rule"),
                            ((record("person", "bob", "create"),), "no record of the Secret rule"),
                            ((record("secret", "bob", "create"), record("person", "bob", "nothing", "account-missing")), "the Person rule says nothing"),
                            ((record("secret", "bob", "create"), record("person", "bob", "nothing", "is-tenant")), "the Person rule says nothing"),
                            ((record("secret", "bob", "create"), record("person", "bob", "create", account="other")), "account"),
                            ((record("secret", "bob", "create"), record("person", "bob", "create", objectsSum="y")), "objectsSum")):
            rc, out, _ = self.compare(*a, *extra)
            self.assertEqual(rc, 1, out)
            self.assertIn(text, out)
            self.assertIn("1 UNEXPLAINED", out)

    def test_compare_looks_at_the_area_itself(self):
        for change, text in (({"quota": '{"pods":"122","requests.cpu":"16750m"}'}, "the quota in the namespace"), ({"rulesSum": "z"}, "the Role in the namespace")):
            rc, out, _ = self.compare(record("secret", "alice", **change), record("person", "alice", **change))
            self.assertEqual(rc, 1, out)
            self.assertIn(text, out)

    def test_an_empty_comparison_is_not_success(self):
        rc, out, _ = self.compare()
        self.assertEqual(rc, 1, out)
        self.assertIn("nothing was compared", out)


if __name__ == "__main__":
    unittest.main()
