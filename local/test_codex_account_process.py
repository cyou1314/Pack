import contextlib
import hashlib
import io
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
from threading import Event, Thread
import time
import unittest
from unittest import mock

from codex_account_status import AccountStatus
from codex_account_process import PinnedAccountProbeExecutable, probe_pinned_direct_child


_FAKE_SOURCE = r'''
import json
import os
from pathlib import Path
import signal
import sys
import time

assert sys.argv[1:] == ["app-server", "--listen", "stdio://"]
assert not any(x in os.environ for x in (
    "PATH", "OPENAI_API_KEY", "CODEX_HOME", "CODEX_API_KEY", "PACK_SYNTHETIC_PARENT_SECRET"))
assert os.environ["HOME"] == os.getcwd() == os.environ["TMPDIR"]
assert not list(Path.cwd().iterdir())
trace = Path(TRACE)
trace.write_text(str(os.getpid()), encoding="ascii")
signal.signal(signal.SIGTERM, signal.SIG_IGN)
PLAIN = "PRIVATE_SYNTHETIC_DIAGNOSTIC@example.invalid"

def get():
    raw = sys.stdin.buffer.readline()
    return json.loads(raw) if raw else None

def send(value):
    print(json.dumps(value), flush=True)

if SCENARIO == "preinitialize_hang":
    time.sleep(15)
    sys.exit(4)

initial = get()
assert initial["method"] == "initialize"
send({"id":initial["id"],"result":{"arbitrary":PLAIN}})
assert get() == {"method":"initialized","params":{}}
read = get()
assert set(read) == {"method","id","params"}
assert read["method"] == "account/read" and read["params"] == {"refreshToken":False}
Path(PHASE).write_text("read", encoding="ascii")
if SCENARIO == "timeout":
    time.sleep(15)
    sys.exit(4)
if SCENARIO == "oversized":
    os.write(1, (PLAIN + " " * 9000).encode())
    time.sleep(15)
    sys.exit(4)
if SCENARIO == "stderr_pressure":
    for _ in range(256):
        os.write(2, (PLAIN * 256).encode())
send({"id":read["id"], "result":{"account":{"type":"chatgpt","email":PLAIN},
                                 "requiresOpenaiAuth":True}})
assert sys.stdin.buffer.read() == b""
Path(DONE).write_text("closed", encoding="ascii")
if SCENARIO == "post_reply_hang":
    time.sleep(15)
    sys.exit(4)
if SCENARIO == "bad_exit":
    sys.exit(42)
'''


class CodexOwnedAccountProcessTests(unittest.TestCase):
    def make(self, scenario):
        temp = tempfile.TemporaryDirectory(prefix="pack-owned-codex-test-")
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        home = root / "empty-home"
        home.mkdir(mode=0o700)
        binary = root / "fake-codex"
        trace, phase, done = (root / part for part in ("pid", "wire-phase", "eof"))
        intro = f"#!{Path(sys.executable).resolve()}\n"
        prefix = (f"SCENARIO = {scenario!r}\nTRACE = {str(trace)!r}\n"
                  f"PHASE = {str(phase)!r}\nDONE = {str(done)!r}\n")
        binary.write_text(intro + prefix + _FAKE_SOURCE, encoding="utf-8")
        binary.chmod(0o700)
        return (PinnedAccountProbeExecutable(binary, hashlib.sha256(binary.read_bytes()).hexdigest(), home),
                trace, phase, done)

    def _reaped(self, trace):
        self.assertTrue(trace.exists(), "fixture was not started")
        pid = int(trace.read_text(encoding="ascii"))
        try:
            waited, _ = os.waitpid(pid, os.WNOHANG)
        except ChildProcessError:
            return
        if waited == 0:
            # Still our child (waitpid just confirmed it); close the fixture
            # if the code under test left it alive.
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
        self.fail("fixture was not reaped by transport")

    def test_exact_probe_roundtrip_no_credentials_or_diagnostics(self):
        for scenario in ("normal", "stderr_pressure"):
            with self.subTest(scenario=scenario):
                launch, trace, phase, done = self.make(scenario)
                out, err = io.StringIO(), io.StringIO()
                with (mock.patch.dict(os.environ, {"OPENAI_API_KEY":"fake-not-a-key",
                                                   "PACK_SYNTHETIC_PARENT_SECRET":"synthetic"}),
                      contextlib.redirect_stdout(out), contextlib.redirect_stderr(err)):
                    result = probe_pinned_direct_child(launch, timeout=3.0)
                self.assertIs(result, AccountStatus.CHATGPT_REPORTED)
                self.assertEqual(out.getvalue(), "")
                self.assertEqual(err.getvalue(), "")
                self.assertTrue(phase.exists())
                self.assertTrue(done.exists())
                self.assertEqual(list(launch.scratch_directory.iterdir()), [])
                self._reaped(trace)

    def test_wrong_hash_relative_path_symlink_and_nonempty_home_never_launch(self):
        launch, trace, _, _ = self.make("normal")
        alias = launch.executable.with_name("fake-link")
        alias.symlink_to(launch.executable)
        args = [(launch.executable,"0"*64), (Path(launch.executable.name),launch.sha256),
                (alias,launch.sha256)]
        for path, digest in args:
            self.assertIs(probe_pinned_direct_child(
                PinnedAccountProbeExecutable(path,digest,launch.scratch_directory)), AccountStatus.UNAVAILABLE)
        (launch.scratch_directory / "fixture-existing-config").write_text("synthetic", encoding="ascii")
        self.assertIs(probe_pinned_direct_child(launch), AccountStatus.UNAVAILABLE)
        self.assertFalse(trace.exists())

    def test_cancellation_before_start_does_not_exec(self):
        launch, trace, _, _ = self.make("normal")
        cancellation = Event()
        cancellation.set()
        self.assertIs(probe_pinned_direct_child(launch, cancellation=cancellation), AccountStatus.UNAVAILABLE)
        self.assertFalse(trace.exists())

    def test_bounded_oversized_stdout_does_not_escape_and_child_is_reaped(self):
        launch, trace, phase, _ = self.make("oversized")
        start = time.monotonic()
        self.assertIs(probe_pinned_direct_child(launch, timeout=2.0), AccountStatus.PROTOCOL_ERROR)
        self.assertLess(time.monotonic()-start, 1.6)
        self.assertTrue(phase.exists())
        self._reaped(trace)

    def test_hard_deadline_reaps_ignoring_term_before_or_after_handshake(self):
        for scenario in ("preinitialize_hang", "timeout"):
            with self.subTest(scenario=scenario):
                launch, trace, _, _ = self.make(scenario)
                start = time.monotonic()
                self.assertIs(probe_pinned_direct_child(launch, timeout=0.80), AccountStatus.UNAVAILABLE)
                self.assertLess(time.monotonic()-start, 1.40)
                self._reaped(trace)

    def test_active_cancel_reaps_only_owned_child(self):
        launch, trace, phase, _ = self.make("timeout")
        cancellation = Event()
        seen_read = Event()
        unrelated = subprocess.Popen([sys.executable,"-I","-c","import time; time.sleep(10)"],
                                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                     stderr=subprocess.DEVNULL)
        def request_cancel():
            until = time.monotonic() + 1.2
            while time.monotonic() < until and not phase.exists():
                time.sleep(0.01)
            if phase.exists():
                seen_read.set()
            cancellation.set()
        thread = Thread(target=request_cancel)
        try:
            thread.start()
            start = time.monotonic()
            self.assertIs(probe_pinned_direct_child(launch, timeout=3.0, cancellation=cancellation),
                          AccountStatus.UNAVAILABLE)
            self.assertLess(time.monotonic()-start, 1.6)
            self.assertTrue(seen_read.is_set())
            self._reaped(trace)
            self.assertIsNone(unrelated.poll())
        finally:
            thread.join(timeout=2)
            unrelated.terminate()
            unrelated.wait(timeout=2)

    def test_valid_reply_with_abnormal_or_stuck_exit_is_not_accepted(self):
        for scenario in ("post_reply_hang", "bad_exit"):
            with self.subTest(scenario=scenario):
                launch, trace, _, done = self.make(scenario)
                self.assertIs(probe_pinned_direct_child(launch), AccountStatus.UNAVAILABLE)
                self.assertTrue(done.exists())
                self._reaped(trace)


if __name__ == "__main__":
    unittest.main()
