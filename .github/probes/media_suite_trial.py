"""Evidence only on a single disposable runner; not a general-purpose test launcher."""
import hashlib
import os
import plistlib
import posixpath
import stat
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import zipfile

SUITE = "WorkspaceMediaBackupControllerTests"
CASES = (
    "testApprovalScopeAndStagedBytesStayPinnedBeforeAnyUpload",
    "testDamagedSubmittedPlanAndUnreadableRootAreNeverAnEmptyInventory",
    "testDriveTraversalRejectsPartialListsButKeepsPhysicalCopies",
    "testInterruptedMediaRecoveryOwnedStageAfterHardRestart",
    "testMediaCommitWaitsForVisibleCatalogAndRechecksWithoutPosting",
    "testPortraitMovieThroughPickerDriveStagingAndExport",
    "testReopenedGrantRotatesDuringApprovedRetryWithoutChangingTheTrial",
    "testReservedIDConflictMustNotOverwritePriorObject",
    "testTwoWorkspaceSelected65MiBBackupResumeAndVerifiedRecovery",
    "testUncertainRootDoesNotTurnIntoAResumableUploadWhenNothingArrived",
    "testVerifiedPNGPickerAndCorruptRecoveredCopyRefusal",
)
# Order and exact fixed receipts are from the #194 native test log, verified against
# the same fixture blobs here. MP4 pixels/encoding are not pinned to a machine.
RECEIPTS = (
    "PASS approved media byte fence: wrong client/account/epoch/workspace and changed stage block before upload",
    "PASS media unknown inventory: inaccessible root and damaged submitted plan block fresh selection; original receipt preserved, rechecked by GET",
    "PASS Drive pagination: incomplete search, duplicate ID, cursor cycles and empty-page budget held; separate physical records retained",
    "PASS media hard restart: owned partial synthetic MP4 reported read-only; verified stage and fixture Drive bytes unchanged; foreign, replaced and damaged evidence refused",
    "PASS media discovery: hidden, partial, switched trial and missing objects held; exact list recovered after reopen; repeat POSTs 0",
    "PASS media session bridge: restored grant, single 401 rotation on resume, approval retained; trial switch and logout block delivery",
    "PASS interrupted media recovery: 3 encrypted blocks revalidated online, 62 fetched on fresh review; changed scope, lost permission and missing object blocked",
    "PASS recovered media catalog: reviewed 65 MiB file, current epoch and read authorization, non-overwriting explicit copy",
    "PASS media backup scope: blank listing leaves no files, full restore and different desktop client block writes",
    "PASS selected 65 MiB Drive fixture: two workspaces, preallocation, lost ACK resume, authenticated staged restore",
    "PASS media mixed pending: 1 uncertain, 1 resumable despite 501 completed; scan cap signaled; stale action did not submit",
    "PASS final media restore race: pending workspace blocks delivery, previous PNG survives, absent Drive digest requires full authenticated read",
    "PASS media progress: cancellation after last checked chunk does not deliver a new stage",
    "PASS recovered PNG: explicit picker path, real image metadata validation, byte-exact copy, corrupted stage leaves no output",
)
TRIAL = (
    "PASS trial presence: actual packaged Hub; two signing clients; replay, foreign owner/workspace, dispatcher and revoked device denied",
    "PASS chat destination: local-only source, one confirmed image linked, no duplicate or retry post",
    "PASS restored uncertain dispatch: source calls [1,2], distinct restored workspace same origin/steps; destination calls [], credential reads 0, unknown reservation preserved; no provider calls",
    "PASS packaged trial: two synthetic Agents, idempotent reservation, task-card reopen, cancellation, selected roster and review queue, zero model calls",
    "PASS upgrade retry guard: later SQLite receipt, same-size attachment, changed prepared copy and unpinned handover blocked; both trees and record retained",
    "PASS upgrade ownership: same release, separate packages; stale doctor/launch/retry/rollback blocked; owner rollback kept both workspaces",
    "PASS upgrade startup fence: recorded before Hub start; uncertain launch stops rollback without claiming successful opening",
    "PASS upgraded full restore: forged ownership rejected; real swap kept destination mark and data; startup recorded and subsequent doctor ready",
    "PASS migration: previous Hub data, interrupted switch retry, old-version fence, pre-open rollback, same task and form receipt, and retained backup",
)
PACKAGED = (
    "HubPresenceTests testPackagedHubPresence",
    "ChatMediaTests testPackagedAttachmentDestination",
    "AgentLongTaskQueueTests testPackagedUncertainDispatchCopy",  # source
    "AgentLongTaskQueueTests testPackagedUncertainDispatchCopy",  # destination
)

# No changes to the checkout used to package Pack. Only add marks to an exported
# test target. No changes to waits, process spawning, kill, validation or payloads.
MARKS = {
    "WorkspaceMediaBackupControllerTests.swift": ("31e9c50307b7ebc2cbe34fe277457c79e36da377", {
        155: "reserved.enter", 167: "reserved.leave",
        211: "paging.enter", 240: "paging.leave",
        243: "catalog.enter", 354: "catalog.leave",
        357: "pending.enter", 410: "pending.leave",
        413: "inventory.enter", 501: "inventory.leave",
        504: "large.enter", 549: "large.prepare", 582: "large.resume",
        596: "large.interrupt", 691: "large.recover", 741: "large.export", 756: "large.leave",
        759: "renew.enter", 857: "renew.leave",
        860: "scope.enter", 893: "scope.prepare", 905: "scope.firstRefusal",
        916: "scope.secondRefusal", 924: "scope.resume", 928: "scope.leave",
        955: "seed.make", 967: "seed.decode", 974: "seed.prepare", 978: "seed.recover",
        988: "seed.interrupt", 1001: "seed.checked", 1062: "audit.verified",
        1112: r'\(seed ? "seed" : "audit").joined.\(child.processIdentifier).\(child.terminationStatus)',
        1122: r'\(env[Self.restartEnv + "_PHASE"] ?? "unknown").enter',
        1129: "restart.enter", 1133: "restart.launchSeed", 1134: "restart.launchAudit", 1136: "restart.leave",
        1139: "movie.enter", 1146: "movie.make", 1156: "movie.review",
        1157: "movie.prepare", 1158: "movie.resume", 1160: "movie.list",
        1162: "movie.inspect", 1167: "movie.recover", 1169: "movie.copy",
        1175: "movie.decode", 1179: "movie.leave",
        1182: "png.enter", 1205: "png.prepare", 1208: "png.recover", 1239: "png.resume", 1278: "png.leave",
    }),
    "WorkspaceMediaMovieFixture.swift": ("cd22666cc777a8a19ad6c4ea8bca90d83384991c", {
        53: "av.finishWriting", 62: "av.duration", 64: "av.audio", 70: r"av.frame.\(second)",
    }),
}
HELPER = r'''
// Serial single-writer phases: parent before launch / child / parent after waitUntilExit.
func packEvidenceStage(_ stage: String) throws {
    let env = ProcessInfo.processInfo.environment
    let path = try XCTUnwrap(env["PACK_EVIDENCE_TRACE"])
    if ["restart.enter", "seed.enter", "audit.enter"].contains(stage) {
        let wanted = URL(fileURLWithPath: try XCTUnwrap(env["TMPDIR"]), isDirectory: true)
        let actual = FileManager.default.temporaryDirectory
        guard wanted.resolvingSymlinksInPath().standardizedFileURL.path ==
              actual.resolvingSymlinksInPath().standardizedFileURL.path
        else { throw WorkspaceIssue.invalid }
    }
    let file = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? file.close() }
    _ = try file.seekToEnd()
    try file.write(contentsOf: Data("\(getpid()) \(getppid()) \(stage)\n".utf8))
}
'''

def instrument(name, raw):
    pin, points = MARKS[name]
    if hashlib.sha1(b"blob %d\0" % len(raw) + raw).hexdigest() != pin:
        raise SystemExit("Refused changed test source: " + name)
    lines = raw.decode("utf8").splitlines(keepends=True)
    for n in sorted(points, reverse=True):
        line = lines[n - 1]
        depth = len(line) - len(line.lstrip()) + (4 if line.strip() == "}" else 0)
        lines.insert(n - 1, " " * depth + 'try packEvidenceStage("' + points[n] + '")\n')
    if name == "WorkspaceMediaBackupControllerTests.swift":
        lines.append(HELPER)
    return "".join(lines).encode("utf8")


def prepare():
    root = Path("app/Tests/PackCoreTests")
    patched = {root / n: instrument(n, (root / n).read_bytes()) for n in MARKS}
    for path, data in patched.items():
        path.write_bytes(data)
        print(path.name, "instrumented-sha256", hashlib.sha256(data).hexdigest())


# Executing direct XCTest host must report exactly 11 passes and the complete
# expected evidence, not just exit zero. Markers are checked separately.
EVENT = re.compile(r"^Test Case '-\[PackCoreTests\.(\w+ \w+)\]' (started|passed)\b")
SUMMARY = re.compile(r"^\s*Executed 11 tests, with 0 failures \(0 unexpected\) in ")
MOVIE = re.compile(
    r"^PASS synthetic MP4: 360x640 silent, decoded frames 0s \+ 4s, "
    r"duration=(\d+(?:\.\d+)?)s, source=stage=copy bytes=([1-9]\d*) SHA256=[a-f0-9]{64}$")


def events(lines):
    actual = []
    for line in lines:
        if line.startswith("Test Suite ") and "' failed" in line:
            raise SystemExit("Failed suite")
        if line.startswith("Test Case "):
            m = EVENT.match(line)
            if not m:
                raise SystemExit("Malformed, failed or skipped case")
            actual.append(m.groups())
    return actual


def paired(names):
    return [(case, event) for case in names for event in ("started", "passed")]


def check_media(lines):
    if events(lines) != paired(SUITE + " " + name for name in CASES):
        raise SystemExit("Missing, extra or reordered XCTest cases")
    for suite in ("Selected tests", SUITE):
        prefix = f"Test Suite '{suite}' "
        hits = [i for i, line in enumerate(lines) if line.startswith(prefix)]
        if (len(hits) != 2 or not lines[hits[0]].startswith(prefix + "started at ")
                or not lines[hits[1]].startswith(prefix + "passed at ")
                or hits[1] + 1 >= len(lines) or not SUMMARY.match(lines[hits[1] + 1])):
            raise SystemExit("Missing exact zero-failure suite summary: " + suite)
    if any(not SUMMARY.match(line) for line in lines if line.lstrip().startswith("Executed ")):
        raise SystemExit("Unexpected media summary or skip")
    receipts = [s for s in lines if s.startswith("PASS ")]
    movie = [s for s in receipts if s.startswith("PASS synthetic MP4:")]
    if len(receipts) != 15 or len(movie) != 1 or any(receipts.count(s) != 1 for s in RECEIPTS):
        raise SystemExit("Missing or duplicate media receipt")
    decoded = MOVIE.fullmatch(movie[0])
    if not decoded or not 4.95 <= float(decoded[1]) <= 5.05:
        raise SystemExit("Invalid synthetic MP4 evidence")
    for line in receipts:
        print(line, flush=True)


def check_packaged(lines):
    required = set(PACKAGED)
    if [(name, status) for name, status in events(lines) if name in required] != paired(PACKAGED):
        raise SystemExit("Missing or repeated packaged fixture; check both uncertain phases")
    if any(lines.count(row) != 1 for row in TRIAL):
        raise SystemExit("Missing or duplicated packaged trial / migration receipt")
    print("PACKAGED COMPLETE: presence=1 attachment=1 uncertain=2; five migration receipts")


# Verify the App that users would receive, read from the *relocated trial's*
# nested ZIP. Do not accept labels in SOURCE.txt, nor inspect a pre-zip plist.
PRODUCT = "d7435f4fdb4fe846f047ab9c42197fe23f3c83d0"
INFO = "Pack.app/Contents/Info.plist"


class UniqueDict(dict):
    def __setitem__(self, key, value):
        if key in self:
            raise ValueError("duplicate plist key")
        super().__setitem__(key, value)


def check_revision(archive):
    limit = 65536
    with zipfile.ZipFile(archive) as zf:
        entries = [e for e in zf.infolist() if posixpath.normpath(
            e.filename.replace("\\", "/")).strip("/").casefold() == INFO.casefold()]
        if len(entries) != 1 or entries[0].orig_filename != INFO:
            raise SystemExit("Missing or noncanonical embedded Info.plist")
        info = entries[0]
        if (info.is_dir() or stat.S_IFMT(info.external_attr >> 16) not in (0, stat.S_IFREG)
                or not 0 < info.file_size <= limit):
            raise SystemExit("Expected a small regular embedded Info.plist")
        with zf.open(info) as stream:
            data = stream.read(limit + 1)
        if not 0 < len(data) == info.file_size <= limit:
            raise SystemExit("Embedded plist size mismatch")
    doc = plistlib.loads(data, dict_type=UniqueDict)
    if (not isinstance(doc, dict) or doc.get("CFBundleIdentifier") != "com.cyou.pack.trial"
            or doc.get("PackTrialRevision") != PRODUCT):
        raise SystemExit("Embedded Pack App identity does not match pinned product")
    print("PACK APP EMBEDDED REVISION VERIFIED:", PRODUCT, flush=True)


# Seed and audit emit their own traces. Each child PID and parent PID must agree
# with the owner's subsequent marker *after* waitUntilExit and status checks.
# These values are comparison-only. Never send a signal to a PID from the trace.
SEQUENCE = """
scope.enter scope.prepare scope.firstRefusal scope.secondRefusal scope.resume scope.leave
inventory.enter inventory.leave paging.enter paging.leave
restart.enter restart.launchSeed
seed.enter seed.make av.finishWriting seed.decode av.duration av.audio av.frame.0 av.frame.4
seed.prepare seed.recover seed.interrupt seed.checked
seed.joined.{seed}.9 restart.launchAudit audit.enter audit.verified audit.joined.{audit}.0 restart.leave
catalog.enter catalog.leave
movie.enter movie.make av.finishWriting movie.review movie.prepare movie.resume movie.list
movie.inspect movie.recover movie.copy movie.decode av.duration av.audio av.frame.0 av.frame.4 movie.leave
renew.enter renew.leave reserved.enter reserved.leave
large.enter large.prepare large.resume large.interrupt large.recover large.export large.leave
pending.enter pending.leave png.enter png.prepare png.recover png.resume png.leave
""".split()


def stages(raw, pid, final=False):
    if len(raw) > 8192 or (final and not raw.endswith(b"\n")):
        raise SystemExit("Invalid trace size or partial record")
    records = raw.decode("ascii").split("\n")[:-1]
    if len(records) > len(SEQUENCE) or (final and len(records) != len(SEQUENCE)):
        raise SystemExit("Extra or missing stages")
    owner = os.getpid()
    children = {}
    writer, parent = pid, owner
    for expected, row in zip(SEQUENCE, records):
        if expected in ("seed.enter", "audit.enter"):
            raw_pid = row.split(" ")[0]
            if not re.fullmatch(r"[1-9]\d{0,8}", raw_pid):
                raise SystemExit("Malformed nested XCTest identity")
            writer, parent = int(raw_pid), pid
            if writer in (1, pid, owner, *children.values()):
                raise SystemExit("Ambiguous child identity")
            children[expected.split(".")[0]] = writer
        if ".joined." in expected:
            writer, parent = pid, owner
        if row != f"{writer} {parent} {expected.format(**children)}":
            raise SystemExit("Unexpected marker or ownership at " + expected)
    return records



def supervise(command, env, trace, out, budget=180):
    """Bound only our own direct host; let its 35s-per-child owner finish normally."""
    start = time.monotonic()
    p = subprocess.Popen(command, env=env, stdin=subprocess.DEVNULL,
                         stdout=out, stderr=subprocess.STDOUT)
    shown = []
    invalid = False
    try:
        while True:
            ended = p.poll() is not None
            elapsed = time.monotonic() - start
            if os.fstat(out.fileno()).st_size > 1024 * 1024 or trace.stat().st_size > 8192:
                raise SystemExit("Diagnostic output budget exceeded")
            if not invalid:
                try:
                    current = stages(trace.read_bytes(), p.pid)
                    if current[:len(shown)] != shown:
                        raise SystemExit("Trace moved backwards")
                    for row in current[len(shown):]:
                        print(f"TRACE +{elapsed:.2f}s {row}", flush=True)
                    shown = current
                except (SystemExit, UnicodeError):
                    invalid = True
                    print("Trace rejected; allowing the child's own cleanup path to run", flush=True)
            if elapsed >= budget:
                raise SystemExit("Timeout, last verified: " + (shown[-1] if shown else "no mark"))
            if ended:
                break
            time.sleep(.05)
    finally:
        # Do not target a process group, a grandchild, or a PID from the fixture.
        # Any timeout aborts the job. On this path we cannot certify descendant
        # cleanup and leave the private scratch root to the disposable VM.
        if p.poll() is None:
            p.kill()
            try:
                p.wait(timeout=5)
            except subprocess.TimeoutExpired:
                raise SystemExit("Direct XCTest exit unconfirmed; stop")
            print("Stopped and reaped only the direct XCTest host", flush=True)
    if p.returncode != 0 or invalid:
        raise SystemExit(f"Unverified XCTest host; exit={p.returncode}, invalid_trace={invalid}")
    stages(trace.read_bytes(), p.pid, final=True)
    out.seek(0)
    check_media(out.read(1024 * 1024).decode("utf8", errors="replace").splitlines())
    print("MEDIA COMPLETE: 11 passed, 0 skipped; child seed SIGKILL and audit exit 0 matched")


def run():
    os.umask(0o077)
    host = Path(subprocess.check_output(["xcrun", "--find", "xctest"], timeout=15, text=True).strip())
    where = subprocess.check_output(["swift", "build", "--package-path", "app", "--show-bin-path"],
                                    timeout=30, text=True).strip()
    bundle = (Path(where) / "PackAppPackageTests.xctest").resolve(strict=True)
    if not host.is_absolute() or host.name != "xctest" or not host.is_file():
        raise SystemExit("Missing XCTest host")
    if not bundle.is_dir() or not bundle.is_relative_to(Path("app/.build").resolve(strict=True)):
        raise SystemExit("Unexpected test bundle")
    root = Path(tempfile.mkdtemp(dir=os.environ["RUNNER_TEMP"]))
    trace = root / "owned.trace"
    trace.touch(exist_ok=False)
    for name in ("tmp", "home"):
        (root / name).mkdir()
    env = {k: os.environ[k] for k in ("PATH", "DEVELOPER_DIR", "RUNNER_TRACKING_ID") if k in os.environ}
    env.update(HOME=str(root / "home"), CFFIXED_USER_HOME=str(root / "home"),
               TMPDIR=str(root / "tmp"), PACK_EVIDENCE_TRACE=str(trace), LANG="en_US.UTF-8")
    selection = ",".join(f"PackCoreTests.{SUITE}/{name}" for name in CASES)
    with tempfile.TemporaryFile(dir=root) as out:
        supervise([str(host), "-XCTest", selection, str(bundle)], env, trace, out)


if __name__ == "__main__":
    if sys.platform != "darwin" or os.environ.get("GITHUB_ACTIONS") != "true" or not __debug__:
        raise SystemExit("Disposable hosted Mac with checks enabled required")
    if sys.argv[1:] == ["prepare"]:
        prepare()
    elif sys.argv[1:] == ["run"]:
        run()
    elif len(sys.argv) == 3 and sys.argv[1] == "packaged":
        check_packaged(Path(sys.argv[2]).read_text(errors="replace").splitlines())
    elif len(sys.argv) == 3 and sys.argv[1] == "revision":
        check_revision(Path(sys.argv[2]))
    else:
        raise SystemExit("Expected prepare, run, packaged or revision")
