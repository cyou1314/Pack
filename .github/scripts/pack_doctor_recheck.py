#!/usr/bin/env python3
"""Isolated CI checks for the real relocated preloaded .command --doctor only."""
import errno
import hashlib
import os
from pathlib import Path
import platform
import socket
import stat
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from pack_listener_audit import audit, AuditError

ENTRY = "Start-Pack-Trial.command"
PY = "PythonRuntime/bin/python3.12"
BIND = ("127.0.0.1", 8794)
LAUNCHER_BLOB = "7702bad7609717647f9b671a307a6fbae39af480"
READY = [
    "DEPENDENCIES=PRELOADED",
    "READINESS_SCOPE=THIS_LOCAL_TRIAL_ONLY",
    "SHARED_TRUSTED_HUB=UNVERIFIED_DISABLED",
    "CROSS_DEVICE_PAID_AUTHORITY=NOT_GRANTED",
    "GOOGLE_AND_PROVIDER_CHECK=NOT_PERFORMED",
    "PACK_TRIAL_DOCTOR=READY",
]
BLOCKED = "PACK_TRIAL_DOCTOR=BLOCKED"
ERRORS = {
    "PORT_HELD": "测试端口 8794 不可用。先确认占用它的服务，再重试；诊断不会关闭任何服务。",
    "ENTRY_CHANGED": "文件校验失败：" + ENTRY,
    "GUARD": "随包运行时或启动文件校验失败，请重新获取完整的内部候选包。",
}

# Same outbound fence as the lifecycle proof. Allow only the real entry,
# verified bundled interpreter and the utilities used for integrity checks.
# Root W_OK is part of doctor. Disallow writes to every descendant.
PROFILE = r"""
(version 1)
(allow default)
(deny network-outbound)
(deny file-write* (require-all (subpath (param "KIT")) (require-not (literal (param "KIT")))))
(deny process-exec
    (require-not (require-any
        (literal (param "ENTRY")) (literal (param "PYTHON"))
        (literal "/bin/bash") (literal "/usr/bin/dirname")
        (literal "/usr/bin/shasum") (regex #"^/usr/bin/perl[0-9.]*$")
        (literal "/usr/bin/find") (literal "/usr/bin/stat")
        (literal "/usr/bin/ditto") (literal "/usr/bin/codesign"))))
"""


def require(condition, category):
    if not condition:
        raise AuditError(category)


def snapshot(root):
    """Check file bytes, permissions, times, link targets and directory identity."""
    state = {}
    for path in [root, *root.rglob("*")]:
        info = path.lstat()
        if stat.S_ISREG(info.st_mode):
            with path.open("rb") as f:
                value = hashlib.file_digest(f, "sha256").digest()
        elif stat.S_ISLNK(info.st_mode):
            value = path.readlink()
        else:
            require(stat.S_ISDIR(info.st_mode), "UNEXPECTED_FILE_TYPE")
            value = None
        state[path.relative_to(root)] = (info.st_ino, info.st_mode, info.st_mtime_ns,
                                         info.st_ctime_ns, value)
    return state


def run_fenced(root, label, argv):
    scratch = root.parent / ("audit-" + label)
    scratch.mkdir(mode=0o700)
    home, temp = scratch / "home", scratch / "tmp"
    home.mkdir(mode=0o700)
    temp.mkdir(mode=0o700)
    env = {"HOME": str(home), "TMPDIR": str(temp), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
           "LC_CTYPE": "UTF-8"}
    cmd = ["/usr/bin/sandbox-exec", "-D", f"KIT={root}", "-D", f"ENTRY={root / ENTRY}",
           "-D", f"PYTHON={root / PY}", "-p", PROFILE, *argv]
    before = snapshot(root)
    result = subprocess.run(cmd, env=env, cwd=scratch, capture_output=True, timeout=75, text=True)
    if result.returncode or result.stderr:
        known = ("NETWORK_NOT_DENIED", "EXEC_NOT_DENIED", "WRITE_NOT_DENIED", "sandbox-exec:",
                 "Operation not permitted", "Permission denied", "试用包所在目录不可写",
                 "App 解压失败", "开发签名校验失败", BLOCKED)
        print("DOCTOR_CLASS", label, result.returncode,
              [k for k in known if k in result.stderr], flush=True)
    require(snapshot(root) == before, "CANDIDATE_CHANGED")
    require(not any(home.iterdir()) and not any(temp.iterdir()), "DIAGNOSTIC_RESIDUE")
    require(not any(os.path.lexists(root / name) for name in (
        "Pack-Trial", ".trial-runtime", "venv", ".venv", "pyvenv.cfg")), "TRIAL_INITIALIZED")
    return result


def verify_fence(root):
    # Inert stand-ins must be denied by the kernel even via absolute paths.
    stubs = []
    for name in ("python3.12", "pip3"):
        stub = root.parent / name
        stub.write_text("#!/bin/bash\nexit 97\n")
        stub.chmod(0o700)
        stubs.append(stub)
    code = """
import errno, socket, subprocess, sys
from pathlib import Path
def forbidden(fn, category):
    try:
        fn()
    except OSError as e:
        if e.errno in (errno.EPERM, errno.EACCES):
            return
    raise SystemExit(category)
with socket.socket() as client:
    forbidden(lambda: client.connect(("127.0.0.1", int(sys.argv[1]))), "NETWORK_NOT_DENIED")
for path in sys.argv[2:4]:
    forbidden(lambda: subprocess.run([path]), "EXEC_NOT_DENIED")
forbidden(lambda: Path(sys.argv[4]).touch(), "WRITE_NOT_DENIED")
print("FENCE_PROVED")
"""
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        probe.listen(1)
        result = run_fenced(root, "fence", [root / PY, "-I", "-B", "-c", code,
                            str(probe.getsockname()[1]), *stubs, root / ".write-canary"])
    require(result.returncode == 0 and result.stdout.strip() == "FENCE_PROVED"
            and not result.stderr, "FENCE_NOT_PROVEN")
    print("DOCTOR_FENCE_PASS outbound=denied external_python_and_pip_exec=denied kit_write=denied")


def check(root, label, expected="READY", owner=None):
    audit(label + "-before", owner)
    result = run_fenced(root, label, [root / ENTRY, "--doctor"])
    audit(label + "-after", owner)
    lines = result.stdout.splitlines()
    err = result.stderr.splitlines()
    markers = [s for s in lines if "=" in s]
    print("DOCTOR_RECEIPT", label, "rc", result.returncode,
          "preloaded", lines.count(READY[0]), "ready", lines.count(READY[-1]),
          "blocked", err.count(BLOCKED), "errors", len(err), flush=True)
    if expected == "READY":
        require(result.returncode == 0 and markers == READY and not err, "READY_CONTRACT")
    else:
        require(result.returncode == 1 and not markers and err == [BLOCKED, ERRORS[expected]],
                "BLOCKED_CONTRACT_" + expected)
    print("DOCTOR_CASE_PASS", label, expected, "unchanged=1 no_venv_cache_workspace=1", flush=True)


def main(root):
    require(sys.platform == "darwin" and platform.machine() == "arm64", "NOT_MAC_ARM64")
    require(" " in root.name and "试用" in root.name, "RELOCATION_MISSING")
    launcher = (root / "trial-launch.py").read_bytes()
    blob = hashlib.sha1(b"blob %d\0" % len(launcher) + launcher, usedforsecurity=False).hexdigest()
    require(blob == LAUNCHER_BLOB and (root / PY).resolve(strict=True) == root / PY,
            "UNEXPECTED_LAUNCHER")
    # The pinned --doctor returns before launch or hub_python. The PRELOADED
    # marker requires the package interpreter, prefixes, architecture and pins.
    require((root / ENTRY).read_text().splitlines()[-1] ==
            'exec "$python" -I -B "$here/trial-launch.py" --preloaded-runtime "$@"',
            "UNEXPECTED_EXEC")
    verify_fence(root)
    check(root, "clean")
    with socket.socket() as holder:
        holder.bind(BIND)
        holder.listen(1)
        descriptor = holder.fileno()
        check(root, "occupied", "PORT_HELD", os.getpid())
        # The before/after lsof -sTCP:LISTEN records attest listening state.
        # Darwin may define SO_ACCEPTCONN without supporting it in getsockopt.
        require(holder.fileno() == descriptor and holder.getsockname() == BIND
                and holder.getsockopt(socket.SOL_SOCKET, socket.SO_TYPE) == socket.SOCK_STREAM,
                "PORT_OWNER_DISTURBED")
        try:
            require(holder.getsockopt(socket.SOL_SOCKET, socket.SO_ACCEPTCONN) == 1,
                    "HOLDER_NOT_LISTENING")
        except OSError as error:
            print("DOCTOR_ACCEPTCONN", errno.errorcode.get(error.errno, "UNKNOWN"), flush=True)
            if error.errno != errno.ENOPROTOOPT:
                raise
            audit("holder-confirmed", os.getpid())
        print("DOCTOR_OWNER_PASS same_socket=1 same_pid=1 listening=1")
    check(root, "released")
    for label, file, reason in (("command", ENTRY, "ENTRY_CHANGED"),
                                ("launcher", "trial-launch.py", "GUARD"),
                                ("missing-python", PY, "GUARD")):
        copy = root.parent / ("副本 " + label)
        subprocess.run(["/usr/bin/ditto", root, copy], check=True)
        target = copy / file
        if file == PY:
            target.parent.chmod(0o755)
            target.rename(target.with_name("held-aside"))
        else:
            with target.open("ab") as f:
                f.write(b"\n# CI-only inert change\n")
        check(copy, label, reason)
    print("DOCTOR_ONLY_PASS: verified diagnostics, no Finder, provisioning, Hub or App launch")


if __name__ == "__main__":
    try:
        main(Path(sys.argv[1]).resolve(strict=True))
    except (AuditError, OSError, subprocess.SubprocessError) as error:
        import traceback
        failure = traceback.extract_tb(error.__traceback__)[-1]
        print("DOCTOR_STOP", str(error) if isinstance(error, AuditError) else type(error).__name__,
              failure.name, failure.lineno, errno.errorcode.get(getattr(error, "errno", None), "-"))
        raise SystemExit(1) from None
