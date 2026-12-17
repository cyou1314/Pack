import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

def require(condition, why):
    if not condition:
        raise SystemExit(why)

# Never repair or combine streams: a synthetic log concatenation can
# otherwise look like a complete XCTest record after a split write.
EVENT_MARKER = re.compile(r"Test Case |Test Suite |Executed [0-9]+ tests?\b")
ZERO_FAILURE_SUMMARY = re.compile(
    r"[ \t]*Executed 1 test, with 0 failures \(0 unexpected\) in "
    r"[0-9]+(?:\.[0-9]+)? \([0-9]+(?:\.[0-9]+)?\) seconds?"
)

def stream_events(text):
    count = embedded = 0
    for line in text.splitlines():
        matches = list(EVENT_MARKER.finditer(line))
        if not matches:
            continue
        marker = matches[0]
        at_start = (not line[:marker.start()].strip() if marker[0].startswith("Executed ")
                    else marker.start() == 0)
        if len(matches) != 1 or not at_start:
            embedded += 1
        else:
            count += 1
    return count, embedded

def verify(stdout, stderr, suite, method):
    logs = {"stdout": stdout, "stderr": stderr}
    stats = {name: stream_events(log) for name, log in logs.items()}
    require(all(embedded == 0 for _, embedded in stats.values()), "EMBEDDED_XCTEST_MARKER")
    streams = [name for name, (count, _) in stats.items() if count]
    require(len(streams) == 1, "MISSING_OR_MIXED_XCTEST_STREAM")
    stream = streams[0]
    lines = logs[stream].splitlines()
    case = f"Test Case '-[PackCoreTests.{suite} {method}]' "
    selected = [i for i, line in enumerate(lines)
                if line.startswith("Test Suite 'Selected tests' ")]
    events = [i for i, line in enumerate(lines) if line.startswith("Test Case ")]
    require(len(events) == 2 and lines[events[0]] == case + "started."
            and re.fullmatch(re.escape(case) + r"passed \([0-9]+(?:\.[0-9]+)? seconds?\)\.",
                             lines[events[1]]),
            "MISSING_EXTRA_FAILED_OR_SKIPPED_XCTEST_CASE")
    require(len(selected) == 2 and selected[0] < events[0] < events[1] < selected[1]
            and lines[selected[0]].startswith("Test Suite 'Selected tests' started at ")
            and lines[selected[1]].startswith("Test Suite 'Selected tests' passed at ")
            and selected[1] + 1 < len(lines)
            and ZERO_FAILURE_SUMMARY.fullmatch(lines[selected[1] + 1]),
            "MISSING_EXACT_ONE_TEST_SUITE_SUMMARY")
    return stream, stats, [lines[i] for i in (events[0], events[1], selected[1] + 1)]

# Only reconstruct diagnostics from fixed labels. Never echo paths, assertion
# operands, exception descriptions, unrecognized detail, or raw process output.
SAFE_HINTS = {
    ("testKnownWriteCapacityRefusalDoesNotMarkUploadUncertain", "WorkspaceCoordinatorTests.swift", "152", "XCTAssertEqual failed"):
        "not even an attempted write can cross the capacity guard",
    ("testKnownWriteCapacityRefusalDoesNotMarkUploadUncertain", "WorkspaceCoordinatorTests.swift", "158", "XCTAssertFalse failed"):
        "a known refusal must not lock out existing versions",
    ("testKnownWriteCapacityRefusalDoesNotMarkUploadUncertain", "WorkspaceCoordinatorTests.swift", "169", "failed"):
        "a capacity refusal must not schedule another attempt",
    ("testStoppedBackupDoesNotPublishAfterLateBlockReceiptOrRestart", "WorkspaceCoordinatorTests.swift", "325", "failed"):
        "the first simulated cloud write did not park its reply",
    ("testStoppedBackupDoesNotPublishAfterLateBlockReceiptOrRestart", "WorkspaceCoordinatorTests.swift", "357", "failed"):
        "reconnection must not schedule a new local export",
}

class CaseEvidenceFailure(Exception):
    pass

def safe_failure(reason, suite, method, stdout, stderr):
    selector = f"PackCoreTests.{suite}/{method}"
    print(f"{reason}: {selector}", flush=True)
    case = f"Test Case '-[PackCoreTests.{suite} {method}]' "
    failure_line = re.compile(
        rf"(?:[^:\r\n]*/)?({re.escape(suite)}\.swift):([0-9]{{1,5}})(?::[0-9]{{1,5}})?"
        rf": error: -\[PackCoreTests\.{re.escape(suite)} {re.escape(method)}\] : (.*)"
    )
    details = set()
    logs = (("stdout", stdout), ("stderr", stderr))
    for name, log in logs:
        lines = log.splitlines()
        count, embedded = stream_events(log)
        print("XCTEST LIFECYCLE", name, "events", count, "embedded", embedded,
              "started", int(case + "started." in lines),
              "passed", sum(line.startswith(case + "passed (") for line in lines),
              "failed", sum(line.startswith(case + "failed (") for line in lines), flush=True)
        for line in lines:
            match = failure_line.fullmatch(line)
            if not match:
                continue
            file, number, payload = match.groups()
            if payload.startswith("failed: caught error:"):
                label = "unexpected thrown error (detail omitted)"
            else:
                kind = re.match(r"(XCTAssert(?:Equal|NotEqual|True|False|Nil|NotNil|ThrowsError)"
                                r" failed|XCTUnwrap failed|failed)(?::|(?= - ))", payload)
                label = kind[1] if kind else "unrecognized assertion (detail omitted)"
            hint = SAFE_HINTS.get((method, file, number, label))
            detail = f"{file}:{number}: error: {label}"
            if hint and (payload.endswith(" - " + hint) or payload == label + ": " + hint):
                detail += " - " + hint
            if detail not in details and len(details) < 4:
                print(detail, flush=True)
                details.add(detail)
    if not details:
        print("NO_ALLOWLISTED_XCTEST_SOURCE_DIAGNOSTIC", flush=True)
    raise CaseEvidenceFailure()

CANDIDATE = "58e16c38ce088d3c05594057c883dcd304c966dc"
TREE = "9b3d45bb37387043a7b0526df50bfe7dccebd2c4"
CAPACITY_PATCH = "9ebbe0e19d38aa70e0f341c59d4f9b939e0396be"
FROZEN = "d7435f4fdb4fe846f047ab9c42197fe23f3c83d0"
PINS = {
    "app/Sources/PackApp/WorkspaceHistory.swift": "1e3c813eb87e0ab979cc42f8465be05d983f885f",
    "app/Sources/PackApp/WorkspaceHistoryPanel.swift": "1609fb2096b7974bf6a566f450bc3bbaf716943f",
    "app/Tests/PackCoreTests/WorkspaceCoordinatorTests.swift": "2a77d0f17724535081610fe239878ff6755f8012",
    "app/Tests/PackCoreTests/WorkspaceHistoryTests.swift": "fac87b8d03308a12cf98bdbac811e116025e8dd8",
}
GROUPS = {
    "A": (
        ("WorkspaceCoordinatorTests", "testKnownWriteCapacityRefusalDoesNotMarkUploadUncertain", 115),
        ("WorkspaceCoordinatorTests", "testStoppedBackupDoesNotPublishAfterLateBlockReceiptOrRestart", 294),
    ),
    "B": (
        ("WorkspaceCoordinatorTests", "testRealCoordinatorOfflineDelayAndUnacknowledgedManifestMustBeRechecked", 55),
        ("WorkspaceHistoryTests", "testDuplicateAndConcurrentPublicationHeadroomStaysReadableAtCap", 190),
        ("WorkspaceHistoryTests", "testOfflineEditEditAndDeleteEditBothSurviveAndRollbackIsANewRevision", 100),
    ),
}


def git(*args):
    return subprocess.check_output(["git", *args], text=True, timeout=15).strip()


def verify_checkout():
    require(sys.platform == "darwin" and os.uname().machine == "arm64", "HOSTED_ARM64_REQUIRED")
    require(git("rev-parse", "HEAD") == CANDIDATE and git("show", "-s", "--format=%T", "HEAD") == TREE,
            "CANDIDATE_OR_TREE_MISMATCH")
    require(git("show", "-s", "--format=%P", "HEAD") == CAPACITY_PATCH and
            git("show", "-s", "--format=%P", "HEAD^") == FROZEN, "CANDIDATE_ANCESTRY_MISMATCH")
    require(not git("status", "--porcelain=v1", "--untracked-files=all"), "SOURCE_CHECKOUT_NOT_CLEAN")
    for path, sha in PINS.items():
        require(git("hash-object", "--no-filters", "--", path) == sha, "CANDIDATE_BLOB_MISMATCH: " + path)
    print("EXACT CHECKOUT", CANDIDATE, "tree", TREE, "product base", FROZEN, flush=True)


def verify_methods():
    for phase, cases in GROUPS.items():
        for suite, method, number in cases:
            file = Path("app", "Tests", "PackCoreTests", suite + ".swift")
            lines = file.read_text(encoding="utf-8").splitlines()
            require(1 <= number <= len(lines) and lines[number - 1].strip() == f"func {method}() async throws {{",
                    f"PINNED_SWIFT_SOURCE_CASE_MISMATCH: {suite}/{method}")
            print("PINNED SOURCE CASE", phase, f"{suite}.swift:{number}", method, flush=True)


def build_env(root):
    env = {k: os.environ[k] for k in ("PATH", "DEVELOPER_DIR", "RUNNER_TRACKING_ID") if k in os.environ}
    env.update(HOME=str(root / "home"), CFFIXED_USER_HOME=str(root / "home"), TMPDIR=str(root / "tmp"),
               XDG_CACHE_HOME=str(root / "cache"), XDG_CONFIG_HOME=str(root / "config"),
               CLANG_MODULE_CACHE_PATH=str(root / "modules"), LANG="en_US.UTF-8")
    return env


def native_paths(root, args, env):
    bin_path = subprocess.check_output(args + ["--show-bin-path"], env=env, timeout=25, text=True).strip()
    bundle = (Path(bin_path) / "PackAppPackageTests.xctest").resolve(strict=True)
    host = Path(subprocess.check_output(["xcrun", "--find", "xctest"], env=env,
                                        timeout=15, text=True).strip())
    require(bundle.is_dir() and bundle.is_relative_to(root / "build") and
            host.is_absolute() and host.name == "xctest" and host.is_file(), "UNEXPECTED_NATIVE_TEST_PATH")
    return host, bundle


def run_case(root, host, bundle, suite, method, env):
    root.mkdir()
    for name in ("home", "tmp"):
        (root / name).mkdir()
    test_env = dict(env, HOME=str(root / "home"), CFFIXED_USER_HOME=str(root / "home"),
                    TMPDIR=str(root / "tmp"))
    selector = f"PackCoreTests.{suite}/{method}"
    print("BEGIN", selector, flush=True)
    with tempfile.TemporaryFile(dir=root) as out, tempfile.TemporaryFile(dir=root) as err:
        failure = None
        try:
            result = subprocess.run([str(host), "-XCTest", selector, str(bundle)], env=test_env,
                                    stdin=subprocess.DEVNULL, stdout=out, stderr=err, timeout=45)
            if result.returncode != 0:
                failure = f"DIRECT_XCTEST_EXIT_{result.returncode}"
        except subprocess.TimeoutExpired:
            failure = "DIRECT_XCTEST_TIMEOUT"
        except OSError:
            failure = "DIRECT_XCTEST_START_FAILED"
        if os.fstat(out.fileno()).st_size + os.fstat(err.fileno()).st_size > 64 * 1024:
            safe_failure("XCTEST_COMBINED_OUTPUT_BUDGET_EXCEEDED", suite, method, "", "")
        out.seek(0)
        err.seek(0)
        stdout = out.read().decode("utf-8", errors="replace")
        stderr = err.read().decode("utf-8", errors="replace")
    if failure:
        safe_failure(failure, suite, method, stdout, stderr)
    try:
        stream, stats, receipts = verify(stdout, stderr, suite, method)
    except SystemExit as invalid:
        safe_failure(str(invalid), suite, method, stdout, stderr)
    print("EXACT STREAM", selector, stream, "stdout_events", stats["stdout"][0],
          "stderr_events", stats["stderr"][0], "embedded 0", flush=True)
    for receipt in receipts:
        print(receipt, flush=True)
    print("EXACT PASS", selector, flush=True)


def main():
    require(len(sys.argv) == 2 and sys.argv[1] in ("preflight", "build", "A", "B"), "UNKNOWN_PROOF_STAGE")
    mode = sys.argv[1]
    os.umask(0o077)
    verify_checkout()
    if mode == "preflight":
        verify_methods()
        return
    root = Path(__file__).resolve(strict=True).parent
    args = ["swift", "build", "--package-path", "app", "--scratch-path", str(root / "build")]
    env = build_env(root)
    if mode == "build":
        for name in ("home", "tmp", "cache", "config", "modules"):
            (root / name).mkdir()
        try:
            subprocess.run(args + ["--build-tests"], env=env, check=True, timeout=525)
        except subprocess.TimeoutExpired:
            raise SystemExit("SWIFT_BUILD_TIMEOUT") from None
        except subprocess.CalledProcessError as exc:
            raise SystemExit(f"SWIFT_BUILD_EXIT_{exc.returncode}") from None
        print("EXACT ARM64 BUILD COMPLETE", CANDIDATE, flush=True)
        return
    host, bundle = native_paths(root, args, env)
    passed = 0
    for index, (suite, method, _) in enumerate(GROUPS[mode], 1):
        try:
            run_case(root / f"{mode}-{index}", host, bundle, suite, method, env)
        except CaseEvidenceFailure:
            continue
        passed += 1
    print(f"STAGE {mode}: {passed}/{len(GROUPS[mode])} exact passes", flush=True)
    require(passed == len(GROUPS[mode]), f"STAGE_{mode}_INCOMPLETE")


if __name__ == "__main__":
    main()
