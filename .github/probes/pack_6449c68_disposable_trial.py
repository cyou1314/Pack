"""Read-only archive checks and guarded synthetic fixtures for a disposable 6449 trial."""
from collections import Counter
import hashlib
import io
import json
from pathlib import Path
import re
import runpy
import struct
import os
import tempfile
from types import SimpleNamespace
import subprocess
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


# Source line IDs are deliberately bound to one exact zero-cost source blob.
# No trace message, local value, account, exception text or child output is published.
ZERO_SOURCE = "823341486f4ad600a90b7caa420f46032355461c"
ZERO_LINES = {
    "main": {
        500: "SCRIPT_SETUP", 511: "HANDOFF_FIRST_HUB", 512: "HANDOFF_RESERVATION",
        513: "HANDOFF_ROSTER", 514: "HANDOFF_STOP", 515: "HANDOFF_RESTART_HUB",
        516: "HANDOFF_REOPEN", 519: "PRESENCE_FOREIGN_OWNER_HUB", 521: "PRESENCE_ROUTING_HUB",
        524: "ROOM_FIRST_HUB", 525: "ROOM_RESERVATION", 527: "ROOM_RESTART_HUB",
        528: "ROOM_REOPEN", 530: "JOURNAL_SEED", 531: "JOURNAL_EXPORT_HUB",
        532: "JOURNAL_EXPORT", 533: "JOURNAL_ROUND_TRIP", 534: "UNCERTAIN_ROUND_TRIP",
        536: "CLEAN_DESTINATION_HUB", 540: "CORRUPT_RESTORE_STAGE", 541: "CORRUPT_RESTORE_HUB",
        544: "MANUAL_RESTORE_SETUP", 555: "MANUAL_RESTORE_HUB", 560: "RESTORED_ACCOUNT_CHECK",
        565: "RESTORED_TASK_CHECK", 567: "RESTORED_DATABASE_CHECK", 576: "OCCUPIED_RESTORE_STAGE",
        577: "OCCUPIED_RESTORE_HUB", 582: "FINAL_TRIAL_RECEIPT",
    },
    "verify_trial_presence": {
        421: "PRESENCE_CREDENTIAL_CHECK", 423: "PRESENCE_XCTEST", 426: "PRESENCE_WITNESS",
        432: "PRESENCE_CLOCK",
    },
    "verify_chat_destination": {
        482: "CHAT_DB_BEFORE", 484: "CHAT_XCTEST", 487: "CHAT_WITNESS",
        488: "CHAT_DB_AFTER", 495: "CHAT_VISIBILITY",
    },
    "uncertain_dispatch_copy": {
        255: "UNCERTAIN_FIXTURE_HUBS", 257: "UNCERTAIN_CREDENTIAL_CHECK",
        270: "UNCERTAIN_SOURCE_EXPORT", 276: "UNCERTAIN_DESTINATION_IMPORT",
        280: "UNCERTAIN_DESTINATION_REOPEN", 284: "UNCERTAIN_RESTORED_TASK_CHECK",
    },
}
ZERO_JOURNAL = {
    item: item.replace("-", "_").upper() for item in (
        "seed", "publish-a", "stage-b", "adopt-b", "restart-b", "offline", "interrupt",
        "lost-ack", "reconnect-b", "retry-a", "rollback", "stage-c", "verify-c",
        "uncertain-publish", "uncertain-stage", "manual-stage",
    )
}
ZERO_PHASES = {"SCRIPT_LOAD", "FINISHED", "UNAVAILABLE"} | {
    value for lines_map in ZERO_LINES.values() for value in lines_map.values()
} | {
    f"JOURNAL_{segment}_{phase}" for segment in ("XCTEST", "WITNESS") for phase in ZERO_JOURNAL.values()
} | {
    f"UNCERTAIN_{segment}_{phase}" for segment in ("XCTEST", "WITNESS") for phase in ("SOURCE", "DESTINATION")
}
ZERO_RESULT = {
    "ASSUMPTION_REJECTED", "IO_ERROR", "OTHER_EXCEPTION", "PERMISSION_MESSAGE",
    "PYTHON_IMPORT", "STOP_WITHOUT_EXCEPTION_RECORD", "SUBPROCESS_EXIT",
    "SUBPROCESS_TIMEOUT", "UNEXPECTED_EXIT", "OK",
}


def zero_label(function, line, phase):
    fixed = ZERO_LINES.get(function, {}).get(line)
    if fixed:
        return fixed
    if function == "swift_fixture" and line in (237, 239) and isinstance(phase, str) and phase in ZERO_JOURNAL:
        return "JOURNAL_" + ("XCTEST_" if line == 237 else "WITNESS_") + ZERO_JOURNAL[phase]
    if function == "queue" and line in (262, 266) and phase in ("source", "destination"):
        return "UNCERTAIN_" + ("XCTEST_" if line == 262 else "WITNESS_") + phase.upper()
    return None


def zero_failure(error):
    if isinstance(error, subprocess.TimeoutExpired):
        return "SUBPROCESS_TIMEOUT"
    if isinstance(error, subprocess.CalledProcessError):
        return "SUBPROCESS_EXIT"
    if isinstance(error, PermissionError):
        return "PERMISSION_MESSAGE"
    if isinstance(error, ImportError):
        return "PYTHON_IMPORT"
    if isinstance(error, AssertionError):
        return "ASSUMPTION_REJECTED"
    if isinstance(error, OSError):
        return "IO_ERROR"
    if isinstance(error, SystemExit):
        return "UNEXPECTED_EXIT"
    return "OTHER_EXCEPTION"


def zero_source(script):
    source = Path(script).resolve(strict=True)
    raw = source.read_bytes()
    blob = hashlib.sha1(f"blob {len(raw)}\0".encode() + raw).hexdigest()
    need(blob == ZERO_SOURCE and source.name == "test-mac-trial-zero-cost.py")
    return source


def presence_command(source):
    return ["swift", "test", "--package-path", str(source.parent), "--skip-build",
            "--filter", "HubPresenceTests.testPackagedHubPresence"]


def zero_observe(script, kit, state):
    source = zero_source(script)
    original_argv, original_trace = sys.argv, sys.gettrace()
    # State stays in the same private temporary directory as the test's discarded output.
    with Path(state).open("x", encoding="ascii", buffering=1) as receipt:
        seen = set()
        newest = None

        def entered(label):
            nonlocal newest
            if label and label not in seen:
                receipt.write("STEP " + label + "\n")
                seen.add(label)
                newest = label

        def source_line(frame, event, _arg):
            if event == "line":
                entered(zero_label(frame.f_code.co_name, frame.f_lineno, frame.f_locals.get("phase")))
            return source_line

        def select_frame(frame, event, _arg):
            if event == "call" and frame.f_code.co_filename == str(source):
                return source_line
            return None

        entered("SCRIPT_LOAD")
        sys.argv = [str(source), kit]
        try:
            sys.settrace(select_frame)
            runpy.run_path(str(source), run_name="__main__")
        except BaseException as error:
            if (newest == "PRESENCE_XCTEST" and isinstance(error, subprocess.CalledProcessError)
                    and error.cmd == presence_command(source) and -128 <= error.returncode <= 255):
                receipt.write(f"CHILD_EXIT {error.returncode}\n")
            receipt.write("RESULT " + zero_failure(error) + "\n")
            raise SystemExit(1) from None
        else:
            if "FINAL_TRIAL_RECEIPT" not in seen:
                receipt.write("RESULT UNEXPECTED_EXIT\n")
                raise SystemExit(1)
            entered("FINISHED")
            receipt.write("RESULT OK\n")
        finally:
            sys.settrace(original_trace)
            sys.argv = original_argv


def read_zero_state(state):
    fallback = ("UNAVAILABLE", "STOP_WITHOUT_EXCEPTION_RECORD", None)
    try:
        with Path(state).open("rb") as source:
            data = source.read(4097)
        if len(data) > 4096:
            raise ValueError
        rows = data.decode("ascii").splitlines()
        if not rows or rows[0] != "STEP SCRIPT_LOAD":
            raise ValueError
        result = rows.pop()[7:] if rows[-1].startswith("RESULT ") else "STOP_WITHOUT_EXCEPTION_RECORD"
        child = None
        if rows and rows[-1].startswith("CHILD_EXIT "):
            value = rows.pop()[11:]
            if not re.fullmatch(r"-?[0-9]{1,3}", value) or not -128 <= int(value) <= 255 or int(value) == 0:
                raise ValueError
            child = int(value)
        steps = []
        for row in rows:
            key, sep, item = row.partition(" ")
            if (key, sep) != ("STEP", " ") or item not in ZERO_PHASES - {"UNAVAILABLE"} or item in steps:
                raise ValueError
            steps.append(item)
        if result not in ZERO_RESULT or not steps or (result == "OK") != (steps[-1] == "FINISHED"):
            raise ValueError
        if result == "OK" and "FINAL_TRIAL_RECEIPT" not in steps:
            raise ValueError
        if child is not None and (steps[-1], result) != ("PRESENCE_XCTEST", "SUBPROCESS_EXIT"):
            raise ValueError
        return steps[-1], result, child
    except (OSError, ValueError):
        return fallback


def zero_status(state):
    step, result, _ = read_zero_state(state)
    print(step, result)


def presence_result(state, log):
    step, result, child = read_zero_state(state)
    if (step, result) != ("PRESENCE_XCTEST", "SUBPROCESS_EXIT") or child is None:
        return "UNKNOWN", 0, 0, 0, 0, "NOT_REACHED", "NO_CONTROL"
    try:
        with Path(log).open("rb") as source:
            raw = source.read(1024 * 1024 + 1)
    except OSError:
        return str(child), 0, 0, 0, 0, "NO_LOG", "NO_CONTROL"
    if len(raw) > 1024 * 1024:
        # Absence of a marker cannot be inferred from a partial output window.
        return str(child), 0, 0, 0, 0, "OUTPUT_BUDGET", "NO_CONTROL"
    clean = re.sub(rb"\x1b\[[0-9;]*m", b"", raw)
    events = Counter(re.findall(rb"^Test Case '-\[PackCoreTests\.HubPresenceTests testPackagedHubPresence\]' (started|passed|failed|skipped)\b",
                                clean, flags=re.M))
    counts = tuple(events[key] for key in (b"started", b"passed", b"failed", b"skipped"))
    any_xctest = (any(counts) or b"Test Case " in clean or b"Test Suite " in clean
                  or b"Test run started" in clean or b"Test run with " in clean)
    lower = clean.lower()
    nested = re.search(rb"\bsandbox-exec:\s*sandbox_apply(?:_container)?:\s*operation not permitted\b", lower)
    if nested and not any_xctest:
        return str(child), *counts, "EXPLICIT_SANDBOX_APPLY_DENIAL", "DIRECT_CONTROL"
    if any_xctest:
        return str(child), *counts, "XCTEST_OUTPUT_OBSERVED", "NO_CONTROL"
    if b"xcrun: error:" in lower or b"xcode-select: error:" in lower:
        return str(child), *counts, "TOOLCHAIN_DIAGNOSTIC", "NO_CONTROL"
    if b"test bundle" in lower and any(x in lower for x in (b"not found", b"unable to load", b"could not load")):
        return str(child), *counts, "TEST_BUNDLE_DIAGNOSTIC", "NO_CONTROL"
    return str(child), *counts, "NO_XCTEST_EVIDENCE", "NO_CONTROL"


def presence_details(state, log):
    print(*presence_result(state, log))


def presence_control(script, kit, state, log, host_arg, compiled_root):
    need(presence_result(state, log)[-1] == "DIRECT_CONTROL")
    source = zero_source(script)
    host = Path(host_arg)
    need(host.is_absolute())
    host = host.resolve(strict=True)
    need(host.name == "xctest" and str(host).startswith("/Applications/Xcode")
         and ".app/Contents/Developer/" in str(host) and host.is_file() and os.access(host, os.X_OK))
    build = (source.parent / ".build").resolve(strict=True)
    need(build == Path(compiled_root).resolve(strict=True) and build.is_dir()
         and build.is_relative_to(source.parent) and not (source.parent / ".build").is_symlink())
    bundle = (build / "debug/PackAppPackageTests.xctest").resolve(strict=True)
    need(bundle.is_relative_to(build) and bundle.name == "PackAppPackageTests.xctest" and bundle.is_dir())
    test_executable = bundle / "Contents/MacOS/PackAppPackageTests"
    need(test_executable.is_file() and not test_executable.is_symlink() and os.access(test_executable, os.X_OK))
    trial = Path(kit).resolve(strict=True)
    hub = trial / "Hub"
    launcher = runpy.run_path(str(trial / "trial-launch.py"))
    native = runpy.run_path(str(source))["verify_trial_presence"]
    subprocess_count = 0
    native_summary = None

    with tempfile.TemporaryDirectory(prefix="pack-trial-zero-cost-", dir=os.environ["TMPDIR"]) as owned:
        root = Path(owned)
        routing = root / "chat-destination"
        sibling = root / "other-presence-owner"
        private_log = root / "private-hub.log"

        def direct(argv, *, env, check, timeout):
            nonlocal subprocess_count, native_summary
            need(argv == presence_command(source) and check is True and timeout == 120
                 and env.get("PACK_TEST_LOCAL_PRESENCE") == str(routing) and subprocess_count == 0)
            subprocess_count += 1
            # This outer Python is invoked under the unchanged App/Freefall execution fence.
            with tempfile.TemporaryFile(dir=root) as capture:
                result = subprocess.run([str(host), "-XCTest", "PackCoreTests.HubPresenceTests/testPackagedHubPresence",
                                         str(bundle)], env=env, stdin=subprocess.DEVNULL, stdout=capture,
                                        stderr=subprocess.STDOUT, check=False, timeout=timeout)
                need(os.fstat(capture.fileno()).st_size <= 64 * 1024)
                capture.seek(0)
                rows = capture.read().decode("utf-8", errors="replace").splitlines()
            pattern = re.compile(r"^Test Case '-\[([^]]+)\]' (started|passed|skipped|failed)\b")
            all_events = [m.groups() for row in rows if (m := pattern.match(row))]
            selector = "PackCoreTests.HubPresenceTests testPackagedHubPresence"
            need(result.returncode == 0 and all_events == [(selector, "started"), (selector, "passed")])
            native_summary = "DIRECT_PRESENCE_CASE_PASS"
            return result

        with launcher["running_hub"](sys.executable, hub, sibling, private_log):
            pass
        with launcher["running_hub"](sys.executable, hub, routing, private_log):
            globals_ = native.__globals__
            original = globals_["subprocess"]
            globals_["subprocess"] = SimpleNamespace(run=direct)
            try:
                native(hub, routing)
            finally:
                globals_["subprocess"] = original
        need(subprocess_count == 1 and native_summary == "DIRECT_PRESENCE_CASE_PASS")
    print("DIRECT_PRESENCE_CONTROL_PASS")


if __name__ == "__main__":
    commands = {"archive": archive, "preflight": preflight, "packaged": packaged, "build-class": build_class,
                "zero-observe": zero_observe, "zero-status": zero_status,
                "presence-details": presence_details, "presence-control": presence_control}
    if not __debug__ or len(sys.argv) < 2 or sys.argv[1] not in commands:
        raise SystemExit("Unsupported disposable proof mode")
    commands[sys.argv[1]](*sys.argv[2:])
