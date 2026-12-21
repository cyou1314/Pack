"""Unregistered direct-child transport for the Pack Codex account probe.

The future caller owns product consent and binary provenance. The current
transport uses only a private caller-provided scratch directory and does not
select a real Codex profile, invoke login, create sessions or dispatch work.
refreshToken:false in the wire probe is not an offline or no-refresh promise.
"""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
from threading import Event, Thread
import hashlib
import hmac
import math
import os
import re
import stat
import subprocess
import time

from codex_account_status import AccountStatus, probe_local_stdio


_MAX_BINARY_BYTES = 512 * 1024 * 1024
_CLEANUP_BUDGET = 0.24
_GRACE = 0.06
_UNAVAILABLE = AccountStatus.UNAVAILABLE


@dataclass(frozen=True)
class PinnedAccountProbeExecutable:
    executable: Path
    sha256: str
    scratch_directory: Path


def _signature(st):
    return (st.st_dev, st.st_ino, st.st_mode, st.st_uid,
            st.st_size, st.st_mtime_ns, st.st_ctime_ns)


def _valid_executable(st):
    return (stat.S_ISREG(st.st_mode) and st.st_uid in (0, os.geteuid())
            and not st.st_mode & 0o022 and 0 < st.st_size <= _MAX_BINARY_BYTES)


def _remaining(deadline: float, cancellation: Event | None) -> float:
    result = deadline - time.monotonic()
    if result <= 0 or (cancellation is not None and cancellation.is_set()):
        raise TimeoutError()
    return result


def _pin(launch: PinnedAccountProbeExecutable, deadline: float, cancellation: Event | None):
    binary = launch.executable
    scratch = launch.scratch_directory
    if (not isinstance(binary, Path) or not isinstance(scratch, Path)
            or not binary.is_absolute() or not scratch.is_absolute()
            or not isinstance(launch.sha256, str) or re.fullmatch(r"[0-9a-f]{64}", launch.sha256) is None
            or binary.resolve(strict=True) != binary or scratch.resolve(strict=True) != scratch):
        raise ValueError()
    wd = scratch.lstat()
    if not stat.S_ISDIR(wd.st_mode) or wd.st_uid != os.geteuid() or wd.st_mode & 0o077:
        raise ValueError()
    with os.scandir(scratch) as entries:
        if next(entries, None) is not None:
            raise ValueError()
    digest = hashlib.sha256()
    fd = os.open(binary, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        before = os.fstat(fd)
        if not _valid_executable(before) or not os.access(binary, os.X_OK):
            raise ValueError()
        length = 0
        while True:
            _remaining(deadline, cancellation)
            data = os.read(fd, 128 * 1024)
            if not data:
                break
            length += len(data)
            if length > before.st_size:
                raise ValueError()
            digest.update(data)
        if (length != before.st_size or _signature(before) != _signature(os.fstat(fd))
                or not hmac.compare_digest(digest.hexdigest(), launch.sha256)):
            raise ValueError()
    finally:
        os.close(fd)
    # A production caller still needs an audited, immutable binary location.
    # Recheck the prepared local path immediately before the path-based exec.
    if (_signature(before) != _signature(binary.lstat())
            or _signature(wd) != _signature(scratch.lstat())):
        raise ValueError()


def _wait(child, maximum: float, deadline: float):
    try:
        return child.wait(timeout=max(0.0, min(maximum, deadline - time.monotonic())))
    except subprocess.TimeoutExpired:
        return None


def _take_care_of_direct_child(child, deadline: float) -> bool:
    # Own and reap only the direct process started by this Popen instance.
    # Never signal a pre-existing process or discover/kill unrelated children.
    for stream in (child.stdin, child.stdout):
        if stream is not None:
            try:
                stream.close()
            except OSError:
                pass
    code = _wait(child, _GRACE, deadline)
    if code is not None:
        return code == 0
    try:
        child.terminate()
    except OSError:
        pass
    if _wait(child, _GRACE, deadline) is None:
        try:
            child.kill()
        except OSError:
            pass
        if _wait(child, _CLEANUP_BUDGET, deadline) is None:
            # Some kernel states delay exit beyond SIGKILL. Keep a direct-child
            # reaper rather than blocking the caller or touching any other PID.
            Thread(target=child.wait, daemon=True, name="pack-account-probe-reaper").start()
    return False


def probe_pinned_direct_child(
    launch: PinnedAccountProbeExecutable, *, timeout: float = 3.0, cancellation: Event | None = None,
) -> AccountStatus:
    """Run one read-only stdio probe and return only a fixed, non-PII status."""
    if (not isinstance(launch, PinnedAccountProbeExecutable) or type(timeout) not in (int, float)
            or not 0.40 <= timeout <= 10.0 or not math.isfinite(timeout)
            or (cancellation is not None and not isinstance(cancellation, Event))):
        return _UNAVAILABLE
    deadline = time.monotonic() + timeout
    wire_deadline = deadline - _CLEANUP_BUDGET
    child = None
    status = _UNAVAILABLE
    clean_exit = False
    try:
        _pin(launch, wire_deadline, cancellation)
        _remaining(wire_deadline, cancellation)
        binary = str(launch.executable)
        scratch = str(launch.scratch_directory)
        child = subprocess.Popen(
            [binary, "app-server", "--listen", "stdio://"], executable=binary,
            cwd=scratch, env={"HOME": scratch, "TMPDIR": scratch, "LANG": "C"},
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            shell=False, close_fds=True, start_new_session=True, bufsize=0,
        )
        if child.stdin is not None and child.stdout is not None:
            status = probe_local_stdio(child.stdin.fileno(), child.stdout.fileno(),
                                       timeout=_remaining(wire_deadline, cancellation),
                                       cancellation=cancellation)
    except (OSError, ValueError, OverflowError):
        status = _UNAVAILABLE
    finally:
        if child is not None:
            clean_exit = _take_care_of_direct_child(child, deadline)
    if cancellation is not None and cancellation.is_set():
        return _UNAVAILABLE
    if not clean_exit and status not in (AccountStatus.PROTOCOL_ERROR, _UNAVAILABLE):
        return _UNAVAILABLE
    return status
