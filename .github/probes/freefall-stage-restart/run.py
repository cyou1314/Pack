"""Run two copies of the one inert Freefall XCTest in an owned fake home."""
import os
from pathlib import Path
import re
import select
import socket
import stat
import subprocess
import sys
import tempfile

CASE = "PackCoreTests.FreefallStageRestartTests/testPreviousStageSurvivesRestart"
EVENT = re.compile(r"^Test Case '-\[([^]]+)\]' (started|passed|failed|skipped)\b", re.MULTILINE)
XCTEST = re.compile(r"/Applications/Xcode[^/]*/Contents/Developer/.*?/xctest\Z")
STAGE = ".Pack-Freefall-Installer-Stage"
SENTINEL = b"synthetic restart fixture; not an installer\n"
DIR = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
FILE = os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_CLOEXEC

PROFILE = """(version 1)
(allow default)
(deny network*)
(deny file-write* (require-all (require-not (subpath (param "ROOT"))) (require-not (literal "/dev/null"))))
(deny mach-lookup (global-name "com.apple.securityd"))
(deny mach-lookup (global-name "com.apple.secd"))
(deny process-exec (literal "/usr/bin/open"))
(deny process-exec (literal "/usr/bin/hdiutil"))
(deny process-exec (literal "/usr/bin/pbcopy"))
(deny process-exec (literal "/usr/bin/pbpaste"))
(deny process-exec (regex #"/PackApp$"))
(deny process-exec (regex #"/Freefall[.]app/Contents/MacOS/"))
"""

def require(value, label):
    if not value:
        raise AssertionError(label)

def mkdir_private(path):
    path.mkdir(mode=0o700)
    st = path.lstat()
    require(st.st_uid == os.getuid() and stat.S_IMODE(st.st_mode) == 0o700, "PRIVATE_DIR")

def write_once(parent_fd, leaf, data):
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC
    fd = os.open(leaf, flags, 0o600, dir_fd=parent_fd)
    with os.fdopen(fd, "wb") as stream:
        stream.write(data)

def identity(st):
    return (st.st_dev, st.st_ino, st.st_mode, st.st_uid)

def snapshot(apps_fd, stage_fd):
    require(os.listdir(apps_fd) == [STAGE], "NO_APP_OR_EXTRA_APPS_ENTRY")
    require(os.listdir(stage_fd) == ["sentinel.txt"], "STAGE_ENTRIES")
    fd = os.open("sentinel.txt", FILE, dir_fd=stage_fd)
    with os.fdopen(fd, "rb") as stream:
        st = os.fstat(fd)
        require(stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_uid == os.getuid()
                and stat.S_IMODE(st.st_mode) == 0o600 and st.st_size == len(SENTINEL), "SENTINEL_IDENTITY")
        data = stream.read(len(SENTINEL) + 1)
        require(data == SENTINEL, "SENTINEL_BYTES")
    require(identity(os.fstat(stage_fd)) == identity(os.stat(STAGE, dir_fd=apps_fd, follow_symlinks=False)),
            "STAGE_STILL_AT_ORIGINAL_PATH")
    return (identity(os.fstat(apps_fd)), identity(os.fstat(stage_fd)), identity(st), data)

WITNESS = """
import errno, socket, subprocess, sys
from pathlib import Path
try:
    if sys.argv[1] == "socket":
        with socket.create_connection(("127.0.0.1", int(sys.argv[2])), timeout=1) as client:
            client.sendall(b"pack-owned-witness")
    elif sys.argv[1] == "write":
        Path(sys.argv[2]).write_bytes(b"plain write control")
    elif sys.argv[1] == "execute":
        subprocess.run([sys.argv[2]], check=True, timeout=1)
    else:
        raise SystemExit(91)
except PermissionError as exc:
    raise SystemExit(51 if exc.errno in (errno.EPERM, errno.EACCES) else 91)
except (OSError, subprocess.SubprocessError):
    raise SystemExit(91)
"""

def runtime_witness(root, home, tmp, profile, outside):
    """Obtain paired denial evidence before any XCTest process starts."""
    env = {"PATH": "/usr/bin:/bin", "HOME": str(home), "CFFIXED_USER_HOME": str(home),
           "TMPDIR": str(tmp), "LANG": "en_US.UTF-8"}
    prefix = ["/usr/bin/sandbox-exec", "-D", f"ROOT={root}", "-f", str(profile)]
    def check(label, param, arm, expected):
        args = arm + [sys.executable, "-I", "-S", "-B", "-c", WITNESS, label, str(param)]
        r = subprocess.run(args, cwd=root, env=env, stdin=subprocess.DEVNULL,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5,
                           close_fds=True)
        require(r.returncode == expected, f"RUNTIME_FENCE_{label}_{expected}")
    inside = tmp / "inside-write-control"
    check("write", inside, prefix, 0)
    require(inside.read_bytes() == b"plain write control", "INSIDE_WRITE_CONTROL")
    writable = outside / "write-control"
    check("write", writable, [], 0)
    require(writable.read_bytes() == b"plain write control", "WRITE_CONTROL")
    writable.write_bytes(b"must remain")
    check("write", writable, prefix, 51)
    require(writable.read_bytes() == b"must remain", "WRITE_FENCE")
    executable = outside / "PackApp"
    executable.write_bytes(b"#!/bin/sh\nexit 0\n")
    executable.chmod(0o700)
    check("execute", executable, [], 0)
    check("execute", executable, prefix, 51)
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        port = listener.getsockname()[1]
        check("socket", port, [], 0)
        listener.settimeout(1)
        conn, peer = listener.accept()
        with conn:
            conn.settimeout(1)
            with conn.makefile("rb") as stream:
                require(peer[0] == "127.0.0.1" and stream.read(32) == b"pack-owned-witness",
                        "OWNED_SOCKET_CONTROL")
        check("socket", port, prefix, 51)
        require(not select.select([listener], [], [], 0.15)[0], "SOCKET_FENCE")
    require(profile.read_bytes() == PROFILE.encode("ascii"), "IMMUTABLE_PROFILE")
    print("PASS runtime fence: owned socket, outside write and inert executable explicitly denied", flush=True)

def classify_failure(result, log, phase):
    at_most = 65536
    if os.fstat(log.fileno()).st_size > at_most:
        print(f"FIXTURE STOP {phase}: LOG_OVERSIZE", flush=True)
        return
    log.seek(0)
    raw = log.read(at_most + 1).decode("utf-8", "replace")
    exact = CASE.replace("/", " ")
    events = [event for name, event in EVENT.findall(raw) if name == exact]
    if events == ["started", "failed"]:
        event_label = "EXACT_STARTED_FAILED"
    elif events == ["started", "passed"]:
        event_label = "EXACT_STARTED_PASSED"
    elif events == ["started"]:
        event_label = "EXACT_STARTED_NO_END"
    elif "skipped" in events:
        event_label = "EXACT_SKIP_OBSERVED"
    elif not events:
        event_label = "NO_EXACT_EVENT_OBSERVED"
    else:
        event_label = "OTHER_EXACT_EVENTS"
    acceptable = ("ENTERED", "PHASE_ENV_OK", "CWD_HOME_OK", "ROOT_FD_OK", "HOME_FD_OK",
                  "BOOTSTRAP_OK", "CALL_STARTED",
                  "CALL_RETURNED" if phase == "seed" else "STAGE_REPORTED_PENDING")
    signals = [row[len("PACK_STAGE_FIXTURE_"):] for row in raw.splitlines()
               if row.startswith("PACK_STAGE_FIXTURE_")]
    reached = 0
    for seen, expected in zip(signals, acceptable):
        if seen != expected:
            break
        reached += 1
    if result.returncode < 0:
        exit_label = "EXIT_SIGNAL"
    else:
        exit_label = "EXIT_ZERO" if result.returncode == 0 else "EXIT_NONZERO"
    last = acceptable[reached - 1] if reached else "NONE"
    print(f"FIXTURE STOP {phase}: {exit_label} {event_label} milestone_prefix={reached} last={last}", flush=True)

def run_case(xctest, bundle, root, home, tmp, profile, phase):
    env = {"PATH": "/usr/bin:/bin", "HOME": str(home), "CFFIXED_USER_HOME": str(home),
           "TMPDIR": str(tmp), "LANG": "en_US.UTF-8", "PACK_TEST_FREEFALL_STAGE_RESTART": "1",
           "PACK_TEST_STAGE_PHASE": phase}
    cmd = ["/usr/bin/sandbox-exec", "-D", f"ROOT={root}", "-f", str(profile),
           str(xctest), "-XCTest", CASE, str(bundle)]
    with tempfile.TemporaryFile(dir=tmp) as log:
        result = subprocess.run(cmd, env=env, cwd=root, stdin=subprocess.DEVNULL,
                                stdout=log, stderr=subprocess.STDOUT, timeout=35, close_fds=True)
        if result.returncode != 0 or os.fstat(log.fileno()).st_size > 65536:
            classify_failure(result, log, phase)
            raise AssertionError(f"XCTEST_{phase}")
        log.seek(0)
        events = EVENT.findall(log.read(65536).decode("utf-8", "replace"))
        exact = CASE.replace("/", " ")
        if events != [(exact, "started"), (exact, "passed")]:
            classify_failure(result, log, phase)
            raise AssertionError(f"EXACT_XCTEST_RECEIPT_{phase}")

def main():
    require(sys.platform == "darwin" and os.uname().machine == "arm64"
            and os.getuid() == os.geteuid() != 0 and len(sys.argv) == 3
            and os.environ.get("PACK_ARM_FREEFALL_STAGE_RESTART") == "1"
            and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted", "UNARMED")
    container = Path(os.environ["RUNNER_TEMP"]).resolve(strict=True)
    xctest, bundle = (Path(s).resolve(strict=True) for s in sys.argv[1:])
    require(XCTEST.fullmatch(str(xctest)) and xctest.is_file()
            and bundle.is_relative_to(container) and bundle.name == "PackAppPackageTests.xctest"
            and bundle.is_dir(), "PINNED_TEST_INPUTS")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="pack-freefall-restart-", dir=container) as temp, \
            tempfile.TemporaryDirectory(prefix="pack-freefall-fence-", dir=container) as fence:
        root = Path(temp).resolve(strict=True)
        home, scratch = root / "fake-home", root / "tmp"
        for path in (home, scratch):
            mkdir_private(path)
        fds = []
        def hold(path, parent=None):
            fd = os.open(path, DIR, dir_fd=parent)
            fds.append(fd)
            return fd
        try:
            root_fd, home_fd = hold(root), hold(home)
            rs, hs = os.fstat(root_fd), os.fstat(home_fd)
            for phase in ("seed", "inspect"):
                write_once(root_fd, phase + ".boot",
                           f"v1 {phase} {rs.st_dev} {rs.st_ino} {hs.st_dev} {hs.st_ino}\n".encode("ascii"))
            outside = Path(fence).resolve(strict=True)
            fence_fd = hold(outside)
            write_once(fence_fd, "witness.sb", PROFILE.encode("ascii"))
            profile = outside / "witness.sb"
            runtime_witness(root, home, scratch, profile, outside)
            run_case(xctest, bundle, root, home, scratch, profile, "seed")
            require(os.listdir(home_fd) == ["Applications"], "SEED_HOME_ENTRIES")
            apps_fd = hold("Applications", home_fd)
            stage_fd = hold(STAGE, apps_fd)
            for fd in (apps_fd, stage_fd):
                st = os.fstat(fd)
                require(st.st_uid == os.getuid() and stat.S_IMODE(st.st_mode) == 0o700, "OWNED_PRIVATE_STAGE")
            require(os.listdir(stage_fd) == [], "EMPTY_STAGE")
            write_once(stage_fd, "sentinel.txt", SENTINEL)
            before = snapshot(apps_fd, stage_fd)
            witness_fd = os.open("sentinel.txt", FILE, dir_fd=stage_fd)
            fds.append(witness_fd)
            require(identity(os.fstat(witness_fd)) == before[2], "HELD_SENTINEL_MATCHES")
            require(profile.read_bytes() == PROFILE.encode("ascii"), "IMMUTABLE_PROFILE")
            run_case(xctest, bundle, root, home, scratch, profile, "inspect")
            require(identity(os.fstat(apps_fd)) == identity(os.stat("Applications", dir_fd=home_fd,
                                                                    follow_symlinks=False)),
                    "APPLICATIONS_STILL_AT_ORIGINAL_PATH")
            require(identity(os.fstat(home_fd)) == identity(os.stat("fake-home", dir_fd=root_fd,
                                                                    follow_symlinks=False))
                    and identity(os.lstat(root)) == identity(os.fstat(root_fd)), "HELD_ROOT_AND_HOME_MATCH")
            require(os.listdir(home_fd) == ["Applications"] and snapshot(apps_fd, stage_fd) == before
                    and identity(os.fstat(witness_fd)) == before[2]
                    and profile.read_bytes() == PROFILE.encode("ascii"), "PRESERVED_STAGE")
        finally:
            for fd in reversed(fds):
                os.close(fd)
    print("PASS Freefall synthetic stage restart: two fresh processes, same private stage, no installation")

if __name__ == "__main__":
    try:
        main()
    except AssertionError as exc:
        raise SystemExit("BLOCKED Freefall synthetic stage restart: " + str(exc)) from None
    except (OSError, KeyError, subprocess.SubprocessError):
        raise SystemExit("BLOCKED Freefall synthetic stage restart: runner or owned scratch") from None
