"""Read-only checks for one disposable 6449c68 trial kit. Never load package code."""
from collections import Counter
import hashlib
import io
import json
from pathlib import Path
import re
import runpy
import struct
import sys
from zipfile import ZipFile

PRODUCT = "6449c684018670f37af826a3ce9eec8124f20bd8"
TREE = "7a2f7f316fd150a7b5345397b9f3edc13f01fd93"
REQUIRED = {
    "app/Start-Pack-Trial.command": "Start-Pack-Trial.command",
    "app/trial-launch.py": "trial-launch.py",
    "app/trial-upgrade.py": "trial-upgrade.py",
    **{f"hub/{name}": f"Hub/{name}" for name in (
        "hub.py", "collaboration_policy.py", "collaboration_store.py",
        "collaboration_task_adapter.py", "room_team.py", "workspace_snapshot.py",
        "workspace_presence.py", "mac-trial.py",
    )},
}
PREFLIGHT = (
    "PACK_TRIAL_DOCTOR=READY", "DEPENDENCIES=INSTALL_ON_START",
    "READINESS_SCOPE=THIS_LOCAL_TRIAL_ONLY", "SHARED_TRUSTED_HUB=UNVERIFIED_DISABLED",
    "CROSS_DEVICE_PAID_AUTHORITY=NOT_GRANTED", "GOOGLE_AND_PROVIDER_CHECK=NOT_PERFORMED",
)
TESTS = (
    "HubPresenceTests testPackagedHubPresence",
    "ChatMediaTests testPackagedAttachmentDestination",
    "AgentLongTaskQueueTests testPackagedUncertainDispatchCopy",
    "AgentLongTaskQueueTests testPackagedUncertainDispatchCopy",
)
TRIAL = (
    "PASS trial presence: actual packaged Hub; two signing clients; replay, foreign owner/workspace, dispatcher and revoked device denied",
    "PASS chat destination: local-only source, one confirmed image linked, no duplicate or retry post",
    "PASS restored uncertain dispatch: source calls [1,2], distinct restored workspace same origin/steps; destination calls [], credential reads 0, unknown reservation preserved; no provider calls",
    "PASS packaged trial: two synthetic Agents, idempotent reservation, task-card reopen, cancellation, selected roster and review queue, zero model calls",
)
MIGRATION = (
    "PASS upgrade retry guard: later SQLite receipt, same-size attachment, changed prepared copy and unpinned handover blocked; both trees and record retained",
    "PASS upgrade ownership: same release, separate packages; stale doctor/launch/retry/rollback blocked; owner rollback kept both workspaces",
    "PASS upgrade startup fence: recorded before Hub start; uncertain launch stops rollback without claiming successful opening",
    "PASS upgraded full restore: forged ownership rejected; real swap kept destination mark and data; startup recorded and subsequent doctor ready",
    "PASS migration: previous Hub data, interrupted switch retry, old-version fence, pre-open rollback, same task and form receipt, and retained backup",
)


def need(condition):
    if not condition:
        raise ValueError("required receipt, revision or archive property not satisfied")


def lines(path):
    return Path(path).read_text(encoding="utf-8", errors="replace").splitlines()


def exactly(rows, *expected):
    counts = Counter(rows)
    need(all(counts[x] == 1 for x in expected))


def mach_minimum(data):
    need(len(data) >= 32)
    magic, cpu, subtype, typ, ncmds, size, _flags, _reserved = struct.unpack_from("<8I", data)
    need((magic, cpu, subtype & 0x00FFFFFF, typ) == (0xFEEDFACF, 0x0100000C, 0, 2))
    need(0 < ncmds <= 1024 and size <= 1024 * 1024 and 32 + size <= len(data))
    offset, end = 32, 32 + size
    minima = []
    for _ in range(ncmds):
        need(offset + 8 <= end)
        command, length = struct.unpack_from("<2I", data, offset)
        need(length >= 8 and length % 8 == 0 and offset + length <= end)
        if command == 0x32:
            need(length >= 24)
            platform, minimum, _sdk, ntools = struct.unpack_from("<4I", data, offset + 8)
            need(platform == 1 and length == 24 + ntools * 8)
            minima.append(minimum)
        offset += length
    need(offset == end and minima == [14 << 16])


def sha(data):
    return hashlib.sha256(data).hexdigest()


def archive(product, outer, relocated, run, attempt, expected_digest):
    """Attest this runner's transient outer ZIP; digest is a build receipt, not an independent trust anchor."""
    product, outer, relocated = (Path(v).resolve(strict=True) for v in (product, outer, relocated))
    verifier = runpy.run_path(str(product / "installer/verify_trial_artifact.py"))
    receipt = verifier["verify"](outer, expected_digest, PRODUCT, int(run), int(attempt))
    need(len(receipt["files"]) == 17 and receipt["minimum_macos"] == "14.0")
    need(receipt["architecture"] == "arm64" and not receipt["signature_verified"] and not receipt["release_verified"])
    prefix = "Pack-First-Run/"
    with ZipFile(outer) as outer_zip:
        need(outer_zip.testzip() is None)
        inner_data = outer_zip.read("Pack-First-Run.zip")
    need(sha(inner_data) == receipt["kit_sha256"])
    with ZipFile(io.BytesIO(inner_data)) as inner:
        need(inner.testzip() is None)
        disk_files = {p.relative_to(relocated).as_posix() for p in relocated.rglob("*") if p.is_file()}
        need(disk_files == set(receipt["files"]) | {"SHA256SUMS"})
        for name in disk_files:
            disk = relocated / name
            need(not disk.is_symlink() and inner.read(prefix + name) == disk.read_bytes())
        for source, packaged in REQUIRED.items():
            need(inner.read(prefix + packaged) == (product / source).read_bytes())
        app_data = inner.read(prefix + "Pack.app.zip")
        wheels_data = inner.read(prefix + "Hub/wheelhouse.zip")
    with ZipFile(io.BytesIO(app_data)) as app:
        need(app.testzip() is None)
        # The original product's bundled resource remains byte-for-byte data only.
        need(app.read("Pack.app/Contents/Resources/freefall-preview.py") ==
             (product / "app/FreefallFixture/freefall-preview.py").read_bytes())
        mach_minimum(app.read("Pack.app/Contents/MacOS/PackApp"))
    with ZipFile(io.BytesIO(wheels_data)) as wheels:
        wheel_files = verifier["files_in"](wheels)
        need(wheels.testzip() is None and bool(wheel_files))
        need(all("/" not in name and name.endswith(".whl") for name in wheel_files))
        for name in wheel_files:
            with ZipFile(io.BytesIO(wheels.read(name))) as wheel:
                verifier["files_in"](wheel)
                need(wheel.testzip() is None)
    # Fixed keys only: never emit paths, raw logs, links, environment or test input.
    print("PACKAGE_BYTES=" + json.dumps({
        "product": PRODUCT, "tree": TREE, "run": int(run), "attempt": int(attempt),
        "architecture": "arm64", "minimum_macos": "14.0",
        "manifest_files": 17, "exact_source_files": 11, "wheel_count": len(wheel_files),
        "outer_bytes": receipt["bytes"], "outer_local_sha256": expected_digest,
        "inner_sha256": receipt["kit_sha256"], "app_sha256": sha(app_data),
        "hub_wheelhouse_sha256": sha(wheels_data),
    }, sort_keys=True))


def preflight(check, doctor, root):
    exactly(lines(check), "试用包校验通过。")
    rows = lines(doctor)
    exactly(rows, *PREFLIGHT)
    need("PACK_TRIAL_DOCTOR=BLOCKED" not in rows and "DEPENDENCIES=READY" not in rows)
    need(all(not (Path(root) / name).exists() and not (Path(root) / name).is_symlink()
             for name in ("Pack-Trial", ".trial-runtime")))
    print("PREFLIGHT PASS: archived command check and doctor; no workspace or runtime initialized")


def packaged(natural, zero, migration):
    exactly(lines(natural),
            "PASS local trial preflight: no workspace writes, shared scope unverified, no cross-device paid authority",
            "PASS archive and wheel tamper rejection, verified App cache, launch lock, offline dependencies and isolated restart")
    zero_rows = lines(zero)
    events = []
    pattern = re.compile(r"^Test Case '-\[PackCoreTests\.([^]]+)\]' (started|passed|failed)\b")
    for row in zero_rows:
        match = pattern.match(row)
        if match and match[1] in TESTS:
            events.append((match[1], match[2]))
    need(events == [(name, state) for name in TESTS for state in ("started", "passed")])
    exactly(zero_rows, *TRIAL)
    exactly(lines(migration), *MIGRATION)
    print("PACKAGED PASS: presence=1 attachment=1 uncertain=2; synthetic migration and rollback receipts=5")


def build_class(log):
    """Emit an allowlisted symptom only; no paths, compiler lines, or guessed cause."""
    budget = 256 * 1024
    with open(log, "rb") as source:
        head = source.read(budget)
        source.seek(max(len(head), source.seek(0, 2) - budget))
        tail = source.read(budget)
    scanned = (head + b"\n" + tail).lower()
    checks = (
        ("SYSTEM_RESOURCE", (b"no space left on device", b"cannot allocate memory",
                             b"resource temporarily unavailable", b"killed due to memory pressure")),
        ("TOOLCHAIN_SETUP", (b"xcode-select: error:", b"xcrun: error:",
                             b"invalid active developer path", b"license agreements have not been accepted",
                             b"unable to load standard library")),
        ("SANDBOX_MESSAGE", (b"sandbox-exec:", b"sandbox_apply:", b"sandbox: deny")),
        ("MANIFEST_DIAGNOSTIC", (b"invalid manifest", b"manifest parse error",
                                 b"failed to compile package manifest")),
        ("LINKER_DIAGNOSTIC", (b"link command failed with exit code", b"undefined symbols for architecture",
                               b"ld: library not found")),
        ("COMPILER_SIGNAL", (b"compile command failed due to signal", b"swift-frontend terminated with signal")),
    )
    for category, tokens in checks:
        if any(token in scanned for token in tokens):
            print(category)
            return
    if re.search(rb"\.swift:[0-9]+:[0-9]+:\s*(?:fatal )?error:", scanned):
        print("SWIFT_SOURCE_DIAGNOSTIC")
    elif b"operation not permitted" in scanned or b"permission denied" in scanned:
        print("PERMISSION_MESSAGE")
    else:
        print("UNCLASSIFIED")


if __name__ == "__main__":
    commands = {"archive": archive, "preflight": preflight, "packaged": packaged, "build-class": build_class}
    if not __debug__ or len(sys.argv) < 2 or sys.argv[1] not in commands:
        raise SystemExit("Unsupported disposable proof mode")
    commands[sys.argv[1]](*sys.argv[2:])
