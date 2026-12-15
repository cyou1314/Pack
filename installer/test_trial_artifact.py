#!/usr/bin/env python3
"""Offline CLI tests. The fixture is a ZIP of inert bytes, not an App build."""
import hashlib
import io
import json
from pathlib import Path
import plistlib
import stat
import subprocess
import sys
import tempfile
import unittest
import zipfile


TOOL = Path(__file__).with_name("verify_trial_artifact.py").resolve()
COMMIT = "1" * 40
OTHER = "2" * 40
LEGACY = "b727bde54a556081b099553ad833607763f48edc"


def sha(data):
    return hashlib.sha256(data).hexdigest()


def archive(files):
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as bundle:
        for name, payload in files.items():
            item = zipfile.ZipInfo(name)
            item.external_attr = (stat.S_IFREG | 0o755) << 16
            bundle.writestr(item, payload)
    return data.getvalue()


def manifest(files):
    return "".join(f"{sha(data)}  {name}\n" for name, data in files.items()).encode()


def sample(*, source_commit=COMMIT, app_commit=None, hub_commit=None, tamper=False, omit=False,
           bad_plist=False, cpu=0x100000c):
    app_commit = app_commit or source_commit
    hub_commit = hub_commit or source_commit
    plist = {"CFBundleIdentifier": "com.cyou.pack.trial", "CFBundleExecutable": "PackApp",
             "PackTrialRevision": app_commit, "LSMinimumSystemVersion": "14.0"}
    header = bytes.fromhex("cffaedfe") + cpu.to_bytes(4, "little") + bytes.fromhex("0000000002000000")
    app = archive({"Pack.app/Contents/Info.plist": b"<plist>" if bad_plist else plistlib.dumps(plist),
                   "Pack.app/Contents/MacOS/PackApp": header})
    files = {
        "Pack.app.zip": app,
        "SOURCE.txt": (f"Pack app commit: {source_commit}\nHub source commit: {source_commit}\n"
                       "Actions run: 42 (attempt 2)\nArchitecture: arm64\nMinimum macOS: 14.0\n"
                       "Signature: ad-hoc development signature\n"
                       "Hub dependencies: bundled wheels for CPython 3.12 and Apple silicon\n").encode(),
        "ACCEPTANCE.md": b"fixture", "Start-Pack-Trial.command": b"exit 1",
        "trial-launch.py": b"raise RuntimeError()", "trial-upgrade.py": b"raise RuntimeError()",
        "Hub/SOURCE-REVISION": (hub_commit + "\n").encode(),
    }
    for name in ("hub.py", "room_team.py", "workspace_snapshot.py", "workspace_presence.py", "mac-trial.py",
                 "collaboration_policy.py", "collaboration_store.py", "collaboration_task_adapter.py",
                 "requirements-trial.lock", "wheelhouse.zip"):
        files["Hub/" + name] = b"fixture"
    if omit:
        del files["Hub/workspace_presence.py" if omit == "presence" else "Hub/room_team.py"]
    files["SHA256SUMS"] = manifest(files)
    if tamper:
        files["Hub/hub.py"] = b"different bytes"
    kit = archive({"Pack-First-Run/" + name: data for name, data in files.items()})
    outer = {"Pack-First-Run.zip": kit}
    return archive({**outer, "SHA256SUMS": manifest(outer)})


class TrialArtifactTest(unittest.TestCase):
    def check(self, data, *, digest=None, commit=COMMIT, run=42, attempt=2, error=None):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "downloaded trial.zip"
            path.write_bytes(data)
            result = subprocess.run(
                [sys.executable, "-I", str(TOOL), str(path), "--sha256", "sha256:" + (digest or sha(data)),
                 "--commit", commit, "--run", str(run), "--attempt", str(attempt), "--json"],
                cwd=tmp, text=True, capture_output=True, timeout=15)
            self.assertEqual(list(Path(tmp).iterdir()), [path])
            if error:
                self.assertEqual(result.returncode, 1, result)
                self.assertFalse(result.stdout)
                self.assertIn(error, result.stderr)
                self.assertNotIn("Traceback", result.stderr)
            else:
                self.assertEqual(result.returncode, 0, result.stderr)
                receipt = json.loads(result.stdout)
                self.assertEqual(receipt["artifact_sha256"], sha(data))
                self.assertEqual(receipt["commit"], commit)
                self.assertEqual(len(receipt["files"]), 16 if commit == LEGACY else 17)
                self.assertFalse(receipt["release_verified"])
                self.assertFalse(receipt["signature_verified"])

    def test_valid_receipt(self):
        self.check(sample())

    def test_known_old_kit_remains_valid_without_downgrading_new_pins(self):
        self.check(sample(source_commit=LEGACY, omit="presence"), commit=LEGACY)
        self.check(sample(source_commit=LEGACY), commit=LEGACY, error="文件目录")
        self.check(sample(omit="presence"), error="文件目录")
        self.check(sample(source_commit=OTHER, omit="presence"), commit=OTHER, error="文件目录")

    def test_external_pin_precedes_package_metadata(self):
        original = sample()
        self.check(original + b"x", digest=sha(original), error="外层 SHA-256")
        self.check(original, commit=OTHER, error="Hub 提交")
        self.check(original, run=43, error="SOURCE.txt")
        self.check(original, attempt=1, error="SOURCE.txt")

    def test_repacked_but_inconsistent(self):
        self.check(sample(tamper=True), error="Hub/hub.py")
        self.check(sample(omit=True), error="文件目录")
        self.check(sample(omit="presence"), error="文件目录")
        self.check(sample(app_commit=OTHER), error="App 身份")
        self.check(sample(hub_commit=OTHER), error="Hub 提交")
        self.check(sample(bad_plist=True), error="App 元数据")
        self.check(sample(cpu=0x1000007), error="arm64")
        self.check(b"not a zip", error="ZIP")


if __name__ == "__main__":
    unittest.main(verbosity=2)
