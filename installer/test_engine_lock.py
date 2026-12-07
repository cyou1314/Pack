#!/usr/bin/env python3
import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

SPEC = importlib.util.spec_from_file_location("engine_lock", Path(__file__).with_name("engine-lock.py"))
engine_lock = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(engine_lock)


class EngineLockTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.engine = self.root / "Engine"
        app = self.engine / "app"
        app.mkdir(parents=True)
        for name in ("headless.cjs", "gateway-page.js"):
            (app / name).write_text("// fixture\n")
        (app / "package.json").write_text('{"version":"1.2.3"}')
        self.bundle = self.engine / "Electron.app"
        self.executable = self.bundle / "Contents/MacOS/Electron"
        self.executable.parent.mkdir(parents=True)
        self.executable.write_bytes(b"fixture")
        self.executable.chmod(0o755)
        self.link = self.bundle / "Contents/alias"
        self.link.symlink_to("MacOS/Electron")
        self.lock = self.root / "engine.lock.json"
        self.rev = "a" * 40

    def test_exact_payload_and_relocated_copy(self):
        original = engine_lock.create(self.engine, self.lock, self.rev)
        relocated = self.root / "Relocated"
        shutil.copytree(self.engine, relocated, symlinks=True)
        self.assertEqual(engine_lock.verify(relocated, self.lock), original)
        with self.assertRaises(FileExistsError):
            engine_lock.create(self.engine, self.lock, self.rev)
        self.assertEqual(engine_lock.verify(self.engine, self.lock), original)

    def test_changed_app_and_electron_files(self):
        engine_lock.create(self.engine, self.lock, self.rev)
        app = self.engine / "app/headless.cjs"
        app.write_text("changed")
        with self.assertRaisesRegex(ValueError, "does not match"):
            engine_lock.verify(self.engine, self.lock)
        app.write_text("// fixture\n")
        self.executable.write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "does not match"):
            engine_lock.verify(self.engine, self.lock)

    def test_extra_bundle_file_and_mode_change(self):
        engine_lock.create(self.engine, self.lock, self.rev)
        extra = self.bundle / "extra"
        extra.write_text("extra")
        with self.assertRaisesRegex(ValueError, "does not match"):
            engine_lock.verify(self.engine, self.lock)
        extra.unlink()
        self.executable.chmod(0o700)
        with self.assertRaisesRegex(ValueError, "does not match"):
            engine_lock.verify(self.engine, self.lock)

    def test_unsafe_symlinks_and_revision(self):
        with self.assertRaisesRegex(ValueError, "full lowercase"):
            engine_lock.create(self.engine, self.lock, "unknown")
        outside = self.root / "outside"
        outside.write_text("outside")
        self.link.unlink()
        self.link.symlink_to(outside)
        with self.assertRaisesRegex(ValueError, "unsafe Electron symlink"):
            engine_lock.create(self.engine, self.lock, self.rev)
        self.assertFalse(self.lock.exists())

    def test_missing_lock_blocks_dmg_before_build(self):
        output = self.root / "Pack test.dmg"
        env = dict(os.environ, PACK_BUILD_ENGINE_LOCK=str(self.lock))
        script = Path(__file__).with_name("build-dmg.sh")
        result = subprocess.run(
            ["bash", str(script), str(output)], env=env,
            capture_output=True, text=True, timeout=10)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing approved Engine lock", result.stderr)
        self.assertFalse(output.exists())

    def engine_preflight_environment(self, *, include_handoff=True, encrypt_cookies=True,
                                     entry="headless.cjs"):
        (self.engine / "app/package.json").write_text(f'{{"version":"1.2.3","main":"{entry}"}}')
        if include_handoff:
            headless = self.engine / "app/headless.cjs"
            headless.write_text("PACK_L2_SOCKET_DIR handoff.sock com.cyou.pack.l2-handoff\n")
        framework = self.bundle / "Contents/Frameworks/Electron Framework.framework/Electron Framework"
        framework.parent.mkdir(parents=True)
        fuse = ord("1") if encrypt_cookies else ord("0")
        framework.write_bytes(b"dL7pKGdnNz796PbbjQWNKmHXBZaB9tsX" + bytes((1, 2, 0, fuse)))

        python_root = self.root / "Python"
        (python_root / "bin").mkdir(parents=True)
        (python_root / "bin/python3").symlink_to(sys.executable)
        tool_dir = self.root / "Tools"
        tool_dir.mkdir()
        codesign = tool_dir / "codesign"
        codesign.write_text('#!/bin/sh\nexit "$PACK_TEST_CODESIGN_EXIT"\n')
        codesign.chmod(0o755)
        staging_root = self.root / "Staging"
        staging_root.mkdir()
        engine_lock.create(self.engine, self.lock, self.rev)

        return dict(
            os.environ,
            PATH=os.pathsep.join((str(tool_dir), os.defpath)),
            TMPDIR=str(staging_root),
            PACK_BUILD_ENGINE=str(self.engine),
            PACK_BUILD_ENGINE_LOCK=str(self.lock),
            PACK_BUILD_PYTHON_ROOT=str(python_root),
            PACK_BUILD_VENV=str(self.root / "Missing venv"),
            PACK_TEST_CODESIGN_EXIT="0",
        )

    def run_engine_preflight(self, env):
        script = Path(__file__).resolve().with_name("build-dmg.sh")
        return subprocess.run(
            ["bash", str(script), "--check-engine"], env=env, cwd=self.root,
            capture_output=True, text=True, timeout=10,
        )

    def test_engine_preflight_passes_without_staging(self):
        env = self.engine_preflight_environment()
        result = self.run_engine_preflight(env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(self.rev, result.stdout)
        self.assertEqual(list(Path(env["TMPDIR"]).iterdir()), [])
        self.assertFalse((self.root / "--check-engine").exists())

    def test_engine_preflight_rejects_payload_different_from_lock(self):
        env = self.engine_preflight_environment()
        (self.engine / "app/gateway-page.js").write_text("different bytes\n")
        result = self.run_engine_preflight(env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not match lock", result.stderr)
        self.assertEqual(list(Path(env["TMPDIR"]).iterdir()), [])

    def test_engine_preflight_rejects_missing_handoff_even_when_locked(self):
        env = self.engine_preflight_environment(include_handoff=False)
        result = self.run_engine_preflight(env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing L2 handoff contract string", result.stderr)

    def test_engine_preflight_rejects_disabled_cookie_encryption_even_when_locked(self):
        env = self.engine_preflight_environment(encrypt_cookies=False)
        result = self.run_engine_preflight(env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("cookie encryption fuse is not enabled", result.stderr)

    def test_engine_preflight_rejects_wrong_entry_even_when_locked(self):
        env = self.engine_preflight_environment(entry="desktop.cjs")
        result = self.run_engine_preflight(env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Engine package entry must be headless.cjs", result.stderr)

    def test_engine_preflight_rejects_invalid_signature(self):
        env = self.engine_preflight_environment()
        env["PACK_TEST_CODESIGN_EXIT"] = "1"
        result = self.run_engine_preflight(env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("signature verification failed", result.stderr)
        self.assertEqual(list(Path(env["TMPDIR"]).iterdir()), [])

    def test_app_file_must_not_be_symlink(self):
        app = self.engine / "app/headless.cjs"
        app.unlink()
        app.symlink_to("gateway-page.js")
        with self.assertRaisesRegex(ValueError, "not a regular file"):
            engine_lock.create(self.engine, self.lock, self.rev)


if __name__ == "__main__":
    unittest.main()
