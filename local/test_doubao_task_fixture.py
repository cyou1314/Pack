import json
import subprocess
import sys
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path
from uuid import uuid4

from doubao_task_fixture import DoubaoTaskFixture, End, Scope


# We launch the interpreter with this fixture program, never a real CLI.
_ECHO = """
import json, os, sys
assert len(sys.argv) == 3 and sys.argv[1] == "-p"
assert os.environ == {} or set(os.environ) == {"LC_CTYPE"}
print(json.dumps({"cwd": os.getcwd(), "argv": sys.argv[1:]}))
"""


class DoubaoTaskFixtureTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="pack-doubao-fixture-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        workspace = self.root / "测试 workspace"
        workspace.mkdir()
        self.scope = Scope(uuid4(), "doubao", "nativeAccount", workspace, uuid4(),
                           7, "fixture", "http://127.0.0.1:8794/mcp", 1, 1)
        self.fake = self.root / "fake_doubao.py"
        self.fake.write_text(_ECHO, encoding="utf-8")

    def fixture(self, prompt="普通合成任务"):
        return DoubaoTaskFixture(self.scope, prompt)

    def start(self, fixture):
        invocation = fixture.start(self.scope, synthetic=True, approved=True)
        self.assertIsNotNone(invocation)
        return invocation

    def execute_fake(self, invocation):
        return subprocess.run([sys.executable, "-I", "-B", str(self.fake), *invocation.arguments],
                              cwd=invocation.cwd, env={}, stdin=subprocess.DEVNULL,
                              capture_output=True, timeout=3, check=False)

    def test_explicit_opt_in_and_task_approval_are_both_required(self):
        fixture = self.fixture()
        self.assertIsNone(fixture.start(self.scope))
        self.assertIsNone(fixture.start(self.scope, approved=True))
        self.assertIsNone(fixture.start(self.scope, synthetic=True))
        self.start(fixture)
        self.assertIsNone(fixture.start(self.scope, synthetic=True, approved=True))

    def test_dedicated_process_receives_prompt_as_one_literal_argument(self):
        prompt = '合成; $(fixture) "引号"\n下一行 --version'
        fixture = self.fixture(prompt)
        invocation = self.start(fixture)
        child = self.execute_fake(invocation)
        self.assertEqual(child.returncode, 0, child.stderr)
        result = json.loads(child.stdout)
        self.assertEqual(result, {"cwd": str(self.scope.workspace), "argv": ["-p", prompt]})
        self.assertFalse(list(self.scope.workspace.iterdir()))
        preview = fixture.finish(self.scope, attempt_id=invocation.id,
                                 exit_code=child.returncode, stdout=child.stdout)
        self.assertEqual(preview.scope, self.scope)
        self.assertIsNone(fixture.confirm(self.scope, uuid4()))
        self.assertEqual(fixture.confirm(self.scope, preview.id), preview)
        self.assertIsNone(fixture.confirm(self.scope, preview.id))
        self.assertIsNone(fixture.start(self.scope, synthetic=True, approved=True))

    def test_rejects_option_like_control_and_non_native_profile_inputs(self):
        for prompt in (" --version", "\x00task", "\x1b[31mtask", "  ", "字" * 1400):
            with self.subTest(prompt=prompt[:12]), self.assertRaises(ValueError):
                self.fixture(prompt)
        for selection in (replace(self.scope, mode="officialAPI"), replace(self.scope, provider="volcengine"),
                          replace(self.scope, workspace=Path("/"), room_id=0)):
            with self.assertRaises(ValueError):
                DoubaoTaskFixture(selection, "fixture")

    def test_changed_profile_workspace_or_room_revokes_attempt(self):
        changed = (replace(self.scope, profile_id=uuid4()), replace(self.scope, workspace_lease=uuid4()),
                   replace(self.scope, workspace=Path("/another-fixture")),
                   replace(self.scope, room_id=8), replace(self.scope, hub_url="https://fixture.invalid"),
                   replace(self.scope, room_generation=2), replace(self.scope, client_generation=2))
        for scope in changed:
            with self.subTest(scope=scope):
                fixture = self.fixture()
                attempt = self.start(fixture)
                fixture.context_changed(scope)
                self.assertEqual(fixture.end, End.UNCERTAIN)
                self.assertIsNone(fixture.finish(self.scope, attempt_id=attempt.id, exit_code=0, stdout=b"late"))
                self.assertIsNone(fixture.start(self.scope, synthetic=True, approved=True))

    def test_cross_child_output_and_changed_context_cannot_confirm(self):
        fixture = self.fixture()
        attempt = self.start(fixture)
        child = self.execute_fake(attempt)
        self.assertEqual(child.returncode, 0)
        self.assertIsNone(fixture.finish(self.scope, attempt_id=uuid4(), exit_code=0, stdout=child.stdout))
        preview = fixture.finish(self.scope, attempt_id=attempt.id, exit_code=0, stdout=child.stdout)
        self.assertIsNone(fixture.confirm(replace(self.scope, room_generation=2), preview.id))
        self.assertEqual(fixture.end, End.DISCARDED)
        self.assertIsNone(fixture.confirm(self.scope, preview.id))

    def test_nonzero_child_exit_is_terminal_even_with_stdout(self):
        self.fake.write_text("print('partial fixture output'); raise SystemExit(4)\n", encoding="utf-8")
        fixture = self.fixture()
        attempt = self.start(fixture)
        child = self.execute_fake(attempt)
        self.assertEqual(child.returncode, 4)
        self.assertIsNone(fixture.finish(self.scope, attempt_id=attempt.id,
                                         exit_code=child.returncode, stdout=child.stdout))
        self.assertEqual(fixture.end, End.FAILED)
        self.assertIsNone(fixture.start(self.scope, synthetic=True, approved=True))

    def test_cancel_after_start_drops_owned_child_reply(self):
        self.fake.write_text("import sys\nsys.stdin.buffer.readline()\nprint('late fixture reply')\n",
                             encoding="utf-8")
        fixture = self.fixture()
        attempt = self.start(fixture)
        with subprocess.Popen([sys.executable, "-I", "-B", str(self.fake), *attempt.arguments],
                              cwd=attempt.cwd, env={}, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
            fixture.cancel()
            try:
                stdout, _ = child.communicate(b"finish\n", timeout=3)
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait()
            self.assertEqual(child.returncode, 0)
        self.assertEqual(fixture.end, End.UNCERTAIN)
        self.assertIsNone(fixture.finish(self.scope, attempt_id=attempt.id, exit_code=0, stdout=stdout))
        self.assertIsNone(fixture.start(self.scope, synthetic=True, approved=True))

    def test_missing_exit_or_invalid_output_is_uncertain_and_never_retried(self):
        for code, stdout in ((None, b"partial"), (-15, b"partial"), (False, b"partial"),
                             (0, b""), (0, b"\xff"), (0, b"\x1b[31m"), (0, b"x" * 16385)):
            with self.subTest(code=code, length=len(stdout)):
                fixture = self.fixture()
                attempt = self.start(fixture)
                self.assertIsNone(fixture.finish(self.scope, attempt_id=attempt.id,
                                                 exit_code=code, stdout=stdout))
                self.assertEqual(fixture.end, End.UNCERTAIN)
                self.assertIsNone(fixture.start(self.scope, synthetic=True, approved=True))


if __name__ == "__main__":
    unittest.main()
