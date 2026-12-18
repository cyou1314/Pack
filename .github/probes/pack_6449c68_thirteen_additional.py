"""Exact 6449, thirteen App-independent test receipts on a disposable ARM64 runner."""
from collections import Counter
import hashlib
import os
from pathlib import Path
import platform
import re
import socket
import stat
import subprocess
import sys
import tempfile

PRODUCT = "6449c684018670f37af826a3ce9eec8124f20bd8"
TREE = "7a2f7f316fd150a7b5345397b9f3edc13f01fd93"
TEST_FILES = (
    ("WorkspaceHistoryTests", "fac87b8d03308a12cf98bdbac811e116025e8dd8", (
        "testReopeningTrialWindowKeepsOneWriterAndDismissalInvalidatesPendingInspection",
        "testRandomTicketsAreNotChangesAndOnlyChangedBlocksAreUploaded",
        "testIncompleteBackupLostAckAndDuplicateListing",
        "testWrongAccountCorruptionAndMissingParentsFailClosed",
        "testHealthyNewDraftCannotReplaceOnlySurvivingLocalDraft",
        "testRemoteEditDuringResolutionInvalidatesFinalManifestPublication",
        "testPublishedBytesAlwaysLeaveRoomForTheJournalMarker",
        "testRestoredBaselineUsesSanitizedBodyAndMatchingOperationOnly",
    )),
    ("WorkspaceCoordinatorTests", "2a77d0f17724535081610fe239878ff6755f8012", (
        "testRetentionReadRecheckPinsBothBranchesAndPhysicalCopies",
        "testCoordinatorNeverRetriesHubExportOrPublishesAfterStop",
        "testLegacyHandoffListIsReadOnlyApprovalIsSingleUseAndLosingAckDoesNotReplay",
    )),
    ("AgentPrivateExtensionCatalogTests", "6fa5f8225e15e55c36f92525e456001badf5b8bc", (
        "testPrivateVersionKeepsRepositoryIdentityAndCanBeRecovered",
        "testWriteStopsWhenTheRepositoryBecomesPublic",
    )),
)
CASES = tuple((suite, method) for suite, _, methods in TEST_FILES for method in methods)
EVENT = re.compile(r"^Test Case '-\[([^]]+)\]' (started|passed|skipped|failed)\b")
PROFILE = r"""(version 1)
(allow default)
(deny network-outbound)
(deny process-exec (literal "/usr/bin/open"))
(deny process-exec (regex #"/PackApp$"))
(deny process-exec (regex #"/Freefall[.]app/Contents/MacOS/"))
(deny process-exec (regex #"/forbidden-harmless-exec-witness$"))
"""


def need(condition, marker):
    if not condition:
        raise ValueError(marker)


def blob(raw):
    return hashlib.sha1(f"blob {len(raw)}\0".encode() + raw).hexdigest()


def env_for(home, cache_root):
    for folder in (home, cache_root):
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    for name in ("tmp", "cache", "config", "modules"):
        (cache_root / name).mkdir(mode=0o700, exist_ok=True)
    env = {k: os.environ[k] for k in ("DEVELOPER_DIR", "RUNNER_TRACKING_ID") if k in os.environ}
    return dict(env, PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin", LANG="en_US.UTF-8",
                HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(cache_root / "tmp"),
                XDG_CACHE_HOME=str(cache_root / "cache"), XDG_CONFIG_HOME=str(cache_root / "config"),
                CLANG_MODULE_CACHE_PATH=str(cache_root / "modules"), GIT_CONFIG_NOSYSTEM="1")


def resolve_tool(argv, *, cwd, env):
    r = subprocess.run(argv, cwd=cwd, env=env, capture_output=True, check=True, timeout=45)
    need(len(r.stdout) < 4096, "TOOL_DISCOVERY_OUTPUT")
    return Path(r.stdout.decode().strip())


def guarded_capture(argv, *, cwd, env, root, timeout):
    with tempfile.TemporaryFile(dir=root) as capture:
        result = subprocess.run(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                stdout=capture, stderr=subprocess.STDOUT, timeout=timeout)
        need(os.fstat(capture.fileno()).st_size <= 64 * 1024, "TEST_OUTPUT_BUDGET")
        capture.seek(0)
        rows = capture.read().decode("utf-8", errors="replace").splitlines()
    return result.returncode, rows


def exact_case(rows, status, suite, method):
    events = [m.groups() for row in rows if (m := EVENT.match(row))]
    expected = "PackCoreTests." + suite + " " + method
    return status == 0 and events == [(expected, "started"), (expected, "passed")]


def protect(root, python, env, product):
    profile = root / "case.sb"
    profile.write_text(PROFILE, encoding="ascii")
    cmd = ["/usr/bin/sandbox-exec", "-f", str(profile)]
    witness = root / "forbidden-harmless-exec-witness"
    witness.write_text("#!/bin/sh\nexit 0\n", encoding="ascii")
    witness.chmod(0o700)
    good, _ = guarded_capture([str(witness)], cwd=product, env=env, root=root, timeout=10)
    need(good == 0, "WITNESS_POSITIVE")
    allowed, _ = guarded_capture(cmd + ["/usr/bin/true"], cwd=product, env=env, root=root, timeout=10)
    need(allowed == 0, "GUARD_POSITIVE")
    check = ("import errno,os,sys\n"
             "try: os.posix_spawn(sys.argv[1],[sys.argv[1]],{})\n"
             "except OSError as e: assert e.errno in (errno.EPERM,errno.EACCES)\n"
             "else: raise SystemExit(1)\n")
    denied, _ = guarded_capture(cmd + [str(python), "-I", "-S", "-B", "-c", check, str(witness)],
                               cwd=product, env=env, root=root, timeout=10)
    need(denied == 0, "EXEC_DENIAL_NOT_PROVEN")
    # A private loopback listener is just a harmless positive/negative sandbox
    # witness. No request bytes, credentials or public network are involved.
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(2)
        port = listener.getsockname()[1]
        with socket.create_connection(("127.0.0.1", port), timeout=3):
            pass
        listener.accept()[0].close()
        connect = ("import errno,socket,sys\n"
                   "try:\n"
                   "    with socket.create_connection(('127.0.0.1',int(sys.argv[1])),timeout=3): pass\n"
                   "except OSError as e: assert e.errno in (errno.EPERM,errno.EACCES)\n"
                   "else: raise SystemExit(1)\n")
        blocked, _ = guarded_capture(cmd + [str(python), "-I", "-S", "-B", "-c", connect, str(port)],
                                    cwd=product, env=env, root=root, timeout=10)
        need(blocked == 0, "OUTBOUND_DENIAL_NOT_PROVEN")
    print("GUARD PASS: exact disposable runner; forbidden harmless spawn and outbound loopback were denied", flush=True)
    return cmd


def main(product_arg, root_arg):
    stage = "HOST_GATE"
    try:
        need(__debug__ and sys.flags.isolated and sys.flags.dont_write_bytecode
             and sys.platform == "darwin" and platform.machine() == "arm64"
             and os.environ.get("GITHUB_ACTIONS") == "true"
             and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted", stage)
        product = Path(product_arg).resolve(strict=True)
        root = Path(root_arg).resolve(strict=True)
        runner = Path(os.environ["RUNNER_TEMP"]).resolve(strict=True)
        need(root.parent == runner and root.stat().st_uid == os.getuid()
             and stat.S_IMODE(root.stat().st_mode) == 0o700, "PRIVATE_RUNNER_ROOT")
        env = env_for(root / "build-home", root / "build-env")
        stage = "SOURCE_GATE"
        git = ["/usr/bin/git", "-C", str(product)]
        def get(*args):
            return subprocess.check_output(git + list(args), cwd=product, env=env, timeout=20, text=True).strip()
        need(get("rev-parse", "HEAD") == PRODUCT and get("rev-parse", "HEAD^{tree}") == TREE
             and not get("status", "--porcelain=v1", "--untracked-files=all"), stage)
        need(not (product / "app/.build").exists() and not (product / "app/.build").is_symlink(), "SOURCE_BUILD_DIR_PRESENT")
        need(len(CASES) == 13 and len(set(CASES)) == 13, "SELECTED_INVENTORY")
        for suite, checksum, methods in TEST_FILES:
            path = product / "app/Tests/PackCoreTests" / f"{suite}.swift"
            data = path.read_bytes()
            need(blob(data) == checksum, "TEST_BYTE_MISMATCH")
            for method in methods:
                token = rb"\bfunc " + method.encode() + rb"\s*\("
                need(len(re.findall(token, data)) == 1, "TEST_SOURCE_NOT_UNIQUE")
        print(f"SOURCE PASS: {PRODUCT} tree {TREE}; selected inventory=13", flush=True)

        stage = "COMPILE_ONLY"
        scratch = root / "build"
        args = ["/usr/bin/swift", "build", "--package-path", "app", "--scratch-path", str(scratch)]
        with tempfile.TemporaryFile(dir=root) as capture:
            proc = subprocess.run(args + ["--build-tests"], cwd=product, env=env,
                                  stdout=capture, stderr=subprocess.STDOUT, timeout=525)
            need(proc.returncode == 0, stage)
        print("COMPILE PASS: clean normal Swift build, no App or tests invoked by compile", flush=True)

        stage = "XCTEST_DISCOVERY"
        bin_path = resolve_tool(args + ["--show-bin-path"], cwd=product, env=env).resolve(strict=True)
        host = resolve_tool(["/usr/bin/xcrun", "--find", "xctest"], cwd=product, env=env).resolve(strict=True)
        bundle = (bin_path / "PackAppPackageTests.xctest").resolve(strict=True)
        need(host.name == "xctest" and str(host).startswith("/Applications/Xcode")
             and ".app/Contents/Developer/" in str(host) and os.access(host, os.X_OK)
             and bundle.is_relative_to(scratch) and bundle.name == "PackAppPackageTests.xctest"
             and (bundle / "Contents/MacOS/PackAppPackageTests").is_file(), stage)
        stage = "FENCE_WITNESS"
        cmd = protect(root, Path(sys.executable).resolve(strict=True), env, product)
        passed = []
        for index, (suite, method) in enumerate(CASES, 1):
            stage = f"PackCoreTests.{suite}/{method}"
            own = root / f"case-{index:02d}"
            case_env = env_for(own / "home", own / "env")
            print(f"CASE START {stage}", flush=True)
            status, rows = guarded_capture(cmd + [str(host), "-XCTest", stage, str(bundle)],
                                           cwd=product, env=case_env, root=own, timeout=45)
            need(exact_case(rows, status, suite, method), "NOT_EXACT_SINGLE_PASS")
            passed.append((suite, method))
            print(f"CASE PASS {stage} executed=1 passed=1 skipped=0", flush=True)
        need(tuple(passed) == CASES, "FINAL_COUNTS")
        counts = Counter(suite for suite, method in passed)
        need(counts == {"WorkspaceHistoryTests": 8, "WorkspaceCoordinatorTests": 3,
                        "AgentPrivateExtensionCatalogTests": 2}, "FINAL_PARTITIONS")
        need(get("rev-parse", "HEAD") == PRODUCT and not get("status", "--porcelain=v1", "--untracked-files=all"),
             "PRODUCT_CHANGED")
        print("THIRTEEN ADDITIONAL PASS: history=8 coordinator=3 private-catalog=2; executed=13 passed=13 skipped=0")
        return 0
    except (ValueError, OSError, subprocess.SubprocessError, KeyError):
        # stage is fixed or one exact reviewed case; the exception text can contain a private path.
        print(f"::error::Thirteen-case gate stopped at {stage}; no raw process output exported.")
        return 1


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit(1)
    raise SystemExit(main(*sys.argv[1:]))
