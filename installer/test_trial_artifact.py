#!/usr/bin/env python3
"""Offline CLI tests. The fixture is a ZIP of inert bytes, not an App build."""
import hashlib
import io
import json
from pathlib import Path
import plistlib
import stat
import struct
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


def build_version(*, platform=1, minos=14 << 16, tools=0):
    return struct.pack("<6I", 0x32, 24, platform, minos, 26 << 16, tools)


def thin_trial(cpu=0x0100000c, *, commands=None, count=None, command_bytes=None, subtype=0):
    # Inert fixture with a complete thin header and load commands. This is
    # not a runnable binary, a signature, or a statement of compatibility.
    commands = [build_version()] if commands is None else commands
    body = b"".join(commands)
    return struct.pack("<8I", 0xfeedfacf, cpu, subtype, 2,
                       len(commands) if count is None else count,
                       len(body) if command_bytes is None else command_bytes, 0, 0) + body + b"trial fixture"


def sample(*, source_commit=COMMIT, app_commit=None, hub_commit=None, tamper=False, omit=False,
           bad_plist=False, cpu=0x100000c, binary=None, minimum="14.0"):
    app_commit = app_commit or source_commit
    hub_commit = hub_commit or source_commit
    plist = {"CFBundleIdentifier": "com.cyou.pack.trial", "CFBundleExecutable": "PackApp",
             "PackTrialRevision": app_commit, "LSMinimumSystemVersion": minimum}
    binary = thin_trial(cpu) if binary is None else binary
    app = archive({"Pack.app/Contents/Info.plist": b"<plist>" if bad_plist else plistlib.dumps(plist),
                   "Pack.app/Contents/MacOS/PackApp": binary})
    files = {
        "Pack.app.zip": app,
        "SOURCE.txt": (f"Pack app commit: {source_commit}\nHub source commit: {source_commit}\n"
                       f"Actions run: 42 (attempt 2)\nArchitecture: arm64\nMinimum macOS: {minimum}\n"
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
    def check(self, data, *, digest=None, commit=COMMIT, run=42, attempt=2, error=None, minimum="14.0"):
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
                self.assertEqual(receipt["minimum_macos"], minimum)
                self.assertEqual(len(receipt["files"]), 16 if commit == LEGACY else 17)
                self.assertFalse(receipt["release_verified"])
                self.assertFalse(receipt["signature_verified"])

    def test_valid_receipt(self):
        self.check(sample())

    def test_macos_load_commands_agree_with_plist(self):
        # Ignore unrelated well-framed commands and normalize version tuple
        # arity, but keep SDK version separate from deployment minimum.
        uuid = struct.pack("<2I16s", 0x1b, 24, b"\0" * 16)
        self.check(sample(binary=thin_trial(commands=[uuid, build_version()]), minimum="14.0.0"), minimum="14.0.0")
        self.check(sample(binary=thin_trial(commands=[build_version(minos=(14 << 16) | (2 << 8) | 1)]),
                          minimum="14.2.1"), minimum="14.2.1")
        legacy = struct.pack("<4I", 0x24, 16, 14 << 16, 26 << 16)
        cases = {
            "old header-only fixture": (thin_trial()[:16], "程序头不完整"),
            "newer than advertised": (thin_trial(commands=[build_version(minos=15 << 16)]), "与 plist 不一致"),
            "different platform": (thin_trial(commands=[build_version(platform=2)]), "macOS 声明"),
            "duplicate version": (thin_trial(commands=[build_version(), build_version()]), "重复或损坏"),
            "mixed version kinds": (thin_trial(commands=[legacy, build_version()]), "旧式或冲突"),
            "missing version": (thin_trial(commands=[uuid]), "缺少完整"),
            "wrong count": (thin_trial(commands=[build_version(), build_version()], count=1), "缺少完整"),
            "large count": (thin_trial(count=1025), "数量或长度"),
            "large table": (thin_trial(command_bytes=(1 << 20) + 8), "数量或长度"),
            "truncated table": (thin_trial(command_bytes=128), "数量或长度"),
            "unaligned entry": (thin_trial(commands=[struct.pack("<3I", 0x1b, 12, 0),
                                                    struct.pack("<3I", 0x1b, 12, 0)]), "加载命令长度"),
            "entry past table": (thin_trial(commands=[struct.pack("<2I", 0x1b, 64)]), "加载命令长度"),
            "bad tools count": (thin_trial(commands=[build_version(tools=1)]), "工具表长度"),
            "arm64e": (thin_trial(subtype=2), "arm64"),
        }
        for case, (binary, reason) in cases.items():
            with self.subTest(case=case):
                self.check(sample(binary=binary), error=reason)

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
