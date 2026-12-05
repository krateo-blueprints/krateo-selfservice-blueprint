#!/usr/bin/env python3
"""Unit tests for files/llm-credit.py: window math and the pure decision. Run: python3 test_credit.py"""
import importlib.util, os, sys, unittest
import datetime as dt

spec = importlib.util.spec_from_file_location("credit", os.path.join(os.path.dirname(__file__), "..", "files", "llm-credit.py"))
c = importlib.util.module_from_spec(spec); spec.loader.exec_module(c)
T = c.parse_ts
ALLOW = {"trial": 7.5, "standard": 40.0}


def spender(usd, seen=None):
    def f(tenants, since, until):
        if seen is not None: seen.append((tenants, c.iso(since), c.iso(until)))
        return (3, 3, usd)
    return f


class Windows(unittest.TestCase):
    def w(self, signup, now):
        s, e = c.anniversary_window(T(signup), T(now)); return c.iso(s), c.iso(e)

    def test_anniversary_from_signup_day(self):
        self.assertEqual(self.w("2026-03-12T09:30:00Z", "2026-12-05T00:00:00Z"), ("2026-11-12T09:30:00Z", "2026-12-12T09:30:00Z"))
        self.assertEqual(self.w("2026-03-12T09:30:00Z", "2026-12-12T09:30:00Z"), ("2026-12-12T09:30:00Z", "2027-01-12T09:30:00Z"))
        self.assertEqual(self.w("2026-03-12T09:30:00Z", "2026-12-12T09:29:59Z"), ("2026-11-12T09:30:00Z", "2026-12-12T09:30:00Z"))

    def test_first_window_starts_at_signup(self):
        self.assertEqual(self.w("2026-12-01T10:00:00Z", "2026-12-05T00:00:00Z"), ("2026-12-01T10:00:00Z", "2027-01-01T10:00:00Z"))

    def test_end_of_month_clamp_never_drifts(self):
        self.assertEqual(self.w("2026-01-31T00:00:00Z", "2026-02-15T00:00:00Z"), ("2026-01-31T00:00:00Z", "2026-02-28T00:00:00Z"))
        self.assertEqual(self.w("2026-01-31T00:00:00Z", "2026-03-10T00:00:00Z"), ("2026-02-28T00:00:00Z", "2026-03-31T00:00:00Z"))
        self.assertEqual(self.w("2026-01-30T00:00:00Z", "2026-04-29T00:00:00Z"), ("2026-03-30T00:00:00Z", "2026-04-30T00:00:00Z"))
        self.assertEqual(self.w("2026-01-29T00:00:00Z", "2026-02-28T12:00:00Z"), ("2026-02-28T00:00:00Z", "2026-03-29T00:00:00Z"))

    def test_leap_year(self):
        self.assertEqual(self.w("2027-12-31T00:00:00Z", "2028-02-10T00:00:00Z"), ("2028-01-31T00:00:00Z", "2028-02-29T00:00:00Z"))
        self.assertEqual(self.w("2027-12-31T00:00:00Z", "2028-02-29T00:00:00Z"), ("2028-02-29T00:00:00Z", "2028-03-31T00:00:00Z"))
        self.assertEqual(self.w("2028-02-29T00:00:00Z", "2029-02-28T00:00:00Z"), ("2029-02-28T00:00:00Z", "2029-03-29T00:00:00Z"))
        self.assertEqual(self.w("2028-02-29T00:00:00Z", "2029-03-01T00:00:00Z"), ("2029-02-28T00:00:00Z", "2029-03-29T00:00:00Z"))

    def test_year_boundary(self):
        self.assertEqual(self.w("2026-11-20T00:00:00Z", "2027-01-05T00:00:00Z"), ("2026-12-20T00:00:00Z", "2027-01-20T00:00:00Z"))

    def test_trial_is_lifetime(self):
        s, e = c.window_for("trial", T("2026-03-12T09:30:00Z"), T("2030-01-01T00:00:00Z"), None)
        self.assertEqual((c.iso(s), e), ("2026-03-12T09:30:00Z", None))


class Decision(unittest.TestCase):
    row = {"namespace": "tenant-a", "plan": "trial", "created": "2026-03-12T09:30:00Z", "tenants": ["a"]}
    now = T("2026-12-05T00:00:00Z")

    def test_trial_lifetime_suspends_until_upgrade(self):
        seen = []
        e = c.evaluate(self.row, None, self.now, ALLOW, spender(7.5, seen))
        self.assertEqual((e["state"], e["reason"], e["windowEnd"], "suspendedUntil" in e), ("suspended", "trial_exhausted", None, False))
        self.assertEqual(seen[0], (["a"], "2026-03-12T09:30:00Z", "2026-12-05T00:00:00Z"))  # bounded: signup..now
        e = c.evaluate(self.row, None, self.now, ALLOW, spender(7.49))
        self.assertEqual(e["state"], "active"); self.assertNotIn("reason", e)

    def test_standard_monthly_limit_has_an_end_and_rolls_over(self):
        row = dict(self.row, plan="standard")
        e = c.evaluate(row, None, T("2026-12-05T00:00:00Z"), ALLOW, spender(40))
        self.assertEqual((e["state"], e["reason"], e["suspendedUntil"], e["windowStart"]),
                         ("suspended", "monthly_limit", "2026-12-12T09:30:00Z", "2026-11-12T09:30:00Z"))
        seen = []
        e2 = c.evaluate(row, e, T("2026-12-12T09:30:00Z"), ALLOW, spender(0, seen))  # rollover: new window, no spend yet
        self.assertEqual((e2["state"], e2["windowStart"], e2["since"]), ("active", "2026-12-12T09:30:00Z", "2026-12-12T09:30:00Z"))
        self.assertEqual(seen[0][1], "2026-12-12T09:30:00Z")

    def test_upgrade_starts_a_fresh_window_and_drops_trial_spend(self):
        trial = c.evaluate(self.row, None, self.now, ALLOW, spender(9))
        seen = []
        up = c.evaluate(dict(self.row, plan="standard"), trial, self.now, ALLOW, spender(0, seen))
        self.assertEqual((up["state"], up["planSince"]), ("active", "2026-12-05T00:00:00Z"))
        self.assertEqual(seen[0][1], "2026-12-05T00:00:00Z")  # not the anniversary start, not the signup
        self.assertEqual(up["since"], "2026-12-05T00:00:00Z")

    def test_unmetered_plan_has_no_entry(self):
        self.assertIsNone(c.evaluate(dict(self.row, plan="enterprise"), None, self.now, ALLOW, spender(999)))

    def test_unavailable_propagates(self):
        def boom(*a): raise c.Unavailable("down")
        with self.assertRaises(c.Unavailable): c.evaluate(self.row, None, self.now, ALLOW, boom)

    def test_since_is_kept_while_the_state_holds(self):
        e1 = c.evaluate(self.row, None, T("2026-12-01T00:00:00Z"), ALLOW, spender(8))
        e2 = c.evaluate(self.row, e1, self.now, ALLOW, spender(8))
        self.assertEqual(e2["since"], "2026-12-01T00:00:00Z")


if __name__ == "__main__":
    unittest.main()
