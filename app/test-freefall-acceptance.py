#!/usr/bin/env python3
"""Verify the Pack Freefall offline fixture, independently of its own FILES table.

Run from a reviewed checkout:
    python3 -I app/test-freefall-acceptance.py
    python3 -I app/test-freefall-acceptance.py --require-bound --app-zip "$KIT/Pack.app.zip"

The archive is only read, never extracted or executed. This is not GUI/real
window acceptance, a sandbox guarantee, or a replacement for release signing.
"""
from __future__ import annotations

import argparse
import ast
import hashlib
import json
from pathlib import Path
import plistlib
import stat
import subprocess
import sys
from tempfile import TemporaryDirectory
import zipfile


UPSTREAM = "3353e6265c6103ae8f437257df86f4077e17bda8"
PINS = {
    "LICENSE": "88609e5af51d7179633b2f967375596b4d99dc9f3c58d713d3be57b23ba9d9ad",
    "src/freefall/__init__.py": "e3e9188113a7fd0d0a939e2c69faf62dc5cbe782681ade059d7fb3a69893acb5",
    "src/freefall/types.py": "0f26cb3df1ed5ecb6ef9664f1a830c6ea7b34ac715a12857fac8fb9acd6195ac",
    "src/freefall/providers/base.py": "01806ef3abc2c5a49108772790e5c9e2a6f00b73b990d6783af7e95f2e6ce304",
    "src/freefall/providers/fake.py": "ad82cccfcba1c1a0d674e9af7f9f39c9e4b2775edf039487e3ee5903eb7337cf",
}
MEMBER = "Pack.app/Contents/Resources/freefall-preview.py"
FIRST = "0123456789abcdef0123456789abcdef"
NEXT = "fedcba9876543210fedcba9876543210"


def require(ok, detail):
    if not ok:
        raise AssertionError(detail)


def check_sources(source: bytes):
    fields = {}
    for node in ast.parse(source).body:
        if isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name):
            key = node.targets[0].id
            if key in {"UPSTREAM", "FIXTURE_SOURCES", "FILES"}:
                require(key not in fields, "repeated source table")
                fields[key] = ast.literal_eval(node.value)
    require(fields.get("UPSTREAM") == UPSTREAM, "review a new upstream revision before repinning")
    files, blobs = fields["FIXTURE_SOURCES"], fields["FILES"]
    require(files.keys() == blobs.keys() == PINS.keys(), "unexpected set of Freefall modules or notices")
    for name, expected in PINS.items():
        data = files[name].encode("utf-8")
        require(hashlib.sha256(data).hexdigest() == expected, "changed Freefall content: " + name)
        blob = b"blob " + str(len(data)).encode("ascii") + b"\0" + data
        require(hashlib.sha1(blob).hexdigest() == blobs[name], "wrong git blob pin: " + name)


def check_archive(path: Path, source: bytes):
    with zipfile.ZipFile(path) as zf:
        candidates = [entry for entry in zf.infolist() if entry.filename.casefold() == MEMBER.casefold()]
        require(len(candidates) == 1, "missing or ambiguous trial helper")
        entry = candidates[0]
        require(entry.orig_filename == MEMBER, "trial helper has a noncanonical name")
        require(stat.S_IFMT(entry.external_attr >> 16) in (0, stat.S_IFREG), "expected ordinary trial resource")
        require(entry.file_size == len(source) and zf.read(entry) == source, "different helper in App zip")

        # Confirm the signed resource inventory names the exact helper bytes.
        # The macOS codesign verification remains a separate, required CI step.
        name = "Pack.app/Contents/_CodeSignature/CodeResources"
        manifests = [entry for entry in zf.infolist() if entry.filename.casefold() == name.casefold()]
        require(len(manifests) == 1 and manifests[0].orig_filename == name,
                "missing or ambiguous resource inventory")
        require(0 < manifests[0].file_size <= 2_097_152, "unexpected resource inventory size")
        resources = plistlib.loads(zf.read(manifests[0]))
        record = resources["files2"]["Resources/freefall-preview.py"]
        require(record.get("hash2") == hashlib.sha256(source).digest(), "unsealed trial helper")


# Observe the trusted source, not anything loaded from the archive. This is
# regression evidence for both fixtures, not a substitute for OS isolation.
OBSERVE = r"""
import runpy
import sys
sys.argv = sys.argv[1:]
events = {
    "socket.connect", "socket.bind", "socket.getaddrinfo", "socket.gethostbyname",
    "subprocess.Popen", "os.system", "os.exec", "os.spawn", "os.posix_spawn",
    "os.fork", "ctypes.dlopen",
}
desktop_modules = {
    "AppKit", "AVFoundation", "CoreGraphics", "Quartz", "ScreenCaptureKit",
    "pyautogui", "pynput", "sounddevice",
}
blocked = []
def observe(event, args):
    if (event in events or
            (event == "import" and args[0].split(".", 1)[0] in desktop_modules)):
        blocked.append(event)
        raise PermissionError("unexpected desktop, process, or network operation")
sys.addaudithook(observe)
runpy.run_path(sys.argv[0], run_name="__main__")
if blocked:
    raise SystemExit(3)
"""


def receipt(point, **binding):
    values = dict(**binding, mode="synthetic-read-only", provider="fake:demo", point=point, executed=False)
    return (json.dumps(values, separators=(",", ":")) + "\n").encode("ascii")


def exercise(source: bytes, bound: bool):
    with TemporaryDirectory(prefix="Pack preview acceptance ") as directory:
        script = Path(directory) / "freefall-preview.py"
        script.write_bytes(source)

        def run(*arguments, expect=None, flags=("-I", "-S", "-B")):
            # Match Swift's isolated Python flags and absence of a user environment.
            result = subprocess.run(
                [sys.executable, *flags, str(script), *arguments],
                cwd=directory, env={}, stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5, check=False,
            )
            if expect is None:
                require(result.returncode != 0 and not result.stdout, "unexpected receipt for invalid fixture input")
            else:
                require(result.returncode == 0 and not result.stderr, "fixture failed")
                require(result.stdout == expect, "receipt must consist only of the exact single bound result")

        run(expect=receipt([80, 48]))
        run("unexpected")
        run(flags=("-E", "-s", "-S", "-B"))  # missing -I
        run(flags=("-I", "-B"))              # missing -S
        if bound:
            for window, frame, point, request in [
                ("compose", [160, 96], [80, 48], FIRST),
                ("delivery", [704, 416], [640, 360], NEXT),
                ("compose", [160, 96], [80, 48], NEXT),
            ]:
                expected = receipt(point, version=1, window=window, request=request, frame=frame)
                run("--window", window, "--request", request, expect=expected)
                if request == FIRST or window == "delivery":
                    run("--window", window, "--request", request, expect=expected,
                        flags=("-I", "-S", "-B", "-c", OBSERVE))
            for args in (
                ("--request", FIRST),
                ("--window", "compose"),
                ("--window", "unselected", "--request", FIRST),
                ("--window", "compose", "--request", FIRST[:-1]),
                ("--window", "compose", "--request", FIRST + "0"),
                ("--window", "compose", "--request", FIRST.upper()),
                ("--window", "delivery", "--request", "x" * 32),
                ("--window", "delivery", "--request", FIRST, "extra"),
            ):
                run(*args)
        # Change only the embedded MIT notice, never inject or execute new statements.
        changed = source.replace(b"MIT License", b"Changed License", 1)
        require(changed != source, "missing license for synthetic mismatch test")
        script.write_bytes(changed)
        run()
        if bound:
            run("--window", "compose", "--request", FIRST)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--require-bound", action="store_true", help="also require selected-window request binding")
    parser.add_argument("--app-zip", type=Path, help="verified trial kit's inner Pack.app.zip")
    args = parser.parse_args()
    helper = Path(__file__).resolve().parent / "FreefallFixture/freefall-preview.py"
    require(helper.is_file() and not helper.is_symlink(), "missing source helper")
    source = helper.read_bytes()
    check_sources(source)
    print("PASS Freefall: five upstream files including MIT notice, exact SHA-256 and Git blobs")
    if args.app_zip:
        check_archive(args.app_zip, source)
        print("PASS Freefall: exact trial helper bytes in App archive", hashlib.sha256(source).hexdigest())
        print("PASS Freefall: CodeResources SHA-256 matches the trial helper")
    exercise(source, args.require_bound)
    print("PASS Freefall: legacy receipt, extra argument refusal, altered notice rejection")
    if args.require_bound:
        print("PASS Freefall: three bound receipts, eight invalid requests and altered notice rejected")
        print("PASS Freefall: missing -I/-S rejected; no monitored network, process or desktop event in both samples")


if __name__ == "__main__":
    main()
