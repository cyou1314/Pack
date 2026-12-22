"""Regression for automatic relay candidate selection; only a synthetic in-memory DB."""
import ast
from pathlib import Path
import sqlite3
import unittest

tree = ast.parse(Path(__file__).with_name("hub.py").read_text(encoding="utf-8"))
func = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "_auto_relay")
query = next(n.value for n in ast.walk(func) if isinstance(n, ast.Constant)
             and isinstance(n.value, str) and "SELECT * FROM members WHERE" in n.value
             and "ORDER BY quota_week_used_pct" in n.value)

class AutoRelayEligibilityTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        self.db.execute("CREATE TABLE members(name TEXT, role TEXT, removed_at INTEGER, kind TEXT,"
                        " access_mode TEXT, last_heartbeat INTEGER, quota_updated_at INTEGER, quota_week_used_pct INTEGER)")
    def add(self, name, mode, used, role="member", kind="local", removed=None, heartbeat=99, quota=99):
        self.db.execute("INSERT INTO members VALUES(?,?,?,?,?,?,?,?)",
                        (name, role, removed, kind, mode, heartbeat, quota, used))
    def chosen(self):
        row = self.db.execute(query, ("original", 90, 90, 90)).fetchone()
        return row[0] if row else None
    def test_readonly_does_not_take_relay(self):
        self.add("observer", "readonly", 1)
        self.add("eligible", "full", 10)
        self.assertEqual(self.chosen(), "eligible")
    def test_only_readonly_means_no_target(self):
        self.add("observer", "readonly", 1)
        self.assertIsNone(self.chosen())
    def test_legacy_null_mode_is_eligible(self):
        self.add("legacy", None, 5, kind=None)
        self.assertEqual(self.chosen(), "legacy")
    def test_other_candidate_requirements_preserved(self):
        self.add("original", "full", 1)
        self.add("owner", "full", 2)
        self.add("external", "full", 3, kind="external")
        self.add("removed", "full", 4, removed=1)
        self.add("dispatcher", "full", 5, role="dispatcher")
        self.add("stale", "full", 6, heartbeat=1)
        self.add("old_quota", "full", 7, quota=1)
        self.add("exhausted", "full", 95)
        self.add("ready", "full", 20)
        self.assertEqual(self.chosen(), "ready")

if __name__ == "__main__":
    unittest.main()
