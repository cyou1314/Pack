"""Two explicitly selected, no-account Pack workflow fixtures on a disposable Mac."""
from pathlib import Path
import os
import re
import socket
import subprocess
import sys
import tempfile
import time

CASES = (
    ("movie", "PackCoreTests.ChatMediaTests/testRecoveredChatMovieRequiresExplicitCopyBeforeWorkspaceBackup",
     "PASS chat-to-backup fixture: one synthetic MP4, explicit local copy, fresh recovery review, byte-exact export and decoded frames"),
    ("extension", "PackCoreTests.AgentCollaborationRoundTripTests/testLocalExtensionCanStopWithoutCatalogAndRestoreExactPin",
     "PASS isolated catalog outage: stop reads no catalog, restore recovers exact pin, original chat and tasks unchanged"),
)
PINNED_BASE = "d7435f4fdb4fe846f047ab9c42197fe23f3c83d0"
PINNED_CHECKOUT = "6449c684018670f37af826a3ce9eec8124f20bd8"
PINNED_TREE = "7a2f7f316fd150a7b5345397b9f3edc13f01fd93"
BLOBS = {
    "app/Sources/PackApp/WorkspaceHistory.swift": "1e3c813eb87e0ab979cc42f8465be05d983f885f",
    "app/Sources/PackApp/WorkspaceHistoryPanel.swift": "1609fb2096b7974bf6a566f450bc3bbaf716943f",
    "app/Tests/PackCoreTests/WorkspaceCoordinatorTests.swift": "2a77d0f17724535081610fe239878ff6755f8012",
    "hub/test_room_team_tools.py": "41cabd72230b66895097ecc7b5f9b010042f8238",
    "app/Tests/PackCoreTests/ChatMediaTests.swift": "1bc322c8e24659f6150ebd1dd697b5ed06d847a7",
    "app/Tests/PackCoreTests/WorkspaceMediaBackupControllerTests.swift": "fc05ec4cec94a02793594fb9371cc6b865c87e2c",
    "app/Tests/PackCoreTests/AgentCollaborationRoundTripTests.swift": "bc69b3775ade3c8ce9b3604d52b55d4614b1df0f",
    "app/Tests/PackCoreTests/AgentPrivateExtensionCatalogTests.swift": "6fa5f8225e15e55c36f92525e456001badf5b8bc",
}
EVENT = re.compile(r"^Test Case '-\[(PackCoreTests\.\w+) (test\w+)\]' "
                   r"(started|passed|failed|skipped)\b", re.ASCII)
TEST_LIST = re.compile(r"PackCoreTests\.[A-Za-z]\w*/test\w+", re.ASCII)
ONE = re.compile(r"^\s*Executed 1 test, with 0 failures \(0 unexpected\) in ")
LIMIT = 512 * 1024


def require(ok, code):
    if not ok:
        raise SystemExit(code)


def free_loopback():
    # No targeting other processes on port conflicts. The extension's own fixture
    # independently binds numeric 127.0.0.1:8794 before it writes its generated token.
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as port:
            port.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            port.bind(("127.0.0.1", 8794))
    except OSError:
        raise SystemExit("TRIAL_FIXTURE_PORT_NOT_AVAILABLE") from None


def stdout(command, env=None, timeout=20):
    return subprocess.run(command, env=env, text=True, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, timeout=timeout, check=True).stdout


def verify_overlay():
    head = stdout(["git", "rev-parse", "HEAD"]).strip()
    tree = stdout(["git", "rev-parse", "HEAD^{tree}"]).strip()
    parent = stdout(["git", "show", "-s", "--format=%P", "HEAD"]).strip()
    evidence = os.environ["GITHUB_WORKFLOW_SHA"]
    require(head == PINNED_CHECKOUT and tree == PINNED_TREE and parent == PINNED_BASE
            and evidence == os.environ["GITHUB_SHA"] and evidence != head, "EXACT_CHECKOUT_OR_WORKFLOW_WRONG")
    require(os.uname().machine == "arm64", "HOSTED_ARM64_REQUIRED")
    changes = stdout(["git", "diff", "--name-status", PINNED_BASE, "HEAD"]).splitlines()
    require(changes == [f"M\t{path}" for path in sorted(BLOBS)], "INTEGRATED_CANDIDATE_PATHS_WRONG")
    require(not stdout(["git", "status", "--porcelain=v1", "--untracked-files=all"]).strip(),
            "CHECKOUT_NOT_CLEAN")
    for path, digest in sorted(BLOBS.items()):
        want = f"100644 blob {digest}\t{path}"
        require(stdout(["git", "ls-tree", "HEAD", "--", path]).rstrip("\n") == want,
                "CANDIDATE_TREE_OR_MODE_WRONG")
        require(stdout(["git", "hash-object", "--no-filters", "--", path]).strip() == digest,
                "CANDIDATE_BYTES_WRONG")
        print("CHECKOUT_CANDIDATE_BLOB", digest, path, "100644", flush=True)
    print("EXACT_CHECKOUT", head, "tree", tree, "product", PINNED_BASE, "evidence", evidence,
          "pinned_candidate_blobs", len(BLOBS), flush=True)


def isolated_env(folder):
    env = {name: os.environ[name] for name in ("PATH", "DEVELOPER_DIR", "RUNNER_TRACKING_ID")
           if name in os.environ}
    for name in ("home", "tmp"):
        (folder / name).mkdir(mode=0o700)
    env.update(HOME=str(folder / "home"), CFFIXED_USER_HOME=str(folder / "home"),
               TMPDIR=str(folder / "tmp"), GITHUB_ACTIONS="true", LANG="en_US.UTF-8")
    return env


def require_python(env):
    # The fixture uses /usr/bin/env python3 and imports Hub's Python dependencies.
    proof = stdout(["python3", "-I", "-B", "-c",
                    "import platform,sys,fastmcp,uvicorn; "
                    "print(sys.implementation.name, *sys.version_info[:2], platform.machine())"], env)
    require(proof.strip().splitlines()[-1:] == ["cpython 3 12 arm64"], "LOCAL_FIXTURE_PYTHON_WRONG")


def check_inventory(listing):
    tests = [line for line in listing.splitlines() if line.strip()]
    require(len(tests) == len(set(tests)) and all(TEST_LIST.fullmatch(v) for v in tests)
            and all(tests.count(case) == 1 for _, case, _ in CASES), "PAIR_NATIVE_DISCOVERY_WRONG")
    print("NATIVE_DISCOVERY", len(tests), "selected_fixture_count", len(CASES), flush=True)


def parse_channel(text):
    lines = text.splitlines()
    events = []
    phases = []
    anchors = 0
    unexpected = 0
    for i, line in enumerate(lines):
        if line.startswith("Test Case "):
            anchors += 1
            used = EVENT.match(line)
            if used:
                events.append((used[1] + "/" + used[2], used[3]))
            else:
                unexpected += 1
        elif line.startswith("Test Suite 'Selected tests' "):
            anchors += 1
            status = re.match(r"^Test Suite 'Selected tests' (started|passed|failed) at ", line)
            if status:
                phases.append((status[1], lines[i + 1] if i + 1 < len(lines) else ""))
            else:
                unexpected += 1
        elif "Test Case '-[" in line or "Test Suite 'Selected tests' " in line:
            unexpected += 1  # blended fixture output is not a pass record
    return lines, events, phases, anchors, unexpected


def verified_stream(out, err, selected, receipt):
    channels = {"stdout": parse_channel(out), "stderr": parse_channel(err)}
    stems = [key for key, info in channels.items() if info[3]]
    safe = ", ".join(f"{key}={info[3]}/{info[4]}" for key, info in channels.items())
    if len(stems) != 1 or any(info[4] for info in channels.values()):
        return False, "EVENT_STREAM_MISSING_AMBIGUOUS_OR_EMBEDDED", safe
    stem = stems[0]
    _, events, suites, _, _ = channels[stem]
    if events != [(selected, "started"), (selected, "passed")]:
        states = [state for case, state in events if case == selected]
        return False, "MISSING_OR_NONPASS_CASE_" + ("-".join(states[:3]) or "no-event"), safe
    if [status for status, _ in suites] != ["started", "passed"] or not ONE.match(suites[-1][1]):
        return False, "SELECTED_TOTAL_NOT_VERIFIED", safe
    if sum(ch[0].count(receipt) for ch in channels.values()) != 1:
        return False, "MISSING_OR_DUPLICATE_FIXTURE_RECEIPT", safe
    return True, stem, safe


def run_one(host, bundle, case, root):
    label, selected, receipt = case
    env = isolated_env(root)
    free_loopback()
    if label == "extension":
        require_python(env)
    with tempfile.TemporaryFile(dir=root) as out, tempfile.TemporaryFile(dir=root) as err:
        p = subprocess.Popen([str(host), "-XCTest", selected, str(bundle)], env=env,
                             stdin=subprocess.DEVNULL, stdout=out, stderr=err)
        started = time.monotonic()
        reason = None
        try:
            while p.poll() is None:
                if time.monotonic() - started >= 120:
                    reason = "DIRECT_XCTEST_TIMEOUT"
                    break
                if os.fstat(out.fileno()).st_size + os.fstat(err.fileno()).st_size > LIMIT:
                    reason = "DIAGNOSTIC_OUTPUT_BUDGET_EXCEEDED"
                    break
                time.sleep(.1)
        finally:
            # Do not target a port owner or any PID gathered from output. XCTest's
            # exact checked-in extension fixture manages its Python child. On a
            # timeout only our own direct host is reaped; no child-cleanup claim,
            # no other group, and retain scratch in the disposable VM.
            if p.poll() is None:
                p.kill()
                try:
                    p.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    raise SystemExit("DIRECT_XCTEST_EXIT_UNCONFIRMED") from None
        if os.fstat(out.fileno()).st_size + os.fstat(err.fileno()).st_size > LIMIT:
            reason = "DIAGNOSTIC_OUTPUT_BUDGET_EXCEEDED"
        for stream in (out, err):
            stream.seek(0)
        ok, result, sizes = verified_stream(out.read(LIMIT).decode("utf8", errors="replace"),
                                           err.read(LIMIT).decode("utf8", errors="replace"),
                                           selected, receipt)
        if reason or p.returncode != 0 or not ok:
            print("FIXTURE_FAILURE", label, selected, "exit", p.returncode,
                  "limit", reason, "event_gate", result, "; " + sizes, flush=True)
            raise SystemExit("SELECTED_FIXTURE_NOT_VERIFIED")
        # The checked-in Hub bound the pinned port only inside its fixture and
        # joined its direct child before XCTest returned. A still-listening port
        # invalidates the proof; never terminate a process by looking up the port.
        free_loopback()
        print("FIXTURE_COMPLETE", label, selected, "pid", p.pid, "1 pass 0 skipped",
              "stream", result, "; " + sizes, flush=True)
        print(receipt, flush=True)
        return p.pid


def main():
    verify_overlay()
    os.umask(0o077)
    root = Path(tempfile.mkdtemp(prefix="pack-two-fixtures-", dir=os.environ["RUNNER_TEMP"])).resolve(strict=True)
    preparation = root / "discovery"
    preparation.mkdir(mode=0o700)
    env = isolated_env(preparation)
    scratch = Path(__file__).resolve(strict=True).parent / "build"
    require(scratch.is_dir(), "STAGE2_SHARED_BUILD_MISSING")
    listing = stdout(["swift", "test", "list", "--package-path", "app", "--scratch-path", str(scratch), "--skip-build",
                      "--enable-xctest", "--disable-swift-testing"], env, 60)
    check_inventory(listing)
    host = Path(stdout(["xcrun", "--find", "xctest"], env).strip())
    binary = Path(stdout(["swift", "build", "--package-path", "app", "--scratch-path", str(scratch),
                          "--show-bin-path"], env, 30).strip())
    bundle = (binary / "PackAppPackageTests.xctest").resolve(strict=True)
    require(host.is_absolute() and host.name == "xctest" and host.is_file()
            and bundle.is_dir() and bundle.is_relative_to(scratch.resolve(strict=True)), "XCTEST_BUNDLE_WRONG")
    print("SYNTHETIC_ONLY: named synthetic media workspace/preferences on fresh hosted VM; "
          "no user data, GUI or provider credentials; extension uses only its loopback fixture and in-memory catalog",
          flush=True)
    owned = set()
    for case in CASES:
        private = root / case[0]
        private.mkdir(mode=0o700)
        pid = run_one(host, bundle, case, private)
        require(pid not in owned, "AMBIGUOUS_DIRECT_PID_REUSE")
        owned.add(pid)
    print("PAIR_COMPLETE: two separately selected tests in two processes on the same exact integrated candidate", flush=True)


if __name__ == "__main__":
    require(sys.platform == "darwin" and os.environ.get("GITHUB_ACTIONS") == "true" and __debug__,
            "DISPOSABLE_HOSTED_MAC_ONLY")
    if sys.argv[1:] == ["preflight"]:
        verify_overlay()
        free_loopback()
    elif sys.argv[1:] == ["run"]:
        main()
    else:
        raise SystemExit("EXPECTED_PREFLIGHT_OR_RUN")
