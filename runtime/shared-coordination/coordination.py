"""Isolated no-spend coordination core. No listener, dispatch, or provider API."""
from contextlib import closing, contextmanager
import json
from pathlib import Path
import re
import secrets
import sqlite3
import time

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey


class Refused(ValueError):
    """No authorized state change occurred."""


def require(ok):
    if not ok:
        raise Refused("coordination request refused")


def hexval(v, length):
    return isinstance(v, str) and re.fullmatch(f"[0-9a-f]{{{length}}}", v) is not None


def message(pin, device, seq, issued, op, origin, digest, fence):
    return b"PackNoSpendCoord/v1:" + json.dumps(
        [pin, device, seq, issued, op, origin, digest, fence], separators=(",", ":"),
        ensure_ascii=True,
    ).encode("ascii")


class Coordinator:
    """The caller must operate a private DB on one trusted host.

    `pin` must be provisioned independently. This pin identifies a ledger, not
    a server's TLS certificate, and cannot detect rollback of that same ledger.
    """

    @classmethod
    def provision(cls, path, *, clock=time.time):
        # Explicit one-time provisioning, never called on an open failure.
        with open(path, "xb", opener=_private):  # fails if file exists
            pass
        pin = secrets.token_hex(32)
        with closing(sqlite3.connect(path)) as db, db:
            db.executescript("""
            CREATE TABLE identity (pin TEXT NOT NULL, clock INTEGER NOT NULL);
            CREATE TABLE devices (
                key TEXT PRIMARY KEY, seq INTEGER NOT NULL, revoked INTEGER NOT NULL
            );
            CREATE TABLE tasks (
                origin TEXT PRIMARY KEY, digest TEXT NOT NULL, key TEXT NOT NULL,
                fence INTEGER NOT NULL, until INTEGER NOT NULL, state TEXT NOT NULL
            );
            """)
            db.execute("INSERT INTO identity VALUES (?, 0)", (pin,))
        return cls(path, pin, clock=clock)

    def __init__(self, path, pin, *, clock=time.time):
        require(hexval(pin, 64))
        self._uri = Path(path).resolve().as_uri() + "?mode=rw"
        self.pin = pin
        self._clock = clock

    @contextmanager
    def _transaction(self):
        db = sqlite3.connect(self._uri, uri=True, timeout=2, isolation_level=None)
        try:
            db.execute("PRAGMA synchronous=FULL")
            db.execute("BEGIN IMMEDIATE")
            now = int(self._clock())
            require(0 <= now < 2**62)
            identity = db.execute("SELECT pin, clock FROM identity").fetchall()
            require(len(identity) == 1 and identity[0][0] == self.pin and now >= identity[0][1])
            db.execute("UPDATE identity SET clock=?", (now,))
            # A denied transition must not forget an observed later clock.
            db.execute("SAVEPOINT transition")
            try:
                yield db, now
            except Refused:
                db.execute("ROLLBACK TO transition")
                db.commit()
                raise
            db.commit()
        except BaseException:
            db.rollback()
            raise
        finally:
            db.close()

    def enroll(self, key):
        """Trusted operator only, never accepts a client request."""
        require(hexval(key, 64))
        with self._transaction() as (db, _):
            require(db.execute("SELECT 1 FROM devices WHERE key=?", (key,)).fetchone() is None)
            db.execute("INSERT INTO devices VALUES (?, 0, 0)", (key,))

    def revoke(self, key):
        """Tombstone the key. Started tasks remain unavailable for transfer."""
        require(hexval(key, 64))
        with self._transaction() as (db, _):
            require(db.execute("UPDATE devices SET revoked=1 WHERE key=?", (key,)).rowcount == 1)

    def request(self, *, device, seq, issued, op, origin, digest, fence, proof):
        require(hexval(device, 64) and hexval(origin, 64) and hexval(digest, 64))
        require(type(seq) is int and 0 < seq < 2**63 and
                type(fence) is int and 0 <= fence < 2**63 and
                type(issued) is int and 0 <= issued < 2**62)
        require(op in ("claim", "start", "finish", "status", "recover") and hexval(proof, 128))
        require((op in ("claim", "status", "recover")) == (fence == 0))
        try:
            Ed25519PublicKey.from_public_bytes(bytes.fromhex(device)).verify(
                bytes.fromhex(proof), message(self.pin, device, seq, issued, op, origin, digest, fence))
        except InvalidSignature:
            raise Refused("coordination request refused") from None

        with self._transaction() as (db, now):
            require(now - 30 <= issued <= now + 5)
            membership = db.execute("SELECT seq, revoked FROM devices WHERE key=?", (device,)).fetchone()
            require(membership is not None and not membership[1] and seq > membership[0])
            row = db.execute(
                "SELECT digest,key,fence,until,state FROM tasks WHERE origin=?", (origin,)).fetchone()
            require(row is None or row[0] == digest)
            if op == "claim" and row is None:
                db.execute("INSERT INTO tasks VALUES (?, ?, ?, 1, ?, 'leased')",
                           (origin, digest, device, now + 30))
                result = ("granted", 1)
            elif op == "claim" and row[4] == "leased" and (
                row[3] <= now or db.execute("SELECT revoked FROM devices WHERE key=?",
                                            (row[1],)).fetchone() == (1,)
            ):
                next_fence = row[2] + 1
                require(next_fence < 2**63)
                db.execute("UPDATE tasks SET key=?,fence=?,until=? WHERE origin=?",
                           (device, next_fence, now + 30, origin))
                result = ("granted", next_fence)
            elif op == "recover" and row is not None and row[4] == "leased" and row[1] == device and now < row[3]:
                result = ("granted", row[2])
            elif op in ("claim", "status", "recover"):
                result = ("missing" if row is None else row[4], None)
            else:
                require(row is not None and row[1] == device and row[2] == fence)
                if op == "start":
                    require(row[4] == "leased" and now < row[3])
                    state = "unresolved"
                else:
                    require(row[4] == "unresolved")
                    state = "finished"
                db.execute("UPDATE tasks SET state=? WHERE origin=?", (state, origin))
                result = (state, None)
            # Burn authenticated sequence numbers in the same transaction.
            db.execute("UPDATE devices SET seq=? WHERE key=?", (seq, device))
        return result


def _private(path, flags):
    import os
    return os.open(path, flags, 0o600)
