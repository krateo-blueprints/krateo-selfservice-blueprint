#!/usr/bin/env python3
"""Points generated objects at the other sign-in trigger, and reads the comparison (docs/sign-in-trigger.md).

Kyverno updates an object it generated only while the object's label generate.kyverno.io/trigger-uid is the uid of today's trigger. After a
change of `trigger` every existing object would stay as it is and never be updated again. This program changes those labels, nothing else:
  MODE=report  prints what it would change and, with COMPARE_NAMESPACE set, every difference between the two triggers. Writes nothing.
  MODE=apply   changes the six trigger labels, only where the policy name, the old trigger and the username prove ONE new trigger.
Before its first write it waits until the admission policy that limits this account answers (rule_in_force); if that doesn't happen, nothing is changed.
It never deletes. Every patch carries the uid and the old label as a condition: an object that changed meanwhile is refused and reported.

THE SAME FILE stands in tenant-onboarding and user-layouts (hack/check-sign-in-trigger-copies.sh).
Exit: 0 = nothing left to explain or change by hand; 1 = something is; 2 = a read failed, so nothing is known, or the admission policy
was not in force, so nothing was changed.
"""
import hashlib, json, os, subprocess, sys, time
from decimal import Decimal

L = "generate.kyverno.io/"
FIELDS = ("name", "namespace", "uid", "kind", "group", "version")
SECRET_NS = "krateo-system"
SUFFIX = "-clientconfig"
# The admission policy's own sentence for a change that is not a label (templates/_sign-in-trigger.tpl; the copies check compares the two).
RULE_TEXT = "the relabel job changes labels only"
RULE_TIMES, RULE_PAUSE, RULE_LIMIT = 5, 2, 120
# Reasons of the Person rule that differ from the Secret rule on purpose, each with the decisions of the Secret rule it explains.
EXPLAINED = {
    "credential-expired": ("create",), "sign-in-ended": ("create",),
    "account-not-confirmed": ("update",), "is-active": ("create", "update"), "area-being-deleted": ("update",),
}


class ReadFailed(Exception):
    pass


def kubectl(*args, stdin=None):
    return subprocess.run(["kubectl", *args], input=stdin, capture_output=True, text=True, timeout=120)


def items(*args):
    r = kubectl("get", *args, "-o", "json")
    if r.returncode:
        raise ReadFailed("get %s: %s" % (" ".join(args), r.stderr.strip()[:300]))
    return json.loads(r.stdout)["items"]


def secret_uid(name):
    """The uid of a session Secret, None when there is none. Only the metadata's uid is asked for."""
    r = kubectl("get", "secret", name, "-n", SECRET_NS, "--ignore-not-found", "-o", "jsonpath={.metadata.uid}")
    if r.returncode:
        raise ReadFailed("get secret %s: %s" % (name, r.stderr.strip()[:300]))
    return r.stdout.strip() or None


def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()


def quantity(q):
    units = {"m": Decimal("0.001"), "k": 10**3, "M": 10**6, "G": 10**9, "T": 10**12, "Ki": 2**10, "Mi": 2**20, "Gi": 2**30, "Ti": 2**40}
    for u in sorted(units, key=len, reverse=True):
        if q.endswith(u):
            return Decimal(q[:-len(u)]) * units[u]
    return Decimal(q)


def read_people(ns):
    """(username -> its Person objects, names of those the policies never see). A Reserved one is a held name, not a person who signed in."""
    out, unseen = {}, []
    for p in items("people.person.authn.krateo.io", "-n", ns):
        st = p.get("status") or {}
        if st.get("state") in ("Active", "Blocked"):
            out.setdefault(p["spec"]["username"], []).append(p)
            # A retired one names no principal any more.
            if st.get("principal", "human") == "human" and not (p["metadata"].get("labels") or {}).get("authn.krateo.io/username-label"):
                unseen.append(p["metadata"]["name"])
    return out, unseen


def target_of(o):
    """kubectl's words for one object: kind.group, name, -n namespace."""
    m, group = o["metadata"], o["apiVersion"].split("/")[0] if "/" in o["apiVersion"] else ""
    return [o["kind"].lower() + ("." + group if group else ""), m["name"]] + (["-n", m["namespace"]] if m.get("namespace") else [])


def rule_in_force(o):
    """True once the admission policy has refused, RULE_TIMES in a row, a dry run that changes an annotation of o. Helm creates the policy after
    this Job, and each API server starts to apply it at its own time. Any other answer starts the count again, until RULE_LIMIT seconds are over."""
    end, hits, said = time.monotonic() + RULE_LIMIT, 0, ""
    while True:
        r = kubectl("patch", *target_of(o), "--type=merge", "--dry-run=server", "-o", "name",
                    "-p", json.dumps({"metadata": {"annotations": {"krateo.io/relabel-self-check": str(time.time())}}}))
        refused = r.returncode != 0 and RULE_TEXT in r.stderr
        hits = hits + 1 if refused else 0
        if hits >= RULE_TIMES:
            return True
        if not refused:
            said = "the dry run was accepted" if r.returncode == 0 else r.stderr.strip()[:300]
        if time.monotonic() >= end:
            print("THE ADMISSION POLICY IS NOT IN FORCE after %d s (%s): nothing was changed" % (RULE_LIMIT, said or "too few answers"))
            return False
        time.sleep(RULE_PAUSE)


def wanted(target, user, people):
    """(labels, None) for the one new trigger of this username, or (None, why not)."""
    if target == "person":
        found = people.get(user, [])
        if len(found) != 1:
            return None, "no Person object of this username" if not found else "more than one Person object of this username"
        m = found[0]["metadata"]
        return dict(zip(FIELDS, (m["name"], m["namespace"], m["uid"], "Person", "person.authn.krateo.io", "v1alpha1"))), None
    uid = secret_uid(user + SUFFIX)
    if not uid:
        return None, "no session Secret of this username"
    if len(user + SUFFIX) > 63:
        return None, "the username is too long for the Secret trigger"
    return dict(zip(FIELDS, (user + SUFFIX, SECRET_NS, uid, "Secret", "", "v1"))), None


def was_triggered_by(labels, user, people_ns):
    """Does the present trigger label name this very username, by either trigger?"""
    kind, name, ns = (labels.get(L + "trigger-" + f, "") for f in ("kind", "name", "namespace"))
    if kind == "Secret":
        return ns == SECRET_NS and name == user + SUFFIX
    return kind == "Person" and name == "person-" + sha(user)[:16] and (not people_ns or ns == people_ns)


def onboarding_objects(policies, people):
    """(object, username or None) of every tenant namespace the policy made, and of what it made inside."""
    sel = "app.kubernetes.io/managed-by=kyverno,%spolicy-name in (%s)" % (L, ",".join(policies))
    owner = {}
    for n in items("namespaces", "-l", sel):
        owner[n["metadata"]["name"]] = (n["metadata"].get("annotations") or {}).get("krateo.io/tenant-username")
        yield n, owner[n["metadata"]["name"]]
    for kind in ("roles.rbac.authorization.k8s.io", "rolebindings.rbac.authorization.k8s.io", "limitranges", "resourcequotas"):
        for o in items(kind, "-A", "-l", sel):
            yield o, owner.get(o["metadata"]["namespace"])


def layout_objects(policies, people):
    """(object, username or None) of every layout object. The username stands on the ConfigMap; the others share its name."""
    ns = os.environ["LAYOUTS_NAMESPACE"]
    sel = "app.kubernetes.io/managed-by=kyverno,%spolicy-name in (%s)" % (L, ",".join(policies))
    owner = {}
    for c in items("configmaps", "-n", ns, "-l", sel):
        user = (c["metadata"].get("annotations") or {}).get("krateo.io/layout-username")
        if user and c["metadata"]["name"] == "dashboard-" + sha(user)[:16]:
            owner[c["metadata"]["name"]] = user
        yield c, owner.get(c["metadata"]["name"])
    for kind in ("roles.rbac.authorization.k8s.io", "rolebindings.rbac.authorization.k8s.io"):
        for o in items(kind, "-n", ns, "-l", sel):
            yield o, owner.get(o["metadata"]["name"])


def relabel(mode, target, objects, people, people_ns):
    """The number of objects left or failed, None when the admission policy is not in force."""
    count = {"already": 0, "changed": 0, "left": 0, "failed": 0}
    checked = False
    for o, user in objects:
        m = o["metadata"]
        where = "%s %s%s" % (o["kind"], m["namespace"] + "/" if m.get("namespace") else "", m["name"])
        labels = m.get("labels") or {}
        if not user:
            why, want = "no username on it", None
        elif not was_triggered_by(labels, user, people_ns):
            why, want = "its trigger label does not name this username", None
        else:
            want, why = wanted(target, user, people)
        if why:
            count["left"] += 1
            print("LEFT %s: %s" % (where, why))
            continue
        want = {L + "trigger-" + k: v for k, v in want.items()}
        if all(labels.get(k, "") == v for k, v in want.items()):
            count["already"] += 1
            continue
        if mode == "apply":
            if not checked and not rule_in_force(o):
                return None
            checked = True
            path = "/metadata/labels/%s"
            patch = [{"op": "test", "path": "/metadata/uid", "value": m["uid"]},
                     {"op": "test", "path": path % (L + "trigger-uid").replace("/", "~1"), "value": labels[L + "trigger-uid"]}]
            patch += [{"op": "add", "path": path % k.replace("/", "~1"), "value": v} for k, v in sorted(want.items())]
            r = kubectl("patch", *target_of(o), "--type=json", "-p", json.dumps(patch), "-o", "name")
            if r.returncode:
                count["failed"] += 1
                print("FAILED %s: %s" % (where, r.stderr.strip()[:300]))
                continue
        count["changed"] += 1
        print("%s %s" % ("CHANGED" if mode == "apply" else "WOULD CHANGE", where))
    print("relabel towards %s: %d already, %d %s, %d left, %d failed" % (
        target, count["already"], count["changed"], "changed" if mode == "apply" else "to change", count["left"], count["failed"]))
    return count["left"] + count["failed"]


def differences(s, p):
    """(explained, unexplained) for one person: what the Secret rule and the Person rule recorded."""
    if p is None:
        return [], ["no record of the Person rule"]
    if s is None:
        if p["decision"] == "nothing":
            return [], []
        if int(p["nameLength"]) > 63 - len(SUFFIX):
            return ["the username is too long for the Secret trigger"], []
        return [], ["no record of the Secret rule, the Person rule says %s" % p["decision"]]
    if s["decision"] != p["decision"]:
        if p["decision"] == "nothing" and s["decision"] in EXPLAINED.get(p["reason"], ()):
            return ["%s: the Secret rule says %s" % (p["reason"], s["decision"])], []
        return [], ["the Secret rule says %s (%s), the Person rule says %s (%s)" % (
            s["decision"], s["reason"] or "-", p["decision"], p["reason"] or "-")]
    if s["decision"] == "nothing":
        return [], []
    return [], [k for k in sorted(set(s) | set(p)) if k not in ("reason",) and s.get(k) != p.get(k)]


def live_differences(rec, live):
    """The area as it is, against the record of today's rule that says it is up to date."""
    if rec["decision"] != "update":
        return []
    if rec["area"] not in live["namespaces"]:
        return ["the record says update, the namespace does not exist"]
    out = []
    role = live["roles"].get(rec["area"])
    if role is None or sha(json.dumps(role, sort_keys=True, separators=(",", ":"), ensure_ascii=False)) != rec["rulesSum"]:
        out.append("the Role in the namespace is not the one the rule writes")
    quota = live["quotas"].get(rec["area"])
    if quota is None or {k: quantity(v) for k, v in quota.items()} != {k: quantity(v) for k, v in json.loads(rec["quota"]).items()}:
        out.append("the quota in the namespace is not the one the rule writes")
    return out


def compare(ns, areas):
    recs = {"secret": {}, "person": {}}
    for c in items("configmaps", "-n", ns, "-l", "krateo.io/trigger-compare"):
        source, _, key = c["metadata"]["name"].partition("-")
        if source in recs:
            recs[source][key] = c.get("data") or {}
    if not recs["secret"] or not recs["person"]:
        print("compare: %d records of the Secret rule, %d of the Person rule: nothing was compared" % (len(recs["secret"]), len(recs["person"])))
        return 1
    live = None
    if areas:
        live = {"namespaces": {n["metadata"]["name"] for n in items("namespaces")},
                "roles": {r["metadata"]["namespace"]: r.get("rules") or [] for r in items("roles.rbac.authorization.k8s.io", "-A")
                          if r["metadata"]["name"] == "tenant-composition-role"},
                "quotas": {q["metadata"]["namespace"]: q["spec"].get("hard") or {} for q in items("resourcequotas", "-A")
                           if q["metadata"]["name"] == "tenant-quota"}}
    same = explained = unexplained = 0
    for key in sorted(set(recs["secret"]) | set(recs["person"])):
        s, p = recs["secret"].get(key), recs["person"].get(key)
        ok, bad = differences(s, p)
        if live and s:
            bad = bad + live_differences(s, live)
        name = (s or p).get("area") or key
        for t in ok:
            print("EXPLAINED %s: %s" % (name, t))
        for t in bad:
            print("DIFFERENT %s: %s" % (name, t))
        same, explained, unexplained = same + (not ok and not bad), explained + (bool(ok) and not bad), unexplained + bool(bad)
    print("compare: %d the same, %d explained, %d UNEXPLAINED" % (same, explained, unexplained))
    return unexplained


def main():
    mode, target, what = os.environ["MODE"], os.environ["TARGET"], os.environ["OBJECTS"]
    people_ns, compare_ns = os.environ.get("PEOPLE_NAMESPACE", ""), os.environ.get("COMPARE_NAMESPACE", "")
    if mode not in ("report", "apply") or target not in ("person", "secret") or what not in ("areas", "layouts"):
        print("MODE, TARGET or OBJECTS is not one of the known words")
        return 2
    policies = os.environ["POLICIES"].split(",")
    try:
        people, unseen = read_people(people_ns) if target == "person" else ({}, [])
        if target == "person" and not people:
            print("no Person object of anybody who signed in was found in %s: nothing was changed" % people_ns)
            return 2
        # The whole list first: a read that fails half way must not leave half of the objects changed.
        objects = list((onboarding_objects if what == "areas" else layout_objects)(policies, people))
        for name in unseen:
            print("NO LABEL %s: this Person object has no label authn.krateo.io/username-label, so the policies never see it" % name)
        todo = relabel(mode, target, objects, people, people_ns)
        if todo is None:
            return 2
        todo += len(unseen)
        if compare_ns and mode == "report":
            todo += compare(compare_ns, what == "areas")
    except ReadFailed as e:
        print("READ FAILED, the result is unknown: %s" % e)
        return 2
    return 1 if todo else 0


if __name__ == "__main__":
    sys.exit(main())
