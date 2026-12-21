"""Local-only, read-only Codex App Server account projection for Pack.

The caller owns a dedicated, explicitly selected, trusted app-server stdio pair
and closes it after this call. Never pass a network or browser transport. This
module does not start processes, select a profile, bind accounts or run jobs.

Protocol: https://learn.chatgpt.com/docs/app-server#1-check-auth-state
"""

from __future__ import annotations

from enum import Enum
from threading import Event
import json
import math
import os
import secrets
import selectors
import stat
import time


class AccountStatus(str, Enum):
    CHATGPT_REPORTED = "chatgpt_reported_management_unverified"
    API_KEY = "api_key"
    NOT_SIGNED_IN = "not_signed_in"
    OPENAI_ACCOUNT_NOT_REQUIRED = "openai_account_not_required"
    OTHER_ACCOUNT = "other_account"
    UNSUPPORTED = "unsupported"
    PROTOCOL_ERROR = "protocol_error"
    UNAVAILABLE = "unavailable"


_MAX_FRAME = 8192
_MAX_BYTES = 32768
_MAX_FRAMES = 24


class _ProtocolError(Exception):
    pass


class _Unsupported(Exception):
    pass


def _unique_fields(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise _ProtocolError()
        result[key] = value
    return result


def _reject_constant(_name):
    raise _ProtocolError()


class _Wire:
    def __init__(self, stdin_fd: int, stdout_fd: int, deadline: float, cancellation: Event | None):
        self.stdin = stdin_fd
        self.stdout = stdout_fd
        self.deadline = deadline
        self.cancellation = cancellation
        self.buffer = bytearray()
        self.bytes_left = _MAX_BYTES
        self.frames_left = _MAX_FRAMES

    def _ready(self, fd: int, kind: int):
        with selectors.DefaultSelector() as selector:
            selector.register(fd, kind)
            while True:
                remaining = self.deadline - time.monotonic()
                if remaining <= 0 or (self.cancellation is not None and self.cancellation.is_set()):
                    raise TimeoutError()
                interval = remaining if self.cancellation is None else min(remaining, 0.025)
                if selector.select(interval):
                    return

    def send(self, frame):
        pending = memoryview(json.dumps(frame, separators=(",", ":")).encode("ascii") + b"\n")
        while pending:
            self._ready(self.stdin, selectors.EVENT_WRITE)
            try:
                written = os.write(self.stdin, pending)
            except BlockingIOError:
                continue
            if not written:
                raise OSError()
            pending = pending[written:]

    def _frame(self):
        if self.frames_left <= 0:
            raise _ProtocolError()
        while True:
            end = self.buffer.find(b"\n")
            if end >= 0:
                if not 0 < end <= _MAX_FRAME:
                    raise _ProtocolError()
                raw = bytes(self.buffer[:end])
                del self.buffer[:end + 1]
                self.frames_left -= 1
                frame = json.loads(raw.decode("utf-8"), object_pairs_hook=_unique_fields,
                                   parse_constant=_reject_constant)
                if not isinstance(frame, dict):
                    raise _ProtocolError()
                return frame
            if len(self.buffer) > _MAX_FRAME or self.bytes_left <= 0:
                raise _ProtocolError()
            self._ready(self.stdout, selectors.EVENT_READ)
            try:
                chunk = os.read(self.stdout, min(4096, self.bytes_left))
            except BlockingIOError:
                continue
            if not chunk:
                raise OSError()
            self.bytes_left -= len(chunk)
            self.buffer.extend(chunk)

    def result_for(self, request_id: int):
        while True:
            if (time.monotonic() >= self.deadline
                    or (self.cancellation is not None and self.cancellation.is_set())):
                raise TimeoutError()
            frame = self._frame()
            if "method" in frame:
                if ("id" in frame or "result" in frame or "error" in frame
                        or not isinstance(frame["method"], str)):
                    # Never respond to a server request, including token refresh.
                    raise _ProtocolError()
                if frame["method"] in ("account/updated", "account/login/completed"):
                    # An event is not joined to the snapshot being read. Fail
                    # closed rather than present a potentially stale result.
                    raise OSError()
                continue
            if type(frame.get("id")) is not int or frame["id"] != request_id:
                raise _ProtocolError()
            if ("result" in frame) == ("error" in frame):
                raise _ProtocolError()
            if "error" in frame:
                error = frame["error"]
                if not isinstance(error, dict) or type(error.get("code")) is not int:
                    raise _ProtocolError()
                if error["code"] == -32601:
                    raise _Unsupported()
                raise OSError()
            if not isinstance(frame["result"], dict):
                raise _ProtocolError()
            return frame["result"]


def _classify(result: dict) -> AccountStatus:
    if "account" not in result or type(result.get("requiresOpenaiAuth")) is not bool:
        raise _ProtocolError()
    account = result["account"]
    if account is None:
        if result["requiresOpenaiAuth"]:
            return AccountStatus.NOT_SIGNED_IN
        return AccountStatus.OPENAI_ACCOUNT_NOT_REQUIRED
    if not isinstance(account, dict) or not isinstance(account.get("type"), str) or not account["type"]:
        raise _ProtocolError()
    if account["type"] == "apiKey":
        if not result["requiresOpenaiAuth"]:
            raise _ProtocolError()
        return AccountStatus.API_KEY
    if account["type"] == "chatgpt":
        # account/read provides no managed/external auth-mode binding. Email,
        # plan, workspace, IDs and any unknown fields never leave this function.
        return AccountStatus.CHATGPT_REPORTED
    return AccountStatus.OTHER_ACCOUNT


def probe_local_stdio(stdin_fd: int, stdout_fd: int, *, timeout: float = 3.0,
                      cancellation: Event | None = None) -> AccountStatus:
    """Read one account using the caller's distinct local stdin/stdout pipes.

    Only return a fixed status: never credentials, email, plan, quota, raw
    errors, or authorization to use a subscription. The caller owns teardown.
    """
    try:
        if (type(stdin_fd) is not int or type(stdout_fd) is not int or stdin_fd == stdout_fd
                or type(timeout) not in (int, float) or not math.isfinite(timeout) or not 0 < timeout <= 10
                or (cancellation is not None and not isinstance(cancellation, Event))
                or (cancellation is not None and cancellation.is_set())
                or not stat.S_ISFIFO(os.fstat(stdin_fd).st_mode)
                or not stat.S_ISFIFO(os.fstat(stdout_fd).st_mode)):
            return AccountStatus.UNAVAILABLE
        blocking_states = []
        try:
            for fd in (stdin_fd, stdout_fd):
                blocking_states.append((fd, os.get_blocking(fd)))
                os.set_blocking(fd, False)
            wire = _Wire(stdin_fd, stdout_fd, time.monotonic() + timeout, cancellation)
            initialize_id = secrets.randbits(52)
            read_id = secrets.randbits(52) | (1 << 52)
            wire.send({"method": "initialize", "id": initialize_id,
                       "params": {"clientInfo": {"name": "pack_account_probe",
                                                 "title": "Pack Account Check", "version": "1.0"}}})
            wire.result_for(initialize_id)
            wire.send({"method": "initialized", "params": {}})
            wire.send({"method": "account/read", "id": read_id, "params": {"refreshToken": False}})
            return _classify(wire.result_for(read_id))
        finally:
            for fd, was_blocking in blocking_states:
                try:
                    os.set_blocking(fd, was_blocking)
                except OSError:
                    pass
    except _Unsupported:
        return AccountStatus.UNSUPPORTED
    except (_ProtocolError, ValueError, RecursionError):
        return AccountStatus.PROTOCOL_ERROR
    except (OSError, OverflowError):
        return AccountStatus.UNAVAILABLE
