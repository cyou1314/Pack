"""Finite, split exact-XCTest evidence. No product modifications or App distribution."""
from collections import Counter
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

REPO = "cyou1314/Pack"
PRODUCT = "d7435f4fdb4fe846f047ab9c42197fe23f3c83d0"
SELECTOR = re.compile(r"PackCoreTests\.[A-Za-z]\w*/test\w+", re.ASCII)
EVENT = re.compile(r"^Test Case '-\[(PackCoreTests\.[A-Za-z]\w*) (test\w+)\]' "
                   r"(started|passed|skipped|failed)\b", re.ASCII)
TOTAL = re.compile(r"^\s*Executed (\d+) tests?, with 0 failures \(0 unexpected\) in ")
LIMIT = 1024 * 1024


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


def run_case_group(host, bundle, group, env, temp, budget=120):
    selected = group["cases"]
    label = group["name"]
    print("EXACT_GROUP_BEGIN", label, "expected", len(selected), "deadline", budget, flush=True)
    # If the original fixture starts child processes, it owns their ordinary cleanup.
    # If the outer deadline fires, stop and reap only this Popen handle; stop all
    # further evidence on that VM, and make no assertion about descendant cleanup.
    with tempfile.TemporaryFile(dir=temp) as out:
        p = subprocess.Popen([str(host), "-XCTest", ",".join(selected), str(bundle)], env=env,
                             stdin=subprocess.DEVNULL, stdout=out, stderr=subprocess.STDOUT)
        start = time.monotonic()
        failure = None
        try:
            while p.poll() is None:
                if time.monotonic() - start >= budget:
                    failure = "PROCESS_TIMEOUT"
                    break
                if os.fstat(out.fileno()).st_size > LIMIT:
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
        if os.fstat(out.fileno()).st_size > LIMIT:
            failure = "OUTPUT_BUDGET_EXCEEDED"
        rows, errors = parse_events(capture(out), selected)
        for case in selected:
            print("EXACT_CASE", label, case, rows[case], flush=True)
        if failure or p.returncode != 0 or errors:
            print("EXACT_GROUP_FAILURE", label, failure, "exit", p.returncode, "gate", errors, flush=True)
            raise SystemExit("EXACT_GROUP_NOT_VERIFIED")
        print("EXACT_GROUP_COMPLETE", label, "pid", p.pid, "passes", len(selected),
              "zero skips", f"elapsed={time.monotonic() - start:.2f}s", flush=True)
        return p.pid


def exact(doc):
    expected = valid_manifest(doc)
    # Keep CI gates for the real synthetic Hub round-trips active. Do not forward
    # env-driven provider credentials, packaged-case flags or real account data.
    env = {k: os.environ[k] for k in ("PATH", "HOME", "TMPDIR", "DEVELOPER_DIR",
                                     "RUNNER_TRACKING_ID") if k in os.environ}
    env.update(GITHUB_ACTIONS="true", LANG="en_US.UTF-8")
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
    for group in doc["shards"]:
        pid = run_case_group(host, bundle, group, env, private)
        require(pid not in pids, "AMBIGUOUS_REUSED_DIRECT_PID")
        pids.add(pid)
    print("NATIVE_SPLIT_COMPLETE: 392 original cases, 5 processes, zero skips; 3 packaged-only reserved",
          flush=True)


def check_v2(metadata, run, jobs, artifacts):
    require(run["id"] == metadata["run"] and run["head_sha"] == metadata["head"]
            and run["head_branch"] == metadata["branch"] and run["path"] == metadata["workflow"]
            and run["run_attempt"] == metadata["attempt"] and run["event"] == "push"
            and run["status"] == "completed" and run["conclusion"] == "success", "V2_RUN_NOT_BOUND")
    hits = [j for j in jobs["jobs"] if j["id"] == metadata["job"]]
    require(len(hits) == 1, "V2_JOB_NOT_UNIQUE")
    j = hits[0]
    require(j["head_sha"] == metadata["head"] and j["run_id"] == metadata["run"]
            and j["run_attempt"] == metadata["attempt"] and j["status"] == "completed"
            and j["conclusion"] == "success", "V2_JOB_NOT_BOUND")
    needed = {"Require 11 of 11 media cases, hard restart ownership and all receipts",
              "Package clean product, verify relocated trial, packaged-only tests and migration",
              "Upload scoped diagnostic trial only"}
    completed = Counter(s["name"] for s in j["steps"]
                        if s["status"] == "completed" and s["conclusion"] == "success")
    require(all(completed[s] == 1 for s in needed), "V2_REQUIRED_STEPS_NOT_PROVEN")
    hits = [a for a in artifacts["artifacts"] if a["id"] == metadata["artifact"]]
    require(len(hits) == 1, "V2_ARTIFACT_NOT_UNIQUE")
    a = hits[0]
    require(a["workflow_run"]["id"] == metadata["run"] and a["workflow_run"]["head_sha"] == metadata["head"]
            and a["name"] == "pack-diagnostic-media-only-ARM64-" + PRODUCT and a["expired"] is False
            and a["size_in_bytes"] == metadata["size"] and a["digest"] == "sha256:" + metadata["sha256"],
            "V2_ARTIFACT_NOT_BOUND")


def packaged(doc, private):
    valid_manifest(doc)
    m = doc["v2"]
    prefix = f"/repos/{REPO}/actions"
    require(os.environ.get("GH_TOKEN"), "READ_ONLY_ACTIONS_TOKEN_NOT_AVAILABLE")
    common = {"text": True, "stdout": subprocess.PIPE, "stderr": subprocess.DEVNULL, "check": True}
    def api_json(route):
        data = subprocess.run(["gh", "api", prefix + route], timeout=40, **common).stdout
        require(len(data) <= 256 * 1024, "V2_METADATA_TOO_LARGE")
        return json.loads(data)
    run = api_json(f"/runs/{m['run']}")
    jobs = api_json(f"/runs/{m['run']}/jobs")
    artifacts = api_json(f"/runs/{m['run']}/artifacts")
    check_v2(m, run, jobs, artifacts)
    dst = private / "frozen-v2.zip"
    with dst.open("xb") as output:
        # GitHub CLI handles the signed GitHub artifact download. Never persist a
        # token, print redirect URLs, or pass token env to product code.
        subprocess.run(["gh", "api", prefix + f"/artifacts/{m['artifact']}/zip"], stdout=output,
                       stderr=subprocess.DEVNULL, timeout=75, check=True)
    require(dst.stat().st_size == m["size"], "V2_ARCHIVE_LENGTH_MISMATCH")
    env = {k: v for k, v in os.environ.items() if k not in {"GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN"}}
    subprocess.run([sys.executable, "-I", "-B", "installer/verify_trial_artifact.py", str(dst),
                    "--sha256", m["sha256"], "--commit", PRODUCT, "--run", str(m["run"]),
                    "--attempt", str(m["attempt"]), "--json"], env=env, timeout=45, check=True)
    print("PACKAGED_REUSED", "run", m["run"], "job", m["job"], "artifact", m["artifact"],
          "sha256", m["sha256"], "distinct_cases=3; no new trial built", flush=True)


if __name__ == "__main__":
    require(sys.platform == "darwin" and os.environ.get("GITHUB_ACTIONS") == "true" and __debug__,
            "HOSTED_MAC_ONLY")
    doc = json.loads(Path(__file__).with_name("native_coverage_manifest.json").read_text())
    if sys.argv[1:] == ["exact"]:
        exact(doc)
    elif len(sys.argv) == 3 and sys.argv[1] == "packaged":
        packaged(doc, Path(sys.argv[2]))
    else:
        raise SystemExit("EXPECTED_EXACT_OR_PACKAGED")
