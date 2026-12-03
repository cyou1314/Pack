"""Exercise the Mac smoke shell entry point with synthetic commands only."""
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import unittest

SHIM = """#!/usr/bin/env python3
import os
from pathlib import Path
import sys

name = Path(sys.argv[0]).name
mode = os.environ["MOCK_FAILURE"]
if name == "uname":
    print("Linux" if mode == "platform" else "Darwin")
elif name == "sw_vers":
    if mode == "version_missing":
        sys.exit(1)
    print({"old_os": "13.6.9", "bad_os": "14.x"}.get(mode, "14.6.1"))
elif name == "node":
    if sys.argv[1] == "-p":
        if mode == "node_broken":
            sys.exit(1)
        print("20" if mode == "node_old" else "22")
    else:
        os.execv(os.environ["REAL_NODE"], [os.environ["REAL_NODE"], *sys.argv[1:]])
elif name == "xcrun":
    sys.exit(1 if mode == "no_swift" else 0)
elif name == "codesign":
    assert sys.argv[1:3] == ["--verify", "--strict"]
    assert Path(sys.argv[3]).is_dir()
    with open(os.environ["SIGNATURE_LOG"], "a") as log:
        print(Path(sys.argv[3]).name, file=log)
    sys.exit(1 if mode == "signing" and Path(sys.argv[3]).name == "Fixture.app" else 0)
elif name == "PackDesktopTestHelper":
    if sys.argv[1:] == ["--preflight"]:
        if mode == "preflight_exit":
            # Validation must not hide a nonzero helper exit from the pipeline.
            print('{"accessibility":false,"screenRecording":false}')
            sys.exit(7)
        if mode == "wrong_type":
            print('{"accessibility":false,"screenRecording":0}')
        else:
            print('{"accessibility":false,"screenRecording":false}')
    elif mode == "unrestricted" and sys.argv[1:] == ["--readAX"]:
        sys.exit(0)
    else:
        print("desktop_test_helper_disabled", file=sys.stderr)
        sys.exit(2)
else:
    raise AssertionError(name)
"""

BUILD_APP = """#!/bin/bash
set -eu
mkdir -p "$1/Contents/MacOS"
touch "$1/Contents/MacOS/PackApp"
chmod +x "$1/Contents/MacOS/PackApp"
"""

BUILD_HELPER = """#!/bin/bash
set -eu
test "$PACK_DESKTOP_TEST_SIGN_IDENTITY" = -
if [[ "$1" == --window ]]; then
  mkdir "$2"
else
  mkdir -p "$1/Contents/MacOS"
  cp "$MOCK_COMMANDS/uname" "$1/Contents/MacOS/PackDesktopTestHelper"
fi
"""


class MacSmokeTests(unittest.TestCase):
    def run_smoke(self, mode, *args):
        real_node = shutil.which("node")
        self.assertIsNotNone(real_node, "Node.js is required for the shell regression")
        with tempfile.TemporaryDirectory(prefix="Pack smoke test ") as name:
            root = Path(name)
            app = root / "repo with spaces" / "app"
            (app / "desktop-test-helper").mkdir(parents=True)
            bin_dir = root / "test commands"
            bin_dir.mkdir()
            stage = root / "output with spaces"
            stage.mkdir()
            sign_log = root / "signatures.txt"
            for command in ("uname", "sw_vers", "node", "xcrun", "codesign"):
                shim = bin_dir / command
                shim.write_text(SHIM)
                shim.chmod(0o700)
            script = app / "prepare-desktop-smoke.sh"
            shutil.copyfile(Path(__file__).with_name(script.name), script)
            (app / "make-bundle.sh").write_text(BUILD_APP)
            (app / "desktop-test-helper" / "build-test-helper.sh").write_text(BUILD_HELPER)
            env = dict(os.environ, PATH=str(bin_dir) + os.pathsep + os.environ["PATH"],
                       TMPDIR=str(stage), REAL_NODE=real_node, MOCK_COMMANDS=str(bin_dir),
                       MOCK_FAILURE=mode, SIGNATURE_LOG=str(sign_log),
                       PACK_DESKTOP_TEST_SIGN_IDENTITY="must not inherit")
            result = subprocess.run(["/bin/bash", str(script), *args], env=env,
                                    cwd=root, capture_output=True, text=True, timeout=30)
            bundles = list(stage.iterdir())
            if result.returncode == 0:
                self.assertEqual(len(bundles), 1)
                self.assertEqual({p.name for p in bundles[0].iterdir()},
                                 {"Pack.app", "Helper.app", "Fixture.app"})
                launch = next(line for line in result.stdout.splitlines()
                              if line.startswith("PACK_DESKTOP_FIXTURE=1 "))
                self.assertEqual(shlex.split(launch), [
                    "PACK_DESKTOP_FIXTURE=1", "PACK_DESKTOP_FIXTURE_NODE=" + str(bin_dir / "node"),
                    "PACK_DESKTOP_FIXTURE_REPO=" + str(app.parent.resolve()),
                    str(bundles[0].resolve() / "Pack.app/Contents/MacOS/PackApp"),
                ])
                self.assertEqual(sign_log.read_text().splitlines(),
                                 ["Pack.app", "Helper.app", "Fixture.app"])
            else:
                self.assertEqual(bundles, [], "failed preparation must not leave partial bundles")
                self.assertNotIn("PACK_DESKTOP_FIXTURE=1", result.stdout)
            return result

    def test_success(self):
        result = self.run_smoke("healthy")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Permission snapshot (no grants requested)", result.stdout)

    def test_bad_invocation(self):
        result = self.run_smoke("healthy", "--readAX")
        self.assertEqual(result.returncode, 2)
        self.assertIn("Usage:", result.stderr)

    def test_prerequisite_errors(self):
        for mode, message in (
            ("platform", "macOS 14"), ("old_os", "macOS 14"),
            ("bad_os", "macOS 14"), ("version_missing", "macOS 14"),
            ("node_old", "Node.js 22"), ("node_broken", "Node.js 22"),
            ("no_swift", "Xcode Command Line Tools"),
        ):
            with self.subTest(mode=mode):
                result = self.run_smoke(mode)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn(message, result.stderr)

    def test_late_failures_clean_up(self):
        for mode in ("signing", "unrestricted", "wrong_type", "preflight_exit"):
            with self.subTest(mode=mode):
                result = self.run_smoke(mode)
                self.assertNotEqual(result.returncode, 0)


if __name__ == "__main__":
    unittest.main()
