#!/usr/bin/env python3
"""Regression tests for the read-only installer payload gate."""
import importlib.util
import io
import json
from contextlib import redirect_stdout
from pathlib import Path
import platform
import plistlib
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import manager

HERE = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location("engine_lock", HERE / "engine-lock.py")
engine_lock = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(engine_lock)
FUSE_SCRIPT = HERE.parent / "runtime" / "l2-handoff" / "verify-electron.py"
FUSE_SENTINEL = b"dL7pKGdnNz796PbbjQWNKmHXBZaB9tsX"
REVISION = "b" * 40


def write_app_info(app, version="1.0"):
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
        "CFBundleName": "Pack",
        "CFBundleIdentifier": "com.cyou.pack",
        "CFBundleExecutable": "PackApp",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": version,
        "PackInstallerMarker": manager.INSTALLER_MARKER,
    }))


class InstallerPreflightTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="pack-payload-preflight-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.bundle = self.root / "DMG"
        self.app = self.bundle / "Pack.app"
        self.engine = self.bundle / "engine"
        self.hub = self.bundle / "hub"
        self.hub.mkdir(parents=True)
        for name in manager.HUB_PROGRAM_FILES:
            (self.hub / name).write_text("# fixture\n", encoding="utf-8")

        (self.app / "Contents/MacOS").mkdir(parents=True)
        write_app_info(self.app)
        (self.engine / "app").mkdir(parents=True)
        (self.engine / "app/package.json").write_text(json.dumps({
            "version": "1.2.3", "main": "./headless.cjs",
        }), encoding="utf-8")
        self.headless = self.engine / "app/headless.cjs"
        self.headless.write_bytes(b"\n".join(engine_lock.HANDOFF_MARKERS))
        (self.engine / "app/gateway-page.js").write_text("// fixture\n", encoding="utf-8")
        self.electron = self.engine / "Electron.app"
        electron = self.electron / "Contents/MacOS/Electron"
        electron.parent.mkdir(parents=True)
        electron.write_bytes(b"fixture")
        electron.chmod(0o755)
        self.framework = self.electron / "Contents/Frameworks/Electron Framework.framework/Electron Framework"
        self.framework.parent.mkdir(parents=True)
        self.framework.write_bytes(FUSE_SENTINEL + bytes((1, 2, 0, ord("1"))))
        self.lock = self.bundle / "engine.lock.json"
        engine_lock.create(self.engine, self.lock, REVISION)
        shutil.copy2(HERE / "engine-lock.py", self.bundle)
        shutil.copy2(FUSE_SCRIPT, self.bundle)
        bundle_patch = patch.object(manager, "BUNDLE", self.bundle)
        bundle_patch.start()
        self.addCleanup(bundle_patch.stop)

    def test_read_only_check_reports_matching_payload_without_installation(self):
        before = set(self.root.rglob("*"))
        with (patch.object(manager.sys, "platform", "darwin"),
              patch.object(manager.platform, "machine", return_value="arm64"),
              patch.object(manager, "validate_embedded_python") as runtime,
              patch.object(manager, "validate_native_bundle") as native,
              patch.object(manager, "ensure_base_directory") as install_root,
              patch.object(manager, "ctl") as launchctl,
              redirect_stdout(io.StringIO()) as output):
            manager.check()
        self.assertIn(REVISION, output.getvalue())
        self.assertIn("arm64", output.getvalue())
        runtime.assert_called_once()
        self.assertEqual([call.args for call in native.call_args_list],
                         [(self.app, "PackApp", "arm64"), (self.electron, "Electron", "arm64")])
        install_root.assert_not_called()
        launchctl.assert_not_called()
        self.assertEqual(set(self.root.rglob("*")), before)

    def test_modified_engine_source_fails_before_writing_install_state(self):
        self.headless.write_bytes(self.headless.read_bytes() + b"\nchanged")
        with (patch.object(manager.sys, "platform", "darwin"),
              patch.object(manager.platform, "machine", return_value="arm64"),
              patch.object(manager, "validate_embedded_python"),
              patch.object(manager, "validate_native_bundle"),
              patch.object(manager, "ensure_base_directory") as install_root,
              patch.object(manager, "ctl") as launchctl):
            with self.assertRaisesRegex(SystemExit, "does not match lock"):
                manager.install()
        install_root.assert_not_called()
        launchctl.assert_not_called()

    def test_locked_engine_with_disabled_cookie_fuse_is_rejected(self):
        self.framework.write_bytes(FUSE_SENTINEL + bytes((1, 2, 0, ord("0"))))
        self.lock.unlink()
        engine_lock.create(self.engine, self.lock, REVISION)
        with patch.object(manager, "validate_native_bundle"):
            with self.assertRaisesRegex(SystemExit, "cookie encryption.*not enabled"):
                manager.validate_engine_payload(self.engine, "arm64")

    def test_packaged_install_command_routes_check_without_installing(self):
        shutil.copy2(HERE / "install.command", self.bundle)
        shim = self.bundle / "python/bin/python3"
        shim.parent.mkdir(parents=True)
        shim.write_text('#!/bin/sh\nprintf "%s\\n" "$@"\n', encoding="utf-8")
        shim.chmod(0o755)
        command = ["bash", str(self.bundle / "install.command")]
        result = subprocess.run([*command, "--check"], capture_output=True, text=True, check=True)
        self.assertEqual(result.stdout.splitlines(), ["-I", "-B", str(self.bundle / "manager.py"), "check"])
        default = subprocess.run(command, capture_output=True, text=True, check=True)
        self.assertEqual(default.stdout.splitlines()[-1], "install")
        invalid = subprocess.run([*command, "--skip-verification"], capture_output=True, text=True)
        self.assertEqual(invalid.returncode, 2)
        self.assertEqual(invalid.stdout, "")

    def test_mach_o_headers_recognize_native_and_universal_slices(self):
        binary = self.root / "MachO"
        arm = struct.pack("<8I", 0xfeedfacf, 0x0100000c, 0, 2, 0, 0, 0, 0)
        intel = struct.pack("<8I", 0xfeedfacf, 0x01000007, 3, 2, 0, 0, 0, 0)
        binary.write_bytes(arm)
        self.assertEqual(manager.executable_architectures(binary), {"arm64"})
        binary.write_bytes(intel)
        self.assertEqual(manager.executable_architectures(binary), {"x86_64"})
        binary.write_bytes(struct.pack("<8I", 0xfeedfacf, 0x0100000c, 2, 2, 0, 0, 0, 0))
        self.assertEqual(manager.executable_architectures(binary), set())

        for magic, format_code, extra in [(0xcafebabe, ">5I", ()), (0xcafebabf, ">IIQQII", (0,))]:
            with self.subTest(magic=magic):
                offset = 8 + 2 * struct.calcsize(format_code)
                table = (struct.pack(format_code, 0x0100000c, 0, offset, len(arm), 0, *extra)
                         + struct.pack(format_code, 0x01000007, 3, offset + len(arm), len(intel), 0, *extra))
                container = struct.pack(">2I", magic, 2) + table
                binary.write_bytes(container + arm + intel)
                self.assertEqual(manager.executable_architectures(binary), {"arm64", "x86_64"})
                binary.write_bytes(container + intel + arm)
                with self.assertRaisesRegex(ValueError, "does not match"):
                    manager.executable_architectures(binary)
                binary.write_bytes(container + arm)
                with self.assertRaisesRegex(ValueError, "invalid Mach-O architecture slice"):
                    manager.executable_architectures(binary)

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS compiler and codesign for the fixture")
    def test_real_native_architecture_and_signature_checks(self):
        architecture = platform.machine()
        executable = self.app / "Contents/MacOS/PackApp"
        source = self.root / "fixture.c"
        source.write_text("int main(void) { return 0; }", encoding="utf-8")
        subprocess.run(["/usr/bin/clang", "-arch", architecture, "-o", str(executable), str(source)], check=True)
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(self.app)], check=True)
        manager.validate_native_bundle(self.app, "PackApp", architecture)
        wrong = "x86_64" if architecture == "arm64" else "arm64"
        with self.assertRaisesRegex(SystemExit, "lacks required architecture"):
            manager.validate_native_bundle(self.app, "PackApp", wrong)
        executable.unlink()
        subprocess.run(["/usr/bin/clang", "-arch", "arm64", "-arch", "x86_64",
                        "-o", str(executable), str(source)], check=True)
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(self.app)], check=True)
        self.assertEqual(manager.executable_architectures(executable), {"arm64", "x86_64"})
        manager.validate_native_bundle(self.app, "PackApp", wrong)
        write_app_info(self.app, version="2.0")
        with self.assertRaisesRegex(SystemExit, "Signature verification failed"):
            manager.validate_native_bundle(self.app, "PackApp", architecture)


if __name__ == "__main__":
    unittest.main(verbosity=2)
