"""Disposable macOS evidence only. No product changes; preserve d7435f4f waits."""
import hashlib
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

CHAT = "PackCoreTests.ChatMediaTests/testVideoReceiptReopenOnlyPollThenValidateSilentMovie"
SCOPE = "PackCoreTests.WorkspaceMediaBackupControllerTests/testApprovalScopeAndStagedBytesStayPinnedBeforeAnyUpload"
MOVIE = "PackCoreTests.WorkspaceMediaBackupControllerTests/testPortraitMovieThroughPickerDriveStagingAndExport"
A = (SCOPE, MOVIE)
B = (CHAT, SCOPE, MOVIE)

# Insert only before these lines in the original (whole-file hash checked) test sources.
MARKS = {
    "ChatMediaTests.swift": ("d35eb2f09fa8dde1e31305adb62da812908a2ec6", {
        399: "chat.enter", 401: "chat.encode", 392: "chat.finishWriting",
        408: "chat.confirm", 449: "chat.finalCheck", 456: "chat.leave",
    }),
    "WorkspaceMediaBackupControllerTests.swift": ("31e9c50307b7ebc2cbe34fe277457c79e36da377", {
        860: "scope.enter", 893: "scope.prepare", 905: "scope.firstRefusal",
        916: "scope.secondRefusal", 924: "scope.resume", 928: "scope.leave",
        1139: "movie.enter", 1146: "movie.make", 1156: "movie.review",
        1157: "movie.prepare", 1158: "movie.resume", 1160: "movie.list",
        1162: "movie.inspect", 1167: "movie.recover", 1169: "movie.copy",
        1175: "movie.decode", 1179: "movie.leave",
    }),
    "WorkspaceMediaMovieFixture.swift": ("cd22666cc777a8a19ad6c4ea8bca90d83384991c", {
        53: "movie.finishWriting", 62: "movie.duration", 64: "movie.audio",
        70: r"movie.frame.\(second)",
    }),
}
HELPER = r'''
// Private, runner-generated trace. No user text, filenames or test data in the trace.
func packEvidenceStage(_ stage: String) throws {
    let info = ProcessInfo.processInfo
    let path = try XCTUnwrap(info.environment["PACK_EVIDENCE_TRACE"])
    let file = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? file.close() }
    _ = try file.seekToEnd()
    try file.write(contentsOf: Data("\(info.processIdentifier) \(stage)\n".utf8))
}
'''
STAGES = {
    CHAT: "chat.enter chat.encode chat.finishWriting chat.confirm chat.finalCheck chat.leave",
    SCOPE: "scope.enter scope.prepare scope.firstRefusal scope.secondRefusal scope.resume scope.leave",
    MOVIE: ("movie.enter movie.make movie.finishWriting movie.review movie.prepare movie.resume "
            "movie.list movie.inspect movie.recover movie.copy movie.decode movie.duration movie.audio "
            "movie.frame.0 movie.frame.4 movie.leave"),
}


def instrument(name, raw):
    pin, points = MARKS[name]
    if hashlib.sha1(b"blob %d\0" % len(raw) + raw).hexdigest() != pin:
        raise SystemExit("Refused changed test source: " + name)
    lines = raw.decode("utf8").splitlines(keepends=True)
    for n in sorted(points, reverse=True):
        line = lines[n - 1]
        depth = len(line) - len(line.lstrip()) + (4 if line.strip() == "}" else 0)
        lines.insert(n - 1, " " * depth + 'try packEvidenceStage("' + points[n] + '")\n')
    if name == "WorkspaceMediaMovieFixture.swift":
        lines.append(HELPER)
    return "".join(lines).encode("utf8")


def prepare():
    root = Path("app/Tests/PackCoreTests")
    patched = {root / n: instrument(n, (root / n).read_bytes()) for n in MARKS}
    for path, data in patched.items():
        path.write_bytes(data)
        print(path.name, "instrumented-sha256", hashlib.sha256(data).hexdigest())


# Check XCTest events separately. XCTest and Swift print() output may be buffered;
# neither is used to infer where a timeout happened.
CASE = re.compile(r"^Test Case '-\[([\w.]+) (\w+)\]' (started|passed)\b")
SUMMARY = re.compile(r"^\s*Executed (\d+) tests?, with 0 failures \(0 unexpected\) in ")
MOVIE_RECEIPT = re.compile(
    r"^PASS synthetic MP4: 360x640 silent, decoded frames 0s \+ 4s, "
    r"duration=(\d+(?:\.\d+)?)s, source=stage=copy bytes=([1-9]\d*) SHA256=[a-f0-9]{64}$")
SCOPE_RECEIPT = ("PASS approved media byte fence: wrong client/account/epoch/workspace "
                 "and changed stage block before upload")


def verify_output(data, wanted):
    events, suites, counts, durations = [], [], [], []
    scopes = 0
    need_total = False
    total = None
    for line in data.decode("utf8", errors="replace").splitlines():
        if need_total and line.strip():
            total = SUMMARY.match(line)
            need_total = False
        if line.startswith("Test Suite ") and "' failed" in line:
            raise SystemExit("Failed XCTest suite")
        if line.startswith("Test Case "):
            m = CASE.match(line)
            if not m:
                raise SystemExit("Unexpected, skipped or failed XCTest event")
            events.append((m[1] + "/" + m[2], m[3]))
        if line.startswith("Test Suite 'Selected tests' "):
            suites.append(line.split()[4])
            need_total = suites[-1] == "passed"
        if line.lstrip().startswith("Executed "):
            m = SUMMARY.match(line)
            if not m:
                raise SystemExit("Missing zero-failure XCTest summary, or skip")
            counts.append(int(m[1]))
        if line.startswith("PASS synthetic MP4:"):
            m = MOVIE_RECEIPT.fullmatch(line)
            if not m:
                raise SystemExit("Bad MP4 receipt")
            durations.append(float(m[1]))
        scopes += line == SCOPE_RECEIPT
    if events != [(test, status) for test in wanted for status in ("started", "passed")]:
        raise SystemExit("Missing/extra or out-of-order XCTest events")
    if (suites != ["started", "passed"] or not total or int(total[1]) != len(wanted)
            or not counts or counts[-1] != len(wanted)):
        raise SystemExit("Selected suite did not pass with exact count")
    if scopes != 1 or len(durations) != 1 or not 4.95 <= durations[0] <= 5.05:
        raise SystemExit("Missing or inconsistent scope / MP4 receipt")


LIMIT = 512 * 1024


def stages(raw, pid, wanted, final=False):
    expected = [label for case in wanted for label in STAGES[case].split()]
    if len(raw) > 4096 or (final and not raw.endswith(b"\n")):
        raise SystemExit("Oversized or incomplete trace")
    # Read only whole records while the direct child may still be writing.
    complete = raw.split(b"\n")[:-1]
    prefix = expected[:len(complete)]
    if complete != [f"{pid} {label}".encode("ascii") for label in prefix]:
        raise SystemExit("Unexpected stage, order or XCTest process")
    if final and prefix != expected:
        raise SystemExit("Missing stage(s)")
    return prefix


def supervise(command, env, trace, out, wanted, label, budget):
    start = time.monotonic()
    print("BEGIN", label, "deadline(s)", budget, "order", *wanted, flush=True)
    p = subprocess.Popen(command, env=env, stdin=subprocess.DEVNULL,
                         stdout=out, stderr=subprocess.STDOUT)
    shown = []
    try:
        while True:
            ended = p.poll() is not None
            elapsed = time.monotonic() - start
            if os.fstat(out.fileno()).st_size > LIMIT or trace.stat().st_size > 4096:
                raise SystemExit("Diagnostic output budget exceeded")
            current = stages(trace.read_bytes(), p.pid, wanted)
            if current[:len(shown)] != shown:
                raise SystemExit("Trace moved backwards")
            for stage in current[len(shown):]:
                print(f"TRACE {label} pid={p.pid} +{elapsed:.2f}s {stage}", flush=True)
            shown = current
            if elapsed >= budget:
                raise SystemExit("Timeout in " + label + "; last=" + (shown[-1] if shown else "no stage"))
            if ended:
                break
            time.sleep(.05)
    finally:
        # Direct, single-owner, unreaped child only. Never signal a group, another
        # process from a marker, or a previously reaped PID. Never continue after timeout.
        if p.poll() is None:
            p.kill()
            try:
                p.wait(timeout=5)
            except subprocess.TimeoutExpired:
                raise SystemExit("Direct XCTest exit unconfirmed; stop")
            print("Stopped and reaped direct XCTest; no descendant-cleanup claim", flush=True)
    if p.returncode != 0:
        raise SystemExit(f"{label} XCTest exit={p.returncode}")
    stages(trace.read_bytes(), p.pid, wanted, final=True)
    out.seek(0)
    verify_output(out.read(LIMIT), wanted)
    print("COMPLETE", label, "pid", p.pid, "exact passes", len(wanted), "zero skips", flush=True)
    return p.pid


def main():
    os.umask(0o077)
    host = Path(subprocess.check_output(["xcrun", "--find", "xctest"], timeout=15, text=True).strip())
    where = subprocess.check_output(["swift", "build", "--package-path", "app", "--show-bin-path"],
                                    timeout=30, text=True).strip()
    bundle = (Path(where) / "PackAppPackageTests.xctest").resolve(strict=True)
    if not host.is_absolute() or host.name != "xctest" or not host.is_file():
        raise SystemExit("Missing XCTest host")
    if not bundle.is_dir() or not bundle.is_relative_to(Path("app/.build").resolve(strict=True)):
        raise SystemExit("Unexpected test bundle")
    pids = set()
    for label, wanted in (("A-clean", A), ("B-chat-first", B)):
        # Both arms run on one host, not necessarily in pristine OS-wide state.
        # No hard-restart child fixture or real provider is selected.
        with tempfile.TemporaryDirectory(dir=os.environ["RUNNER_TEMP"]) as private:
            root = Path(private)
            trace = root / "owned.trace"
            trace.touch(exist_ok=False)
            for name in ("tmp", "home"):
                (root / name).mkdir()
            env = {k: os.environ[k] for k in ("PATH", "DEVELOPER_DIR", "RUNNER_TRACKING_ID") if k in os.environ}
            env.update(HOME=str(root / "home"), CFFIXED_USER_HOME=str(root / "home"),
                       TMPDIR=str(root / "tmp"), PACK_EVIDENCE_TRACE=str(trace), LANG="en_US.UTF-8")
            # SwiftPM serial Darwin convention: a comma-separated -XCTest selection
            # followed by the bundle. Verify the observed order, not the request.
            command = [str(host), "-XCTest", ",".join(wanted), str(bundle)]
            with tempfile.TemporaryFile(dir=private) as out:
                pid = supervise(command, env, trace, out, wanted, label, 105)
            if pid in pids:
                raise SystemExit("Reused PID; do not certify distinct identities")
            pids.add(pid)
    print("PROBE COMPLETE: A=2 B=3; no full suite, causal inference or package")


if __name__ == "__main__":
    if sys.platform != "darwin" or os.environ.get("GITHUB_ACTIONS") != "true":
        raise SystemExit("Hosted macOS evidence only")
    if sys.argv[1:] == ["prepare"]:
        prepare()
    elif sys.argv[1:] == ["run"]:
        main()
    else:
        raise SystemExit("Expected prepare or run")
