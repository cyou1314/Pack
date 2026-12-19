"""Run two copies of the one inert Freefall XCTest in an owned fake home."""
import os
from pathlib import Path
import re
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

def run_case(xctest, bundle, root, home, tmp, profile, phase):
    env = {"PATH": "/usr/bin:/bin", "HOME": str(home), "CFFIXED_USER_HOME": str(home),
           "TMPDIR": str(tmp), "LANG": "en_US.UTF-8", "PACK_TEST_FREEFALL_STAGE_RESTART": "1",
           "PACK_TEST_STAGE_PHASE": phase}
    cmd = ["/usr/bin/sandbox-exec", "-D", f"ROOT={root}", "-f", str(profile),
           str(xctest), "-XCTest", CASE, str(bundle)]
    with tempfile.TemporaryFile(dir=tmp) as log:
        result = subprocess.run(cmd, env=env, cwd=root, stdin=subprocess.DEVNULL,
                                stdout=log, stderr=subprocess.STDOUT, timeout=35, close_fds=True)
        require(result.returncode == 0 and os.fstat(log.fileno()).st_size <= 65536, f"XCTEST_{phase}")
        log.seek(0)
        events = EVENT.findall(log.read().decode("utf-8", "replace"))
        exact = CASE.replace("/", " ")
        require(events == [(exact, "started"), (exact, "passed")], f"EXACT_XCTEST_RECEIPT_{phase}")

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
    with tempfile.TemporaryDirectory(prefix="pack-freefall-restart-", dir=container) as temp:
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
            write_once(root_fd, "witness.sb", PROFILE.encode("ascii"))
            profile = root / "witness.sb"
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
            run_case(xctest, bundle, root, home, scratch, profile, "inspect")
            require(identity(os.fstat(apps_fd)) == identity(os.stat("Applications", dir_fd=home_fd,
                                                                    follow_symlinks=False)),
                    "APPLICATIONS_STILL_AT_ORIGINAL_PATH")
            require(os.listdir(home_fd) == ["Applications"] and snapshot(apps_fd, stage_fd) == before, "PRESERVED_STAGE")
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
