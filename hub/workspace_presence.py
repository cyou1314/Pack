"""Owner-only, ephemeral presence on one private loopback trial Hub.

No Drive files, network listeners, new credentials, tasks or durable membership.
Registration additionally proves access to this private trial directory. The
client signs with a fresh per-session key; only the Hub computes the age.
"""
import base64
import hashlib
import json
import os
import re
import secrets
import stat
import threading
import time

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey


def require(value):
    if not value:
        raise ValueError("invalid or inactive trial presence session")


def elapsed(start, end):
    # Monotonic alone can omit laptop sleep. A backwards wall clock or a
    # regressing tick invalidates freshness instead of extending it.
    return max(end[0] - start[0], end[1] - start[1]) if (
        end[0] >= start[0] and end[1] >= start[1]) else float("inf")


def parse(packet, proof):
    require(0 < len(packet) <= 1024 and packet.isascii() and re.fullmatch("[0-9a-f]{128}", proof))
    try:
        data = json.loads(packet)
        require(isinstance(data, dict) and set(data) == {
            "action", "workspace", "key", "nonce", "ticket", "target"})
        require(all(isinstance(value, str) for value in data.values()))
        require(data["action"] in {"register", "beat", "read", "disconnect", "revoke"})
        for field in ("key", "nonce", "workspace"):
            require(re.fullmatch("[0-9a-f]{64}" if field == "key" else "[0-9a-f]{32}", data[field]))
        require(re.fullmatch("[0-9a-f]{64}" if data["action"] == "revoke" else "", data["target"]))
        require(re.fullmatch("" if data["action"] == "register" else "[0-9a-f]{64}", data["ticket"]))
        key = bytes.fromhex(data["key"])
        Ed25519PublicKey.from_public_bytes(key).verify(
            bytes.fromhex(proof), b"PackTrialPresenceRequest/v1|" + packet.encode())
        return data, hashlib.sha256(key).hexdigest()
    except (KeyError, TypeError, ValueError, InvalidSignature) as exc:
        raise ValueError("invalid trial presence request") from None


def pin_local(path, nonce, digest, public):
    # A one-use public challenge file is created by the consenting App in
    # this owner-only directory. The Hub appends its public pin on that same
    # inode. A reply cannot select its own verification key.
    name = path / (".pack-presence-" + nonce)
    try:
        fd = os.open(name, os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            info = os.fstat(fd)
            require(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid()
                    and not info.st_mode & 0o077 and info.st_nlink == 1 and info.st_size == 64)
            require(os.read(fd, 64) == digest.encode())
            require(os.write(fd, public) == 32)
        finally:
            os.close(fd)
    except OSError:
        raise ValueError("local consent required") from None


class Directory:
    def __init__(self, path, workspace, principal):
        self.path = path
        self.workspace = workspace
        self.principal = principal
        self.key = Ed25519PrivateKey.generate()
        self.rows = {}

    def apply(self, packet, proof):
        request, device = parse(packet, proof)
        require(request["workspace"] == self.workspace)
        digest = hashlib.sha256(packet.encode()).hexdigest()
        now = (time.monotonic(), time.time())
        action = request["action"]
        if action == "register":
            # Do not evict a revocation to admit a delayed registration.
            require(device not in self.rows and len(self.rows) < 256)
            pin_local(self.path, request["nonce"], digest, self.key.public_key().public_bytes_raw())
            self.rows[device] = {"seen": None}
        else:
            row = self.rows.get(device)
            require(row and elapsed(row["issued"], now) < 45
                    and secrets.compare_digest(row["ticket"], request["ticket"]))
            if action == "beat":
                row["seen"] = now
            elif action == "disconnect":
                self.rows[device] = None
            elif action == "revoke":
                target = request["target"]
                require(target != device and target in self.rows)
                self.rows[target] = None

        next_ticket = ""
        if self.rows[device] is not None:
            next_ticket = secrets.token_hex(32)
            self.rows[device].update(issued=now, ticket=next_ticket)
        devices = []
        for identifier, row in self.rows.items():
            if not row:
                continue
            age = elapsed(row["seen"], now) if row["seen"] else float("inf")
            # Once observed stale or invalid, this sample cannot regain
            # freshness on a wall-clock round trip. Only beat replaces it.
            if age >= 90:
                row["seen"] = None
            # Milliseconds rounded up. Unknown is not evidence of offline.
            devices.append({"id": identifier, "age": int(age * 1000) + 1 if age < 90 else -1})
        receipt = json.dumps({"digest": digest, "workspace": self.workspace,
                              "next": next_ticket, "devices": devices}, separators=(",", ":")).encode()
        signature = self.key.sign(b"PackTrialPresenceReceipt/v1|" + receipt)
        return {"payload": base64.b64encode(receipt).decode(), "signature": signature.hex()}


def register(mcp, hub, path, workspace):
    # Only the fixed-address trial launcher calls this, after validating the
    # private workspace. Merely launching Pack never enrolls or pulses a device.
    lock = threading.Lock()
    directory = None

    @mcp.tool
    def trial_device_presence(packet: str, proof: str) -> dict:
        """Short-lived owner-only status. Requires an explicit local opt-in. No execution permission."""
        nonlocal directory
        me = hub.authenticate()
        hub.require(me)
        with lock:
            conn = hub.db()
            try:
                conn.execute("BEGIN IMMEDIATE")
                owner = conn.execute(
                    """SELECT id, token_hash FROM members WHERE id=? AND token_hash=?
                       AND name='owner' AND role='member' AND removed_at IS NULL
                       AND COALESCE(kind,'')<>'external' AND COALESCE(access_mode,'full')='full'""",
                    (me["id"], me["token_hash"])).fetchone()
                instance = conn.execute(
                    "SELECT instance_id FROM collaboration_extension_identity WHERE singleton=1").fetchone()
                require(owner and instance and instance[0])
                principal = (owner[0], owner[1], instance[0])
                if directory is None or directory.principal != principal:
                    directory = Directory(path, workspace, principal)
                return directory.apply(packet, proof)
            finally:
                conn.close()  # releases the read/revalidation transaction; no database changes
