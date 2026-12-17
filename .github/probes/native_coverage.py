"""Finite residual XCTest evidence; no historical remote reads or product modifications."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

PRODUCT = "d7435f4fdb4fe846f047ab9c42197fe23f3c83d0"
SELECTOR = re.compile(r"PackCoreTests\.[A-Za-z]\w*/test\w+", re.ASCII)
EVENT = re.compile(r"^Test Case '-\[(PackCoreTests\.[A-Za-z]\w*) (test\w+)\]' "
                   r"(started|passed|skipped|failed)\b", re.ASCII)
TOTAL = re.compile(r"^\s*Executed (\d+) tests?, with 0 failures \(0 unexpected\) in ")
LIMIT = 1024 * 1024

ISOLATED_STAGE_CASE = "PackCoreTests.WorkspaceStagingReviewTests/testStagingSummaryRequiresMatchingPrivateRecoveryAndReturnsOnlyCounts"

PYTHON_FIXTURES = frozenset((
    "PackCoreTests.FreefallAdviceTests/testSelectedWindowRoundTripViaPinnedFreefall",
    "PackCoreTests.FreefallFixtureBridgeTests/testSwiftCallsPinnedFreefallWithSyntheticFrame",
))
DETAIL = re.compile(r"^(?:[^:\r\n]{1,1536})\.swift:([1-9]\d{0,5}):\s*"
                    r"(?:(?:error|note|warning): )?-\[(PackCoreTests\.[A-Za-z]\w*) (test\w+)\]"
                    r"\s*:?\s*(.{0,2500})$", re.ASCII)


def require(value, reason):
    if not value:
        raise SystemExit(reason)


def valid_manifest(doc):
    require(doc.get("product") == PRODUCT, "HANDOFF_PRODUCT_WRONG")
    shards = doc["shards"]
    expected_sizes = (94, 94, 93, 100, 11)
    require([s["name"] for s in shards] == ["core-1", "core-2", "core-3", "core-4", "media"]
            and tuple(len(s["cases"]) for s in shards) == expected_sizes, "HANDOFF_SHARDS_WRONG")
    packaged_names = (
        "PackCoreTests.AgentLongTaskQueueTests/testPackagedUncertainDispatchCopy",
        "PackCoreTests.ChatMediaTests/testPackagedAttachmentDestination",
        "PackCoreTests.HubPresenceTests/testPackagedHubPresence",
    )
    require(tuple(doc["packaged"]) == packaged_names, "HANDOFF_PACKAGED_LIST_WRONG")
    all_cases = [c for s in shards for c in s["cases"]] + list(packaged_names)
    require(len(all_cases) == 395 and len(set(all_cases)) == 395
            and all(SELECTOR.fullmatch(c) for c in all_cases), "HANDOFF_DUPLICATE_OR_INVALID_SELECTOR")
    media = "PackCoreTests.WorkspaceMediaBackupControllerTests/"
    require(all(c.startswith(media) for c in shards[-1]["cases"])
            and not any(c.startswith(media) for s in shards[:-1] for c in s["cases"]), "HANDOFF_MEDIA_WRONG")
    return set(all_cases)


def check_discovery(text, expected):
    actual = []
    for line in text.splitlines():
        if line.strip():
            require(SELECTOR.fullmatch(line), "NATIVE_INVENTORY_UNRECOGNIZED_LINE")
            actual.append(line)
    found = set(actual)
    if found != expected or len(found) != len(actual):
        # Only summarize counts plus expected (reviewed) selectors; stdout may contain
        # unknown names which should not become user-visible output.
        print("INVENTORY_MISMATCH", "missing", len(expected - found), "extra", len(found - expected),
              "duplicates", len(actual) - len(found), flush=True)
        for case in sorted(expected - found):
            print("INVENTORY_MISSING", case, flush=True)
        raise SystemExit("NATIVE_INVENTORY_CHANGED")
    print("NATIVE_INVENTORY: 395 unique = 381 other + 11 original media + 3 packaged-only", flush=True)


def parse_events(text, selected):
    seen = {case: [] for case in selected}
    else_count = 0
    suites = []
    active = None
    errors = []
    lines = text.splitlines()
    for i, line in enumerate(lines):
        if line.startswith("Test Suite 'Selected tests' "):
            suites.append((line.split()[4], lines[i + 1] if i + 1 < len(lines) else ""))
        if line.startswith("Test Case "):
            match = EVENT.match(line)
            case = match[1] + "/" + match[2] if match else None
            if case not in seen:
                else_count += 1
                continue
            state = match[3]
            seen[case].append(state)
            if state == "started":
                if active is not None:
                    errors.append("OVERLAPPED_OR_INCOMPLETE_CASE")
                active = case
            else:
                if active != case:
                    errors.append("UNPAIRED_CASE")
                active = None
    statuses = {(): "no-event", ("started",): "started-only", ("started", "passed"): "passed",
                ("started", "skipped"): "skipped", ("started", "failed"): "failed"}
    rows = {case: statuses.get(tuple(states), "unexpected-events") for case, states in seen.items()}
    if list(state for state, _ in suites) != ["started", "passed"]:
        errors.append("SELECTED_SUITE_DID_NOT_PASS")
    elif (total := TOTAL.match(suites[-1][1])) is None or int(total[1]) != len(selected):
        errors.append("SUITE_COUNT_OR_ZERO_FAILURE_MISMATCH")
    if else_count:
        errors.append("UNKNOWN_CASE_EVENT")
    if set(rows.values()) != {"passed"}:
        errors.append("SOME_SELECTED_CASES_DID_NOT_PASS")
    return rows, sorted(set(errors))


def capture(out):
    out.seek(0)
    return out.read(LIMIT).decode("utf8", errors="replace")


def safe_details(text, selected, rows):
    # Printed fields are bounded known selector, Swift line number and finite code.
    # Never reflect a file path, failure text, URLs or XCTest value comparisons.
    emitted = set()
    for line in text.splitlines():
        if len(line) > 4096:
            continue
        m = DETAIL.fullmatch(line)
        if not m:
            continue
        case_name, note = m[2] + "/" + m[3], m[4]
        if case_name not in selected or rows[case_name] == "passed":
            continue
        if case_name in PYTHON_FIXTURES and (
            "CI must supply Python 3.12 for the selected-window round trip" in note
            or "Set pythonLocation to a Python 3.12 prefix" in note
        ):
            category = "MISSING_RUNNER_PYTHON_LOCATION"
        elif "Test skipped" in note:
            category = "XCTEST_SKIP"
        elif "threw error" in note or "caught error" in note:
            category = "XCTEST_THROWN_ERROR"
        elif "XCTAssert" in note or "failed -" in note:
            category = "XCTEST_ASSERTION"
        else:
            category = "XCTEST_DETAIL_RECORDED"
        emitted.add((case_name, int(m[1]), category))
    for case, line, category in sorted(emitted)[:24]:
        print("EXACT_CASE_DETAIL", case, "line", line, "category", category, flush=True)
    if len(emitted) > 24:
        print("EXACT_CASE_DETAIL_LIMIT", flush=True)


def select_stream(stdout, stderr, selected):
    """Pass evidence must be exact independent XCTest lines from one stream."""
    logs = {"stdout": stdout, "stderr": stderr}
    def anchor(line):
        return line.startswith(("Test Case ", "Test Suite 'Selected tests' "))
    def mentions_native(line):
        return "Test Case '-[" in line or "Test Suite 'Selected tests' " in line
    counts = {name: sum(1 for l in data.splitlines() if anchor(l)) for name,data in logs.items()}
    embedded = sum(1 for data in logs.values() for l in data.splitlines()
                   if mentions_native(l) and not anchor(l))
    ranked = sorted(logs, key=lambda name: counts[name], reverse=True)
    name, other = ranked
    rows, errors = parse_events(logs[name], selected)
    if counts[name] == 0 or counts[other] != 0:
        errors.append("MISSING_OR_AMBIGUOUS_XCTEST_STREAM")
    if embedded:
        errors.append("EMBEDDED_EVENT_MARKER_NOT_ACCEPTED")
    return name, counts, embedded, rows, sorted(set(errors))


def run_case_group(host, bundle, group, env, temp, budget=120):
    selected = group["cases"]
    label = group["name"]
    print("EXACT_GROUP_BEGIN", label, "expected", len(selected), "deadline", budget, flush=True)
    # If the original fixture starts child processes, it owns their ordinary cleanup.
    # If the outer deadline fires, stop and reap only this Popen handle; stop all
    # further evidence on that VM, and make no assertion about descendant cleanup.
    with tempfile.TemporaryFile(dir=temp) as out, tempfile.TemporaryFile(dir=temp) as err:
        p = subprocess.Popen([str(host), "-XCTest", ",".join(selected), str(bundle)], env=env,
                             stdin=subprocess.DEVNULL, stdout=out, stderr=err)
        start = time.monotonic()
        failure = None
        try:
            while p.poll() is None:
                if time.monotonic() - start >= budget:
                    failure = "PROCESS_TIMEOUT"
                    break
                if os.fstat(out.fileno()).st_size + os.fstat(err.fileno()).st_size > LIMIT:
                    failure = "OUTPUT_BUDGET_EXCEEDED"
                    break
                time.sleep(.1)
        finally:
            if p.poll() is None:
                p.kill()
                try:
                    p.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    raise SystemExit("DIRECT_XCTEST_EXIT_UNCONFIRMED")
        if os.fstat(out.fileno()).st_size + os.fstat(err.fileno()).st_size > LIMIT:
            failure = "OUTPUT_BUDGET_EXCEEDED"
        stdout, stderr = capture(out), capture(err)
        selected_stream, counts, embedded, rows, errors = select_stream(stdout, stderr, selected)
        print("EXACT_GROUP_STREAM", label, selected_stream, "stdout_events", counts["stdout"],
              "stderr_events", counts["stderr"], "embedded", embedded, flush=True)
        for case in selected:
            print("EXACT_CASE", label, case, rows[case], flush=True)
        if failure or p.returncode != 0 or errors:
            safe_details(stdout + "\n" + stderr, selected, rows)
            print("EXACT_GROUP_FAILURE", label, failure, "exit", p.returncode, "gate", errors, flush=True)
            raise SystemExit("EXACT_GROUP_NOT_VERIFIED")
        print("EXACT_GROUP_COMPLETE", label, "pid", p.pid, "passes", len(selected),
              "zero skips", f"elapsed={time.monotonic() - start:.2f}s", flush=True)
        return p.pid


def completion_groups(doc):
    prior = [case for shard in doc["shards"][:3] for case in shard["cases"]]
    core = doc["shards"][3]["cases"]
    media = doc["shards"][4]["cases"]
    require(len(prior) == 281 and core.count(ISOLATED_STAGE_CASE) == 1
            and PYTHON_FIXTURES.issubset(prior) and not PYTHON_FIXTURES.intersection(core + media),
            "CONTINUATION_BOUNDARY_WRONG")
    return [{"name": "core-4-remainder", "cases": [c for c in core if c != ISOLATED_STAGE_CASE]},
            {"name": "staging-summary", "cases": [ISOLATED_STAGE_CASE]},
            {"name": "media", "cases": media}]


def exact(doc):
    expected = valid_manifest(doc)
    # Keep CI gates for the real synthetic Hub round-trips active. Do not forward
    # env-driven provider credentials, packaged-case flags or real account data.
    env = {k: os.environ[k] for k in ("PATH", "HOME", "TMPDIR", "DEVELOPER_DIR",
                                     "RUNNER_TRACKING_ID") if k in os.environ}
    env.update(GITHUB_ACTIONS="true", LANG="en_US.UTF-8")
    close_groups = completion_groups(doc)
    common = {"env": env, "text": True, "stdout": subprocess.PIPE,
              "stderr": subprocess.DEVNULL, "check": True}
    inventory = subprocess.run(["swift", "test", "list", "--package-path", "app", "--skip-build",
                                "--enable-xctest", "--disable-swift-testing"], timeout=60, **common).stdout
    check_discovery(inventory, expected)
    host = Path(subprocess.run(["xcrun", "--find", "xctest"], timeout=15, **common).stdout.strip())
    binary_dir = subprocess.run(["swift", "build", "--package-path", "app", "--show-bin-path"],
                                timeout=30, **common).stdout.strip()
    bundle = (Path(binary_dir) / "PackAppPackageTests.xctest").resolve(strict=True)
    require(host.is_absolute() and host.name == "xctest" and host.is_file()
            and bundle.is_dir() and bundle.is_relative_to(Path("app/.build").resolve(strict=True)),
            "XCTEST_HOST_OR_BUNDLE_WRONG")
    os.umask(0o077)
    private = Path(tempfile.mkdtemp(dir=os.environ["RUNNER_TEMP"]))
    pids = set()
    for group in close_groups:
        pid = run_case_group(host, bundle, group, env, private)
        require(pid not in pids, "AMBIGUOUS_REUSED_DIRECT_PID")
        pids.add(pid)
    print("NATIVE_RESIDUAL_ONLY: 111 original cases in three processes; no skips; earlier cases not verified in this job",
          flush=True)



if __name__ == "__main__":
    require(sys.platform == "darwin" and os.environ.get("GITHUB_ACTIONS") == "true" and __debug__,
            "HOSTED_MAC_ONLY")
    doc = json.loads(Path(__file__).with_name("native_coverage_manifest.json").read_text())
    if sys.argv[1:] == ["exact"]:
        exact(doc)
    else:
        raise SystemExit("EXPECTED_EXACT_RESIDUAL")
