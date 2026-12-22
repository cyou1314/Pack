"""Pure boundary regression: does not import/launch Hub or read its database."""
import ast
from pathlib import Path
import re
import unittest

TREE = ast.parse(Path(__file__).with_name("hub.py").read_text(encoding="utf-8"))
HELPER_NODES = [
    n for n in TREE.body
    if (isinstance(n, ast.Assign) and
        any(isinstance(t, ast.Name) and t.id == "SQLITE_INT_MAX" for t in n.targets))
    or (isinstance(n, ast.FunctionDef) and n.name == "_bounded_task_id")
]
NS = {}
exec(compile(ast.Module(body=HELPER_NODES, type_ignores=[]), "<pure helper>", "exec"), NS)
BOUND = NS["_bounded_task_id"]
LIMIT = NS["SQLITE_INT_MAX"]
PATTERN = re.compile(r"([0-9]+)$")


class TaskIDBoundsTests(unittest.TestCase):
    def test_valid_boundaries(self):
        for digits, want in (("1", 1), ("12", 12), ("0007", 7), ("0", 0), ("000", 0),
                             (str(LIMIT), LIMIT), (str(LIMIT - 1), LIMIT - 1)):
            with self.subTest(digits=digits):
                self.assertEqual(BOUND(PATTERN.fullmatch(digits)), want)

    def test_rejected_boundaries(self):
        for digits in (str(LIMIT + 1), str(10**20), "not an id"):
            with self.subTest(digits=digits):
                self.assertIsNone(BOUND(PATTERN.fullmatch(digits)))
        self.assertIsNone(BOUND(None))

    def test_room_post_uses_bounded_helper(self):
        route = next(n for n in ast.walk(TREE)
                     if isinstance(n, ast.FunctionDef) and n.name == "_room_post_impl")
        for n in ast.walk(route):
            if not isinstance(n, ast.Call) or not isinstance(n.func, ast.Name):
                continue
            if n.func.id == "int" and n.args:
                arg = n.args[0]
                self.assertFalse(isinstance(arg, ast.Call) and
                                 isinstance(arg.func, ast.Attribute) and arg.func.attr == "group",
                                 "Regex-captured task ID must not be passed to int directly")
        bounded = [n for n in ast.walk(route) if isinstance(n, ast.Call)
                   and isinstance(n.func, ast.Name) and n.func.id == "_bounded_task_id"]
        self.assertEqual(len(bounded), 3)  # approval, question, legacy question reply


if __name__ == "__main__":
    unittest.main()
