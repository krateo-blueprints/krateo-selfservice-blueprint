#!/usr/bin/env python3
"""Unit tests for files/llm-credit.py: window math, the pure decision and the showback read path.
Run: python3 test_credit.py"""
import importlib.util, json, os, sys, tempfile, threading, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("credit", os.path.join(HERE, "..", "files", "llm-credit.py"))
c = importlib.util.module_from_spec(spec); spec.loader.exec_module(c)
fspec = importlib.util.spec_from_file_location("fakeshowback", os.path.join(HERE, "fake", "showback.py"))
fake = importlib.util.module_from_spec(fspec); fspec.loader.exec_module(fake)
T = c.parse_ts
ALLOW = {"trial": 7.5, "standard": 40.0}


def spender(usd, seen=None):
    def f(owner, since, until):
        if seen is not None: seen.append((owner, c.iso(since), c.iso(until)))
        return usd
    return f


class Windows(unittest.TestCase):
    def w(self, signup, now):
        s, e = c.anniversary_window(T(signup), T(now)); return c.iso(s), c.iso(e)

    def test_floor_and_ceil_to_the_ledger_boundary(self):
        self.assertEqual(c.iso(c.floor5(T("2026-03-12T09:32:41Z"))), "2026-03-12T09:30:00Z")
        self.assertEqual(c.iso(c.floor5(T("2026-03-12T09:35:00Z"))), "2026-03-12T09:35:00Z")
        self.assertEqual(c.iso(c.floor5(T("2026-03-12T09:59:59Z"))), "2026-03-12T09:55:00Z")
        self.assertEqual(c.iso(c.ceil5(T("2026-03-12T09:32:00Z"))), "2026-03-12T09:35:00Z")
        self.assertEqual(c.iso(c.ceil5(T("2026-03-12T09:35:00Z"))), "2026-03-12T09:35:00Z")
        self.assertEqual(c.iso(c.ceil5(T("2026-03-12T09:35:01Z"))), "2026-03-12T09:40:00Z")
        self.assertEqual(c.iso(c.ceil5(T("2026-03-12T23:58:00Z"))), "2026-03-13T00:00:00Z")

    def test_trial_is_lifetime_from_the_signup_instant_floored(self):
        s, e = c.window_for("trial", T("2026-03-12T09:32:00Z"), T("2030-01-01T00:00:00Z"), None)
        self.assertEqual((c.iso(s), e), ("2026-03-12T09:30:00Z", None))

    def test_anniversary_keeps_the_signup_time_of_day(self):
        # signed up on the 12th at 09:32: boundaries are the 12th 09:30, the window between two of them
        self.assertEqual(self.w("2026-03-12T09:32:10Z", "2026-12-05T00:00:00Z"), ("2026-11-12T09:30:00Z", "2026-12-12T09:30:00Z"))
        self.assertEqual(self.w("2026-03-12T09:32:10Z", "2026-12-12T09:29:59Z"), ("2026-11-12T09:30:00Z", "2026-12-12T09:30:00Z"))
        self.assertEqual(self.w("2026-03-12T09:32:10Z", "2026-12-12T09:30:00Z"), ("2026-12-12T09:30:00Z", "2027-01-12T09:30:00Z"))

    def test_first_window_starts_at_the_signup_instant_floored(self):
        self.assertEqual(self.w("2026-12-01T10:02:00Z", "2026-12-05T00:00:00Z"), ("2026-12-01T10:00:00Z", "2027-01-01T10:00:00Z"))

    def test_end_of_month_clamp_never_drifts(self):
        # Jan 31 -> Feb 28 -> Mar 31 (not Mar 28)
        self.assertEqual(self.w("2026-01-31T09:32:00Z", "2026-02-15T00:00:00Z"), ("2026-01-31T09:30:00Z", "2026-02-28T09:30:00Z"))
        self.assertEqual(self.w("2026-01-31T09:32:00Z", "2026-02-28T09:30:00Z"), ("2026-02-28T09:30:00Z", "2026-03-31T09:30:00Z"))
        self.assertEqual(self.w("2026-01-31T09:32:00Z", "2026-03-10T00:00:00Z"), ("2026-02-28T09:30:00Z", "2026-03-31T09:30:00Z"))
        self.assertEqual(self.w("2026-01-31T09:32:00Z", "2026-04-30T09:29:00Z"), ("2026-03-31T09:30:00Z", "2026-04-30T09:30:00Z"))
        self.assertEqual(self.w("2026-01-30T09:32:00Z", "2026-04-29T00:00:00Z"), ("2026-03-30T09:30:00Z", "2026-04-30T09:30:00Z"))
        self.assertEqual(self.w("2026-01-29T09:32:00Z", "2026-02-28T12:00:00Z"), ("2026-02-28T09:30:00Z", "2026-03-29T09:30:00Z"))

    def test_leap_year(self):
        self.assertEqual(self.w("2027-12-31T09:32:00Z", "2028-02-10T00:00:00Z"), ("2028-01-31T09:30:00Z", "2028-02-29T09:30:00Z"))
        self.assertEqual(self.w("2027-12-31T09:32:00Z", "2028-02-29T09:30:00Z"), ("2028-02-29T09:30:00Z", "2028-03-31T09:30:00Z"))
        self.assertEqual(self.w("2028-02-29T09:32:00Z", "2029-02-28T09:30:00Z"), ("2029-02-28T09:30:00Z", "2029-03-29T09:30:00Z"))

    def test_year_boundary(self):
        self.assertEqual(self.w("2026-11-20T09:32:00Z", "2027-01-05T00:00:00Z"), ("2026-12-20T09:30:00Z", "2027-01-20T09:30:00Z"))

    def test_adjacent_windows_share_their_boundary(self):
        # the end of one window is the start of the next, computed from the same instant: nothing falls between
        # or into both, around month ends and a clamped month too
        signup = T("2026-01-31T09:32:00Z")
        for now in ("2026-02-28T09:29:59Z", "2026-02-28T09:30:00Z", "2026-03-31T09:30:00Z", "2026-05-01T00:00:00Z", "2027-01-31T09:30:00Z"):
            s, e = c.anniversary_window(signup, T(now))
            self.assertLessEqual(s, T(now)); self.assertLess(T(now), e)
            s2, e2 = c.anniversary_window(signup, e)       # the window that starts where this one ends
            self.assertEqual(s2, e)
            self.assertEqual(c.anniversary_window(signup, e - __import__("datetime").timedelta(seconds=1))[1], e)

    def test_upgrade_instant_is_ceiled_and_the_window_still_ends_at_the_anniversary(self):
        signup, now = T("2026-03-12T09:32:00Z"), T("2026-12-05T10:00:00Z")
        s, e = c.window_for("standard", signup, now, T("2026-12-05T09:32:00Z"))
        self.assertEqual((c.iso(s), c.iso(e)), ("2026-12-05T09:35:00Z", "2026-12-12T09:30:00Z"))
        s, _ = c.window_for("standard", signup, now, T("2026-12-05T09:35:00Z"))   # on a boundary: itself
        self.assertEqual(c.iso(s), "2026-12-05T09:35:00Z")

    def test_an_upgrade_before_the_window_start_does_not_move_it(self):
        s, e = c.window_for("standard", T("2026-03-12T09:32:00Z"), T("2026-12-13T00:00:00Z"), T("2026-12-05T09:32:00Z"))
        self.assertEqual((c.iso(s), c.iso(e)), ("2026-12-12T09:30:00Z", "2027-01-12T09:30:00Z"))


class Decision(unittest.TestCase):
    row = {"namespace": "tenant-a", "plan": "trial", "created": "2026-03-12T09:32:00Z", "owner": "alice"}
    now = T("2026-12-05T00:00:00Z")

    def test_trial_lifetime_suspends_at_the_allowance_until_upgrade(self):
        seen = []
        e = c.evaluate(self.row, None, self.now, ALLOW, spender(7.5, seen))
        self.assertEqual((e["state"], e["reason"], e["windowEnd"], "suspendedUntil" in e), ("suspended", "trial_exhausted", None, False))
        self.assertEqual(seen, [("alice", "2026-03-12T09:30:00Z", c.iso(self.now))])  # [signup floored, now)
        e = c.evaluate(self.row, None, self.now, ALLOW, spender(7.49))
        self.assertEqual(e["state"], "active"); self.assertNotIn("reason", e)

    def test_standard_suspends_at_the_allowance_and_rolls_over(self):
        row = dict(self.row, plan="standard")
        e = c.evaluate(row, None, T("2026-12-05T00:00:00Z"), ALLOW, spender(40))
        self.assertEqual((e["state"], e["reason"], e["suspendedUntil"], e["windowStart"]),
                         ("suspended", "monthly_limit", "2026-12-12T09:30:00Z", "2026-11-12T09:30:00Z"))
        self.assertEqual(c.evaluate(row, None, T("2026-12-05T00:00:00Z"), ALLOW, spender(39.99))["state"], "active")
        seen = []
        e2 = c.evaluate(row, e, T("2026-12-12T09:30:00Z"), ALLOW, spender(0, seen))  # the new window: no spend yet, lifted
        self.assertEqual((e2["state"], e2["windowStart"], e2["since"]), ("active", "2026-12-12T09:30:00Z", "2026-12-12T09:30:00Z"))
        self.assertNotIn("reason", e2); self.assertNotIn("suspendedUntil", e2)
        self.assertEqual(seen[0][1], "2026-12-12T09:30:00Z")

    def test_one_read_per_evaluation(self):
        seen = []
        c.evaluate(self.row, None, T("2026-12-05T10:07:45Z"), ALLOW, spender(0, seen))
        self.assertEqual(len(seen), 1)  # (the read floors `to` itself: see Showback)

    def test_upgrade_starts_a_fresh_window_at_the_ceiled_instant_and_drops_trial_spend(self):
        trial = c.evaluate(self.row, None, T("2026-12-05T09:32:00Z"), ALLOW, spender(9))
        seen = []
        now = T("2026-12-05T09:32:00Z")
        up = c.evaluate(dict(self.row, plan="standard"), trial, now, ALLOW, spender(0, seen))
        self.assertEqual((up["state"], up["planSince"]), ("active", "2026-12-05T09:32:00Z"))
        self.assertEqual(seen[0][1], "2026-12-05T09:35:00Z")  # ceiled: after `now`, so the window is still empty
        self.assertEqual(c.showback_spend("alice", T(seen[0][1]), T(seen[0][2]), {}), 0.0)  # and no read is made
        seen = []
        c.evaluate(dict(self.row, plan="standard"), up, T("2026-12-05T10:02:00Z"), ALLOW, spender(0, seen))
        self.assertEqual(seen[0][1:], ("2026-12-05T09:35:00Z", "2026-12-05T10:02:00Z"))

    def test_unmetered_plan_has_no_entry(self):
        self.assertIsNone(c.evaluate(dict(self.row, plan="enterprise"), None, self.now, ALLOW, spender(999)))

    def test_unavailable_propagates_with_its_code(self):
        def boom(*a): raise c.Unavailable("down", 503)
        with self.assertRaises(c.Unavailable) as cm: c.evaluate(self.row, None, self.now, ALLOW, boom)
        self.assertEqual(cm.exception.code, "503")

    def test_since_is_kept_while_the_state_holds(self):
        e1 = c.evaluate(self.row, None, T("2026-12-01T00:00:00Z"), ALLOW, spender(8))
        e2 = c.evaluate(self.row, e1, self.now, ALLOW, spender(8))
        self.assertEqual(e2["since"], "2026-12-01T00:00:00Z")


class Overrides(unittest.TestCase):
    """The admin allowance override: parse_overrides and its effect on evaluate (the window stays the plan's)."""
    row = {"namespace": "tenant-a", "plan": "trial", "created": "2026-03-12T09:32:00Z", "owner": "tenant-zz-example"}
    now = T("2026-12-05T00:00:00Z")

    def ev(self, usd, ov, row=None, prior=None):
        return c.evaluate(row or self.row, prior, self.now, ALLOW, spender(usd), ov)

    def test_parse_accepts_non_negative_decimals(self):
        ov, warns = c.parse_overrides({"a": "0", "b": "0.05", "c": " 12 ", "d": "7.", "e": ".5", "f": "007.50"})
        self.assertEqual(ov, {"a": 0.0, "b": 0.05, "c": 12.0, "d": 7.0, "e": 0.5, "f": 7.5})
        self.assertEqual(warns, [])

    def test_parse_rejects_garbage_with_a_warning_that_names_the_tenant_not_the_value(self):
        bad = ["", " ", "abc", "-1", "-0", "+1", "nan", "NaN", "inf", "Infinity", "1e3", "1,5", "$4", "1 2", "0x10", "9" * 400]
        ov, warns = c.parse_overrides({"t%d" % i: v for i, v in enumerate(bad)})
        self.assertEqual(ov, {})
        self.assertEqual(len(warns), len(bad))
        for i, w in enumerate(sorted(warns)):
            self.assertIn("tenant t", w)
            self.assertNotIn("abc", w)
        self.assertTrue(any("tenant t0:" in w for w in warns))

    def test_parse_non_string_and_missing_data(self):
        self.assertEqual(c.parse_overrides(None), ({}, []))
        self.assertEqual(c.parse_overrides({}), ({}, []))
        ov, warns = c.parse_overrides({"a": 5, "b": None})
        self.assertEqual(ov, {}); self.assertEqual(len(warns), 2)

    def test_lower_than_spent_suspends_trial_and_standard(self):
        e = self.ev(0.06, {"tenant-zz-example": 0.05})
        self.assertEqual((e["state"], e["reason"], e["allowanceUsd"], e["allowanceSource"]),
                         ("suspended", "trial_exhausted", 0.05, "override"))
        e = self.ev(3, {"tenant-zz-example": 2}, dict(self.row, plan="standard"))
        self.assertEqual((e["state"], e["reason"], e["allowanceSource"], e["suspendedUntil"]),
                         ("suspended", "monthly_limit", "override", "2026-12-12T09:30:00Z"))
        self.assertEqual(e["windowStart"], "2026-11-12T09:30:00Z")  # the window is still the plan's

    def test_higher_than_spent_is_active_even_when_the_plan_would_suspend(self):
        e = self.ev(9, {"tenant-zz-example": 20})
        self.assertEqual((e["state"], e["allowanceUsd"], e["allowanceSource"]), ("active", 20.0, "override"))
        self.assertNotIn("reason", e)
        e = self.ev(45, {"tenant-zz-example": 100}, dict(self.row, plan="standard"))
        self.assertEqual(e["state"], "active")

    def test_zero_suspends_at_any_spend(self):
        e = self.ev(0, {"tenant-zz-example": 0.0})
        self.assertEqual((e["state"], e["reason"], e["allowanceUsd"]), ("suspended", "trial_exhausted", 0.0))

    def test_no_override_is_the_plan_default_with_source_plan(self):
        for ov in (None, {}, {"someone-else": 0.0}):
            e = self.ev(5, ov)
            self.assertEqual((e["state"], e["allowanceUsd"], e["allowanceSource"]), ("active", 7.5, "plan"))

    def test_an_override_for_tenant_a_does_not_affect_tenant_b(self):
        ov = {"tenant-zz-example": 0.0}
        b = dict(self.row, namespace="tenant-b", owner="tenant-zz-other")
        e = self.ev(5, ov, b)
        self.assertEqual((e["state"], e["allowanceUsd"], e["allowanceSource"]), ("active", 7.5, "plan"))
        self.assertEqual(self.ev(5, ov)["state"], "suspended")

    def test_an_override_does_not_make_an_unmetered_plan_metered(self):
        self.assertIsNone(self.ev(999, {"tenant-zz-example": 0.0}, dict(self.row, plan="enterprise")))

    def test_removing_the_override_restores_the_plan_allowance(self):
        e1 = self.ev(5, {"tenant-zz-example": 1})
        self.assertEqual(e1["state"], "suspended")
        e2 = self.ev(5, {}, prior=e1)
        self.assertEqual((e2["state"], e2["allowanceSource"]), ("active", "plan"))


class StateContract(unittest.TestCase):
    """Pins docs/llm-credit-state-contract.md to what the reaper writes: the documented fields and types, the
    state list, the ConfigMap name and key format, and removal. Renaming a field or adding a state without
    updating the page fails here."""
    DOC = os.path.join(HERE, "..", "..", "docs", "llm-credit-state-contract.md")
    NOW = T("2026-12-05T10:00:00Z")

    @classmethod
    def doc(cls, name):
        txt = open(cls.DOC).read()
        a, b = "<!-- contract:%s -->" % name, "<!-- /contract:%s -->" % name
        return txt[txt.index(a) + len(a):txt.index(b)]

    @classmethod
    def doc_fields(cls):
        out = {}
        for line in cls.doc("fields").splitlines():
            cells = [x.strip() for x in line.strip().strip("|").split("|")]
            if len(cells) >= 3 and cells[0].startswith("`"):
                out[cells[0].strip("`")] = (cells[1], cells[2])
        return out

    @classmethod
    def doc_states(cls):
        return {l.strip()[2:].strip().strip("`") for l in cls.doc("states").splitlines() if l.strip().startswith("* ")}

    def entries(self, overrides=None):
        """Every shape of entry the code writes: first sight and a later pass, both plans, active and suspended."""
        out = []
        for plan in ("trial", "standard"):
            row = {"namespace": "tenant-example", "plan": plan, "created": "2026-03-12T09:32:00Z", "owner": "example"}
            for usd in (0.0, 1000.0):
                first = c.evaluate(row, None, self.NOW, ALLOW, spender(usd), overrides)
                out += [first, c.evaluate(row, first, self.NOW, ALLOW, spender(usd), overrides)]
        # the shapes that carry a notice mark: a pass at 80 % and a pass past the limit, after send_notices has stamped them
        old = c.kubectl
        c.kubectl = lambda *a, stdin=None: type("R", (), {"returncode": 0, "stdout": "", "stderr": ""})()
        try:
            for plan in ("trial", "standard"):
                row = {"namespace": "tenant-example", "plan": plan, "created": "2026-03-12T09:32:00Z", "owner": "example", "namespaceUID": "uid-example"}
                for usd in (0.85 * ALLOW[plan], 2 * ALLOW[plan]):
                    ent = c.evaluate(row, None, self.NOW, ALLOW, spender(usd), overrides)
                    c.send_notices("krateo-system", "tenant-example", ent, self.NOW)
                    out.append(ent)
        finally:
            c.kubectl = old
        return out

    def test_the_written_fields_and_types_are_the_documented_ones(self):
        doc = self.doc_fields()
        self.assertTrue(doc, "no field table found in the contract page")
        ents = [json.loads(json.dumps(e, sort_keys=True)) for e in self.entries()]
        ents += [json.loads(json.dumps(e)) for e in self.entries({"example": 0.0})]
        written = set().union(*[set(e) for e in ents])
        always = set.intersection(*[set(e) for e in ents])
        self.assertEqual(written, set(doc), "fields written vs documented")
        self.assertEqual(always, {k for k, (_, pres) in doc.items() if pres == "required"}, "required fields")
        for e in ents:
            for k, v in e.items():
                t = doc[k][0]
                ok = {"string": isinstance(v, str), "string?": v is None or isinstance(v, str),
                      "number": isinstance(v, (int, float)) and not isinstance(v, bool)}[t]
                self.assertTrue(ok, "%s=%r is not documented type %s" % (k, v, t))

    def test_every_state_the_code_can_emit_is_documented(self):
        import ast
        doc = self.doc_states()
        self.assertEqual({e["state"] for e in self.entries()}, doc)
        # static: every string literal evaluate() can assign to `state`, so a new branch is caught even
        # if no scenario above reaches it
        src = open(os.path.join(HERE, "..", "files", "llm-credit.py")).read()
        fn = next(n for n in ast.parse(src).body if isinstance(n, ast.FunctionDef) and n.name == "evaluate")
        lits = set()
        for n in ast.walk(fn):
            if isinstance(n, ast.Assign) and any(isinstance(t, ast.Name) and t.id == "state" for t in n.targets):
                lits |= {x.value for x in ast.walk(n.value) if isinstance(x, ast.Constant) and isinstance(x.value, str)}
        self.assertEqual(lits, doc)
        self.assertEqual({e["reason"] for e in self.entries() if "reason" in e}, {"trial_exhausted", "monthly_limit"})

    def run_reconcile(self, rows, namespaces, prior=None, with_input=True, read_fails=False):
        """One real reconcile() with kubectl replaced; returns (the ConfigMap it applied or None, apply count)."""
        applied = []
        self.verbs = []

        def fake(*args, stdin=None):
            class R: returncode, stdout, stderr = 0, "", ""
            r = R()
            self.verbs.append(args[0])
            if args[0] == "get":
                if read_fails:
                    r.returncode, r.stderr = 1, "Forbidden: connection refused"
                elif prior is None:
                    r.returncode, r.stderr = 1, "NotFound"
                else:
                    r.stdout = json.dumps({"data": prior})
            elif args[0] == "apply":
                applied.append(json.loads(stdin))
            return r
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        if with_input:
            with open(os.path.join(tmp.name, "credit-in.json"), "w") as f:
                json.dump({"rows": rows, "namespaces": namespaces, "allowances": {}}, f)
        old = c.kubectl
        c.kubectl = fake
        try:
            c.reconcile(tmp.name, {"ns": "krateo-system", "dry": False, "now": self.NOW, "allowance": ALLOW}, spender(1.0))
        finally:
            c.kubectl = old
        cms = [a for a in applied if a.get("kind") == "ConfigMap"]
        return (cms[-1] if cms else None)

    def row(self, ns):
        return {"namespace": ns, "plan": "trial", "created": "2026-03-12T09:32:00Z", "owner": "example"}

    def test_name_namespace_key_and_json_value(self):
        cm = self.run_reconcile([self.row("tenant-example")], ["tenant-example"])
        self.assertEqual((cm["metadata"]["name"], cm["metadata"]["namespace"]), ("llm-credit-state", "krateo-system"))
        self.assertEqual(list(cm["data"]), ["tenant-example"])
        self.assertEqual(set(json.loads(cm["data"]["tenant-example"])), set(self.doc_fields()) - {"reason", "suspendedUntil", "notice80At", "notice100At", "namespaceUID"})

    def test_a_removed_namespace_loses_its_key_on_the_next_pass(self):
        gone = json.dumps(c.evaluate(self.row("tenant-gone"), None, self.NOW, ALLOW, spender(1.0)))
        cm = self.run_reconcile([self.row("tenant-example")], ["tenant-example"], prior={"tenant-gone": gone})
        self.assertEqual(list(cm["data"]), ["tenant-example"])

    def test_the_state_is_one_apply_of_one_object_never_a_delete_and_create(self):
        cm = self.run_reconcile([self.row("tenant-example")], ["tenant-example"], prior={})
        self.assertEqual(self.verbs, ["get", "apply"])  # one read, one write of one object; no delete/create/replace
        self.assertEqual(cm["kind"], "ConfigMap")
        src = open(os.path.join(HERE, "..", "files", "llm-credit.py")).read()
        for verb in ("delete", "replace", "create"):
            self.assertNotIn('kubectl("%s"' % verb, src)

    def test_the_last_tenant_going_writes_an_empty_map_in_place(self):
        # a healthy empty ConfigMap: other namespaces exist, no tenant is left
        gone = json.dumps(c.evaluate(self.row("tenant-gone"), None, self.NOW, ALLOW, spender(1.0)))
        cm = self.run_reconcile([], ["kube-system", "krateo-system"], prior={"tenant-gone": gone})
        self.assertEqual(cm["data"], {})
        self.assertEqual(self.verbs, ["get", "apply"])

    def test_a_failed_listing_or_unreadable_state_never_writes(self):
        gone = json.dumps(c.evaluate(self.row("tenant-gone"), None, self.NOW, ALLOW, spender(1.0)))
        # the reaper writes no input when listing namespaces fails: nothing is applied, nothing removed
        self.assertIsNone(self.run_reconcile([], [], prior={"tenant-gone": gone}, with_input=False))
        self.assertNotIn("apply", self.verbs)
        # an empty namespace list removes nothing
        self.assertIsNone(self.run_reconcile([], [], prior={"tenant-gone": gone}))
        # the current state cannot be read: change nothing
        self.assertIsNone(self.run_reconcile([self.row("tenant-example")], ["tenant-example"], read_fails=True))
        self.assertNotIn("apply", self.verbs)

    def test_a_namespace_that_still_exists_keeps_its_key(self):
        kept = json.dumps(c.evaluate(self.row("tenant-kept"), None, self.NOW, ALLOW, spender(1.0)))
        cm = self.run_reconcile([self.row("tenant-example")], ["tenant-example", "tenant-kept"], prior={"tenant-kept": kept})
        self.assertIn("tenant-kept", cm["data"])


class Showback(unittest.TestCase):
    """The read path against the fake showback 0.4.0 (auth + exact query)."""
    TOKEN, USER = "tok-reaper", "system:serviceaccount:krateo-system:trial-reaper"

    def setUp(self):
        self.cfg = {"tokens": {self.TOKEN: self.USER}, "readers": {self.USER: ["llm_cost_usd"]}, "records": {}}
        self.lines = []
        self.srv = fake.make_server(lambda: self.cfg, self.lines.append)
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.tmp = tempfile.TemporaryDirectory()
        self.tokfile = os.path.join(self.tmp.name, "token"); open(self.tokfile, "w").write(self.TOKEN + "\n")
        self.env = {"SHOWBACK_URL": "http://127.0.0.1:%d" % self.srv.server_port, "SHOWBACK_TIMEOUT": "5",
                    "SHOWBACK_TOKEN_FILE": self.tokfile}

    def tearDown(self):
        self.srv.shutdown(); self.srv.server_close(); self.tmp.cleanup()

    def rec(self, start, usd, **kw):
        return dict(start=start, usd=usd, **kw)

    def spend(self, start="2026-11-12T09:30:00Z", now="2026-12-05T10:07:00Z", env=None, owner="alice"):
        return c.showback_spend(owner, T(start), T(now), self.env if env is None else env)

    def code(self, **kw):
        with self.assertRaises(c.Unavailable) as cm: self.spend(**kw)
        return cm.exception.code

    def test_the_exact_query_and_the_sum(self):
        self.cfg["records"] = {"alice": [
            self.rec("2026-11-12T09:30:00Z", 1.5),      # the first window start: in [from, to)
            self.rec("2026-12-05T10:00:00Z", 2.25),     # the last counted window start
            self.rec("2026-12-05T10:05:00Z", 100),      # start == to: out
            self.rec("2026-11-12T09:25:00Z", 100),      # before from: out
            self.rec("2026-11-20T00:00:00Z", 50, metric="other"), self.rec("2026-11-20T00:00:00Z", 50, source="otel")],
            "bob": [self.rec("2026-11-20T00:00:00Z", 100)]}
        self.assertEqual(self.spend(), 3.75)
        self.assertEqual(self.lines, ["user=%s tenant=alice metric=llm_cost_usd source=gateway from=2026-11-12T09:30:00Z to=2026-12-05T10:05:00Z" % self.USER])

    def test_no_records_is_a_real_zero(self):
        self.assertEqual(self.spend(), 0.0)
        self.assertEqual(len(self.lines), 1)

    def test_an_empty_range_is_zero_without_asking(self):
        self.assertEqual(self.spend(start="2026-12-05T10:05:00Z", now="2026-12-05T10:07:00Z"), 0.0)
        self.assertEqual(self.lines, [])

    def test_no_token_is_401_and_unlisted_or_wrong_metric_is_403(self):
        self.cfg["tokens"] = {}
        self.assertEqual(self.code(), "401")
        self.cfg["tokens"] = {self.TOKEN: self.USER}; self.cfg["readers"] = {}
        self.assertEqual(self.code(), "403")
        self.cfg["readers"] = {self.USER: ["something_else"]}
        self.assertEqual(self.code(), "403")
        self.cfg["readers"] = {self.USER: "*"}
        self.assertEqual(self.spend(), 0.0)

    def test_the_bearer_is_the_projected_token_read_on_every_call(self):
        open(self.tokfile, "w").write("rotated\n")
        self.assertEqual(self.code(), "401")
        self.cfg["tokens"]["rotated"] = self.USER
        self.assertEqual(self.spend(), 0.0)

    def test_any_non_200_is_an_error_never_zero(self):
        for status in (400, 404, 409, 500, 503):
            self.cfg["status"] = status
            self.assertEqual(self.code(), str(status))

    def test_a_unit_other_than_usd_is_an_error(self):
        self.cfg["records"] = {"alice": [self.rec("2026-11-20T00:00:00Z", 1)]}
        self.cfg["unit"] = "EUR"
        self.assertEqual(self.code(), "unit")
        self.cfg["unit"] = "usd"  # showback documents the unit in lower case; the comparison ignores case
        self.assertEqual(self.spend(), 1.0)

    def test_an_empty_range_answers_unit_empty_and_is_a_real_zero(self):
        # showback 0.4.0: no records -> unit "", records 0, quantity 0. Not a unit error: verified zero spend.
        self.assertEqual(self.spend(), 0.0)

    def test_unreadable_bodies_and_missing_inputs_are_errors(self):
        self.assertEqual(self.code(env=dict(self.env, SHOWBACK_URL="http://127.0.0.1:1")), "network")
        self.assertEqual(self.code(env={k: v for k, v in self.env.items() if k != "SHOWBACK_URL"}), "config")
        self.assertEqual(self.code(env=dict(self.env, SHOWBACK_TOKEN_FILE=self.tokfile + ".none")), "token")
        open(self.tokfile, "w").write("")
        self.assertEqual(self.code(), "token")

    def test_the_error_counter_accumulates_per_code(self):
        env = {"METRICS_FILE": os.path.join(self.tmp.name, "m.json")}
        c.count_error(403, env); c.count_error("403", env); c.count_error("unit", env)
        out = c.render_metrics(env)
        self.assertIn('reaper_spend_read_errors_total{code="403"} 2', out)
        self.assertIn('reaper_spend_read_errors_total{code="unit"} 1', out)
        self.assertIn("# TYPE reaper_spend_read_errors_total counter", out)



class Notices(unittest.TestCase):
    """The 80 % and 100 % notices: one Event per mark and window, the record in the stored state, no second one after a restart."""
    NOW = T("2026-12-05T10:00:00Z")

    def row(self, ns="tenant-example", owner="example", plan="trial"):
        return {"namespace": ns, "plan": plan, "created": "2026-03-12T09:32:00Z", "owner": owner}

    def run_pass(self, rows, spend_by_owner, prior=None, dry=False, event_fails=False, now=None, allowance=None, master_dry=None, preview=False, notices_dry=None):
        """One real reconcile(): returns (events [(reason, name, message)], the applied state data or None)."""
        events, applied = [], []

        def fake(*args, stdin=None):
            class R: returncode, stdout, stderr = 0, "", ""
            r = R()
            if args[0] == "get":
                if prior is None:
                    r.returncode, r.stderr = 1, "NotFound"
                else:
                    r.stdout = json.dumps({"data": prior})
            elif args[0] == "apply":
                o = json.loads(stdin)
                if o["kind"] == "Event":
                    if event_fails:
                        r.returncode, r.stderr = 1, "boom"
                    else:
                        events.append((o["reason"], o["metadata"]["name"], o["message"]))
                else:
                    applied.append(o["data"])
            return r
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        with open(os.path.join(tmp.name, "credit-in.json"), "w") as f:
            json.dump({"rows": rows, "namespaces": [r["namespace"] for r in rows], "allowances": {}}, f)
        old = c.kubectl
        c.kubectl = fake
        os.environ["METRICS_FILE"] = os.path.join(tmp.name, "errs.json")
        try:
            cfg = {"ns": "krateo-system", "dry": dry, "now": now or self.NOW, "allowance": allowance or ALLOW, "preview": preview}
            if master_dry is not None:
                cfg["master_dry"] = master_dry
            if notices_dry is not None:
                cfg["notices_dry"] = notices_dry
            c.reconcile(tmp.name, cfg, lambda owner, a, b: spend_by_owner[owner])
        finally:
            c.kubectl = old
            os.environ.pop("METRICS_FILE", None)
        return events, (applied[-1] if applied else None)

    def entry(self, data, ns="tenant-example"):
        return json.loads(data[ns])

    def test_an_entry_of_another_namespace_of_the_same_name_is_not_carried_over(self):
        old = {"plan": "trial", "planSince": None, "state": "suspended", "reason": "trial_exhausted", "since": "2026-03-01T00:00:00Z",
               "windowStart": "2026-03-12T09:30:00Z", "windowEnd": None, "spentUsd": 9.0, "allowanceUsd": 5.0, "allowanceSource": "plan",
               "owner": "example", "checkedAt": "2026-03-10T00:00:00Z", "namespaceUID": "uid-old", "notice100At": "2026-03-09T00:00:00Z"}
        row = dict(self.row(), namespaceUID="uid-new")
        _, data = self.run_pass([row], {"example": 0.0}, prior={"tenant-example": json.dumps(old)})
        ent = self.entry(data)
        self.assertEqual((ent["state"], ent["namespaceUID"]), ("active", "uid-new"))
        self.assertNotIn("reason", ent)
        self.assertNotIn("notice100At", ent)
        self.assertNotEqual(ent["since"], old["since"])
        # Planted control: the same entry for the SAME namespace is carried over (its suspension stays, its notice mark stays).
        row = dict(self.row(), namespaceUID="uid-old")
        _, data = self.run_pass([row], {"example": 9.0}, prior={"tenant-example": json.dumps(old)})
        ent = self.entry(data)
        self.assertEqual((ent["state"], ent["namespaceUID"]), ("suspended", "uid-old"))
        self.assertEqual(ent["notice100At"], old["notice100At"])
        # An entry from before the field existed is not told apart from the namespace's own: it is kept, and gets the UID.
        legacy = {k: v for k, v in old.items() if k != "namespaceUID"}
        _, data = self.run_pass([dict(self.row(), namespaceUID="uid-new")], {"example": 9.0}, prior={"tenant-example": json.dumps(legacy)})
        self.assertEqual(self.entry(data)["namespaceUID"], "uid-new")

    def test_79_percent_sends_nothing_and_records_nothing(self):
        ev, data = self.run_pass([self.row()], {"example": 5.9}, prior={})
        self.assertEqual(ev, [])
        e = self.entry(data)
        self.assertNotIn("notice80At", e)
        self.assertNotIn("notice100At", e)

    def test_80_percent_sends_exactly_one_and_records_it(self):
        ev, data = self.run_pass([self.row()], {"example": 6.0}, prior={})   # 6.0 of 7.5 is exactly 80 %
        self.assertEqual([x[0] for x in ev], ["LLMCreditNotice80"])
        self.assertTrue(ev[0][2].startswith("ns/tenant-example "))
        e = self.entry(data)
        self.assertEqual(e["notice80At"], "2026-12-05T10:00:00Z")
        self.assertNotIn("notice100At", e)
        self.assertEqual(e["state"], "active")

    def test_a_restart_sends_nothing_again(self):
        _, data = self.run_pass([self.row()], {"example": 6.5}, prior={})
        ev, data2 = self.run_pass([self.row()], {"example": 7.0}, prior=data)   # a later pass reads the stored state, as a restarted reaper does
        self.assertEqual(ev, [])
        self.assertEqual(self.entry(data2)["notice80At"], "2026-12-05T10:00:00Z")   # the original instant is kept

    def test_100_percent_sends_exactly_one_more(self):
        _, data = self.run_pass([self.row()], {"example": 6.5}, prior={})
        ev, data2 = self.run_pass([self.row()], {"example": 7.5}, prior=data)
        self.assertEqual([x[0] for x in ev if x[0].startswith("LLMCreditNotice")], ["LLMCreditNotice100"])
        e = self.entry(data2)
        self.assertEqual(e["state"], "suspended")
        self.assertIn("notice100At", e)
        ev3, _ = self.run_pass([self.row()], {"example": 9.0}, prior=data2)
        self.assertEqual(ev3, [])

    def test_a_jump_past_the_limit_sends_the_100_notice_only(self):
        ev, data = self.run_pass([self.row()], {"example": 12.0}, prior={})
        self.assertEqual([x[0] for x in ev if x[0].startswith("LLMCreditNotice")], ["LLMCreditNotice100"])
        e = self.entry(data)
        self.assertIn("notice80At", e)    # recorded as passed, so it can never be sent later in this window
        self.assertIn("notice100At", e)

    def test_each_event_has_a_fixed_name_per_window(self):
        ev, _ = self.run_pass([self.row()], {"example": 6.5}, prior={})
        ev2, _ = self.run_pass([self.row()], {"example": 6.5}, prior={}, now=self.NOW + dt_td(minutes=10))
        self.assertEqual(ev[0][1], ev2[0][1])    # a repeat after a crashed state write updates the same object

    def test_a_new_window_can_announce_again(self):
        row = self.row(plan="standard")
        _, data = self.run_pass([row], {"example": 35.0}, prior={})      # 35 of 40: 80 % in this window
        self.assertIn("notice80At", self.entry(data))
        later = T("2027-02-01T10:00:00Z")                                  # the next anniversary window
        ev, data2 = self.run_pass([row], {"example": 0.0}, prior=data, now=later)
        self.assertEqual(ev, [])
        self.assertNotIn("notice80At", self.entry(data2))                 # a new window starts clean
        ev3, data3 = self.run_pass([row], {"example": 33.0}, prior=data2, now=later + dt_td(hours=1))
        self.assertEqual([x[0] for x in ev3], ["LLMCreditNotice80"])      # and can announce again

    def test_an_upgrade_starts_a_new_window_and_clears_the_marks(self):
        _, data = self.run_pass([self.row()], {"example": 7.0}, prior={})
        ev, data2 = self.run_pass([self.row(plan="standard")], {"example": 0.0}, prior=data)
        self.assertEqual(ev, [])
        self.assertNotIn("notice80At", self.entry(data2))

    def test_a_second_customer_is_untouched(self):
        rows = [self.row("tenant-a", "a"), self.row("tenant-b", "b")]
        ev, data = self.run_pass(rows, {"a": 6.5, "b": 1.0}, prior={})
        self.assertEqual([(x[0], x[2].split()[0]) for x in ev], [("LLMCreditNotice80", "ns/tenant-a")])
        self.assertNotIn("notice80At", self.entry(data, "tenant-b"))

    def test_an_event_that_cannot_be_written_leaves_no_record_so_the_next_pass_tries_again(self):
        ev, data = self.run_pass([self.row()], {"example": 6.5}, prior={}, event_fails=True)
        self.assertEqual(ev, [])
        self.assertNotIn("notice80At", self.entry(data))
        ev2, data2 = self.run_pass([self.row()], {"example": 6.5}, prior=data)
        self.assertEqual([x[0] for x in ev2], ["LLMCreditNotice80"])

    def test_practice_mode_sends_nothing_and_writes_nothing(self):
        ev, data = self.run_pass([self.row()], {"example": 9.0}, prior={}, dry=True)
        self.assertEqual(ev, [])
        self.assertIsNone(data)

    # ---- blocking OFF: release, and notices that do not depend on blocking ----
    def suspended_prior(self, reason="trial_exhausted", **extra):
        e = {"plan": "trial", "planSince": None, "state": "suspended", "since": "2026-12-04T10:00:00Z",
             "windowStart": "2026-03-12T09:32:00Z", "windowEnd": None, "spentUsd": 9.0, "allowanceUsd": 7.5, "allowanceSource": "plan",
             "owner": "example", "checkedAt": "2026-12-05T09:55:00Z", "reason": reason}
        e.update(extra)
        return {"tenant-example": json.dumps(e)}

    def test_blocking_off_releases_a_suspension_this_pass_set_in_one_pass(self):
        ev, data = self.run_pass([self.row()], {"example": 9.0}, prior=self.suspended_prior(), dry=True, master_dry=True)
        e = self.entry(data)
        self.assertEqual(e["state"], "active")
        self.assertNotIn("reason", e)
        self.assertNotIn("suspendedUntil", e)
        self.assertEqual([x[0] for x in ev], ["LLMCreditRestored"])

    def test_a_suspension_for_another_reason_survives_blocking_off(self):
        prior = self.suspended_prior(reason="something_else")
        ev, data = self.run_pass([self.row()], {"example": 9.0}, prior=prior, dry=True, master_dry=True)
        self.assertIsNone(data)   # nothing to release, nothing written
        self.assertEqual(ev, [])

    def test_the_state_that_cannot_be_read_changes_nothing_and_says_so(self):
        ev, data = self.run_pass([self.row()], {"example": 9.0}, prior=None, dry=True, master_dry=True)
        self.assertEqual(ev, [])
        self.assertIsNone(data)

    def test_a_release_needs_no_spend_figure(self):
        def boom(owner, a, b):
            raise c.Unavailable("showback unreachable", "network")
        applied = []
        def fake(*args, stdin=None):
            class R: returncode, stdout, stderr = 0, "", ""
            r = R()
            if args[0] == "get":
                r.stdout = json.dumps({"data": self.suspended_prior()})
            elif args[0] == "apply":
                o = json.loads(stdin)
                if o["kind"] != "Event":
                    applied.append(o["data"])
            return r
        tmp = tempfile.TemporaryDirectory(); self.addCleanup(tmp.cleanup)
        with open(os.path.join(tmp.name, "credit-in.json"), "w") as f:
            json.dump({"rows": [self.row()], "namespaces": ["tenant-example"], "allowances": {}}, f)
        old = c.kubectl; c.kubectl = fake
        os.environ["METRICS_FILE"] = os.path.join(tmp.name, "errs.json")
        try:
            c.reconcile(tmp.name, {"ns": "krateo-system", "dry": True, "master_dry": True, "now": self.NOW, "allowance": ALLOW}, boom)
        finally:
            c.kubectl = old; os.environ.pop("METRICS_FILE", None)
        self.assertEqual(json.loads(applied[-1]["tenant-example"])["state"], "active")

    def test_a_preview_changes_nothing_even_with_a_suspension_present(self):
        ev, data = self.run_pass([self.row()], {"example": 9.0}, prior=self.suspended_prior(), dry=True, master_dry=True, preview=True)
        self.assertEqual(ev, [])
        self.assertIsNone(data)

    def test_blocking_set_false_sends_the_notices_while_the_whole_reaper_is_in_practice_mode(self):
        # the first step of a roll-out: blockOverLimit false (explicit), tearing down still simulated: both switches dry, notices on
        ev, data = self.run_pass([self.row()], {"example": 6.5}, prior={}, dry=True, master_dry=True, notices_dry=False)
        self.assertEqual([x[0] for x in ev], ["LLMCreditNotice80"])
        self.assertEqual(self.entry(data)["state"], "active")
        ev2, data2 = self.run_pass([self.row()], {"example": 9.0}, prior=data, dry=True, master_dry=True, notices_dry=False)
        self.assertEqual([x[0] for x in ev2], ["LLMCreditNotice100"])
        self.assertEqual(self.entry(data2)["state"], "active")   # nobody is blocked

    def test_step_three_back_to_step_one_releases_and_the_wording_changes(self):
        # blocked (blocking on) with the 100 % notice already sent as "suspended"; blocking is then set false with the notices on
        ev, data = self.run_pass([self.row()], {"example": 9.0}, prior={}, dry=False)
        self.assertEqual([x[0] for x in ev if x[0].startswith("LLMCreditNotice")], ["LLMCreditNotice100"])
        self.assertIn("suspended", [x[2] for x in ev if x[0] == "LLMCreditNotice100"][0])
        self.assertEqual(self.entry(data)["state"], "suspended")
        ev2, data2 = self.run_pass([self.row()], {"example": 9.0}, prior=data, dry=True, master_dry=True, notices_dry=False)
        self.assertEqual([x[0] for x in ev2], ["LLMCreditRestored"])   # released, and the notice is not sent twice
        e = self.entry(data2)
        self.assertEqual(e["state"], "active")
        self.assertTrue(e["notice100At"])
        # a customer who is over the allowance and was never blocked gets the 100 % notice in the wording of "access continues"
        ev3, _ = self.run_pass([self.row("tenant-b", "bee")], {"bee": 9.0}, prior={}, dry=True, master_dry=True, notices_dry=False)
        self.assertNotIn("suspended", ev3[0][2])
        self.assertIn("access continues", ev3[0][2])

    def test_the_values_ovh_runs_today_send_no_event_and_write_nothing(self):
        # dryRun true, both switches left out: the whole reaper in practice mode, notices off, nothing suspended before
        ev, data = self.run_pass([self.row()], {"example": 9.0}, prior={}, dry=True, master_dry=True, notices_dry=True)
        self.assertEqual(ev, [])
        self.assertIsNone(data)

    def test_an_entry_suspended_for_another_reason_gets_no_notice_on_any_pass(self):
        # blocking off, notices on, the spend is past both marks, the entry is suspended for a reason this pass never writes
        prior = self.suspended_prior(reason="something_else")
        ev1, data1 = self.run_pass([self.row()], {"example": 9.0}, prior=prior, dry=True, master_dry=False, notices_dry=False)
        self.assertEqual(ev1, [])
        self.assertIsNone(data1)   # nothing written: the entry is byte-identical
        ev2, data2 = self.run_pass([self.row()], {"example": 9.0}, prior=prior, dry=True, master_dry=False, notices_dry=False)
        self.assertEqual(ev2, [])
        self.assertIsNone(data2)

    def test_the_whole_reaper_in_practice_mode_sends_no_notice(self):
        ev, data = self.run_pass([self.row()], {"example": 6.5}, prior={}, dry=True, master_dry=True)
        self.assertEqual(ev, [])
        self.assertIsNone(data)

    def test_notices_are_sent_with_blocking_off_once_and_not_again_when_blocking_comes_on(self):
        ev, data = self.run_pass([self.row()], {"example": 6.5}, prior={}, dry=True, master_dry=False)
        self.assertEqual([x[0] for x in ev], ["LLMCreditNotice80"])
        e = self.entry(data)
        self.assertEqual(e["state"], "active")
        self.assertTrue(e["notice80At"])
        ev2, data2 = self.run_pass([self.row()], {"example": 6.5}, prior=data, dry=True, master_dry=False)
        self.assertEqual(ev2, [])
        ev3, data3 = self.run_pass([self.row()], {"example": 6.6}, prior=data2 or data, dry=False)   # blocking switched ON
        self.assertEqual([x for x in ev3 if x[0].startswith("LLMCreditNotice")], [])
        self.assertEqual(self.entry(data3)["notice80At"], e["notice80At"])
        ev4, data4 = self.run_pass([self.row()], {"example": 6.7}, prior=data3 or data2 or data, dry=True, master_dry=False)   # and OFF again
        self.assertEqual(ev4, [])

    def test_a_100_notice_with_blocking_off_does_not_say_access_is_suspended(self):
        ev, data = self.run_pass([self.row()], {"example": 9.0}, prior={}, dry=True, master_dry=False)
        self.assertEqual([x[0] for x in ev], ["LLMCreditNotice100"])
        self.assertNotIn("suspended", ev[0][2])
        self.assertEqual(self.entry(data)["state"], "active")

    def test_an_allowance_of_zero_sends_no_notice(self):
        ev, data = self.run_pass([self.row()], {"example": 0.0}, prior={}, allowance={"trial": 0.0, "standard": 40.0})
        self.assertEqual([x for x in ev if x[0].startswith("LLMCreditNotice")], [])

    def test_the_spend_that_cannot_be_read_sends_nothing(self):
        def boom(owner, a, b):
            raise c.Unavailable("showback unreachable", "network")
        tmp = tempfile.TemporaryDirectory(); self.addCleanup(tmp.cleanup)
        json.dump({"rows": [self.row()], "namespaces": ["tenant-example"], "allowances": {}}, open(os.path.join(tmp.name, "credit-in.json"), "w"))
        events = []

        def fake(*args, stdin=None):
            class R: returncode, stdout, stderr = 0, "", ""
            r = R()
            if args[0] == "get":
                r.returncode, r.stderr = 1, "NotFound"
            elif args[0] == "apply" and json.loads(stdin)["kind"] == "Event":
                events.append(json.loads(stdin)["reason"])
            return r
        old = c.kubectl; c.kubectl = fake
        os.environ["METRICS_FILE"] = os.path.join(tmp.name, "errs.json")
        try:
            c.reconcile(tmp.name, {"ns": "krateo-system", "dry": False, "now": self.NOW, "allowance": ALLOW}, boom)
        finally:
            c.kubectl = old; os.environ.pop("METRICS_FILE", None)
        self.assertEqual([e for e in events if e.startswith("LLMCreditNotice")], [])


class UsedAmount(unittest.TestCase):
    """usedUsd and usedAt in the entry (what the portal shows): two decimals, and a clock that moves only when something shown moves."""
    row = {"namespace": "tenant-a", "plan": "trial", "created": "2026-03-12T09:32:00Z", "owner": "alice"}

    def ev(self, spend, prior, now):
        return c.evaluate(self.row, prior, T(now), ALLOW, spender(spend))

    def test_the_amount_has_two_decimals_and_the_block_does_not_use_them(self):
        e = self.ev(3.2, None, "2026-12-05T10:00:00Z")
        self.assertEqual(e["usedUsd"], "3.20")
        e = self.ev(7.499, None, "2026-12-05T10:00:00Z")
        self.assertEqual((e["usedUsd"], e["state"]), ("7.50", "active"))     # shown as 7.50, still under 7.5: state is the truth

    def test_the_first_pass_stamps_the_time(self):
        e = self.ev(1.0, None, "2026-12-05T10:00:00Z")
        self.assertEqual(e["usedAt"], "2026-12-05T10:00:00Z")

    def test_an_unchanged_amount_keeps_its_time_for_an_hour(self):
        e1 = self.ev(1.001, None, "2026-12-05T10:00:00Z")
        e2 = self.ev(1.004, e1, "2026-12-05T10:30:00Z")        # the same two decimals, half an hour later
        self.assertEqual((e2["usedUsd"], e2["usedAt"]), ("1.00", "2026-12-05T10:00:00Z"))
        self.assertNotEqual(e2["checkedAt"], e1["checkedAt"])    # the pass time does move
        e3 = self.ev(1.004, e2, "2026-12-05T11:00:00Z")        # an hour old: refreshed
        self.assertEqual(e3["usedAt"], "2026-12-05T11:00:00Z")

    def test_a_changed_amount_or_state_moves_the_time(self):
        e1 = self.ev(1.0, None, "2026-12-05T10:00:00Z")
        e2 = self.ev(1.5, e1, "2026-12-05T10:05:00Z")
        self.assertEqual(e2["usedAt"], "2026-12-05T10:05:00Z")
        e3 = self.ev(7.5, e2, "2026-12-05T10:10:00Z")
        self.assertEqual((e3["state"], e3["usedAt"]), ("suspended", "2026-12-05T10:10:00Z"))
        e4 = self.ev(7.5, dict(e3, usedUsd="7.50", state="active"), "2026-12-05T10:15:00Z")   # same amount, state differs
        self.assertEqual(e4["usedAt"], "2026-12-05T10:15:00Z")

    def test_an_entry_from_before_this_version_is_stamped_at_the_first_pass(self):
        old = {"plan": "trial", "planSince": None, "state": "active", "windowStart": "2026-03-12T09:30:00Z", "since": "2026-03-12T09:30:00Z"}
        e = self.ev(1.0, old, "2026-12-05T10:00:00Z")
        self.assertEqual((e["usedUsd"], e["usedAt"]), ("1.00", "2026-12-05T10:00:00Z"))

    def test_a_damaged_usedAt_is_replaced(self):
        e = self.ev(1.0, {"state": "active", "plan": "trial", "usedUsd": "1.00", "usedAt": "not a time"}, "2026-12-05T10:00:00Z")
        self.assertEqual(e["usedAt"], "2026-12-05T10:00:00Z")


class Counts(unittest.TestCase):
    """The preview of who is over the limit: counts, no names, in the log, and as gauges."""
    def test_the_gauges_are_rendered_from_the_last_pass(self):
        with tempfile.TemporaryDirectory() as d:
            env = {"METRICS_FILE": os.path.join(d, "e.json")}
            c.write_gauges({"metered": 5, "over": {"trial_exhausted": 2, "monthly_limit": 1}, "at80": 4, "dry": True}, env)
            m = c.render_metrics(env)
        self.assertIn("reaper_credit_metered_tenants 5", m)
        self.assertIn('reaper_credit_over_allowance_tenants{reason="trial_exhausted"} 2', m)
        self.assertIn("reaper_credit_at_80_percent_tenants 4", m)
        self.assertIn("reaper_credit_blocking 0", m)

    def test_no_gauges_before_the_first_pass(self):
        with tempfile.TemporaryDirectory() as d:
            self.assertNotIn("reaper_credit_blocking", c.render_metrics({"METRICS_FILE": os.path.join(d, "e.json")}))

    def test_the_summary_line_names_nobody(self):
        import io, contextlib
        n = Notices()
        buf = io.StringIO()
        with contextlib.redirect_stderr(buf):
            Notices.run_pass(n, [n.row("tenant-secretname", "secretowner")], {"secretowner": 9.0}, prior={}, dry=True)
        line = [l for l in buf.getvalue().splitlines() if "SUMMARY" in l][0]
        self.assertIn("1 at or over their allowance (trial_exhausted 1)", line)
        self.assertNotIn("secret", line)


def dt_td(**kw):
    import datetime
    return datetime.timedelta(**kw)

if __name__ == "__main__":
    unittest.main()
