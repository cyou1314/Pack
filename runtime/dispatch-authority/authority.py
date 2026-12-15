"""Single-host transaction core for a future Pack-owned gateway (Python 3.12).

Server library only. No listener, Provider client, portable credential, automatic
send or entitlement. All callers are trusted host code: authenticate a device
before passing its Session; restrict enroll/approve/cancel/reconcile to verified
administrative events. Never accept a device's version of those events or time.

Use one local, private, persistent directory per account/vault/workspace. Pin
the returned authority UUID outside workspace history. Never share, roll back
or fork this DB with Drive: two copies are NOT an authority. Missing, corrupt,
busy or ambiguous storage is a hard stop. Recovery from authority loss needs
independent reconciliation, not reprovisioning from an older backup.
"""
from contextlib import closing, contextmanager
from dataclasses import dataclass
import os
from pathlib import Path
import re
import sqlite3
import stat
import time
from uuid import UUID, uuid4


MAX = (1 << 63) - 1


class Denied(Exception):
    """Fixed diagnostics only; never echo order contents or identifiers."""


def require(condition, reason="invalid"):
    if not condition:
        raise Denied(reason)


def amount(value):
    return type(value) is int and 0 <= value <= MAX


def digest(value):
    return type(value) is str and re.fullmatch("[0-9a-f]{64}", value) is not None


@dataclass(frozen=True)
class Order:
    scope: str       # SHA-256 of canonical account subject + vault + workspace
    origin: UUID     # original operation/step ID, not the restore/version ID
    binding: str     # digest of provider, account, payload, model and tariff
    currency: str
    micros: int

    def __post_init__(self):
        require(digest(self.scope) and digest(self.binding) and type(self.origin) is UUID)
        require(self.currency in ("USD", "CNY") and amount(self.micros) and self.micros > 0)


@dataclass(frozen=True)
class Session:
    authority: UUID
    device: UUID
    epoch: int


@dataclass(frozen=True)
class Lease:
    session: Session
    origin: UUID
    fence: int


def private_path(path, *, directory=False):
    info = path.lstat()
    require(info.st_uid == os.geteuid() and info.st_mode & 0o077 == 0, "storage")
    require(stat.S_ISDIR(info.st_mode) if directory else
            stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "storage")


@dataclass(frozen=True)
class Ledger:
    path: Path
    scope: str
    pin: UUID

    @classmethod
    def provision(cls, directory, scope, *, usd, cny):
        """One-time explicit initialization. Never open or replace an old file."""
        require(amount(usd) and amount(cny) and digest(scope))
        folder = Path(directory).absolute()
        private_path(folder, directory=True)
        ledger = cls(folder / "authority.sqlite", scope, uuid4())
        os.close(os.open(ledger.path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600))
        with closing(ledger._connect()) as db:
            db.executescript("""
                BEGIN IMMEDIATE;
                CREATE TABLE authority(pin TEXT PRIMARY KEY, scope TEXT NOT NULL, clock INTEGER NOT NULL);
                CREATE TABLE wallet(currency TEXT PRIMARY KEY, cap INTEGER NOT NULL CHECK(cap>=0));
                CREATE TABLE devices(id TEXT PRIMARY KEY, epoch INTEGER NOT NULL, active INTEGER NOT NULL);
                CREATE TABLE operations(
                    origin TEXT PRIMARY KEY, binding TEXT NOT NULL, currency TEXT NOT NULL REFERENCES wallet,
                    micros INTEGER NOT NULL CHECK(micros>0), deadline INTEGER NOT NULL,
                    state TEXT NOT NULL CHECK(state IN ('ready','held','unknown','settled','cancelled')),
                    owner TEXT REFERENCES devices, epoch INTEGER, fence INTEGER NOT NULL DEFAULT 0,
                    until INTEGER, receipt TEXT UNIQUE, actual INTEGER CHECK(actual>=0),
                    CHECK((state='settled')=(actual IS NOT NULL AND receipt IS NOT NULL))
                );
                CREATE INDEX exposure ON operations(currency,state);
            """)
            db.execute("INSERT INTO authority VALUES(?,?,0)", (str(ledger.pin), scope))
            db.executemany("INSERT INTO wallet VALUES(?,?)", [("USD", usd), ("CNY", cny)])
            db.commit()
        return ledger

    def _connect(self):
        private_path(self.path.parent, directory=True)
        private_path(self.path)
        db = sqlite3.connect(self.path.as_uri() + "?mode=rw", uri=True, isolation_level=None, timeout=5)
        try:
            db.row_factory = sqlite3.Row
            db.execute("PRAGMA trusted_schema=OFF")
            db.execute("PRAGMA foreign_keys=ON")
            db.execute("PRAGMA synchronous=EXTRA")
            require(db.execute("PRAGMA journal_mode").fetchone()[0] == "delete", "storage")
            require(db.execute("PRAGMA synchronous").fetchone()[0] == 3, "storage")
            return db
        except BaseException:
            db.close()
            raise

    @contextmanager
    def _transaction(self, *, write=True):
        with closing(self._connect()) as db:
            db.execute("BEGIN IMMEDIATE" if write else "BEGIN")
            meta = db.execute("SELECT * FROM authority").fetchall()
            require(len(meta) == 1 and meta[0]["pin"] == str(self.pin)
                    and meta[0]["scope"] == self.scope, "wrong_authority")
            now = time.time_ns() // 1_000_000_000
            if write:
                require(meta[0]["clock"] <= now <= MAX - 86400, "clock_regressed")
                db.execute("UPDATE authority SET clock=?", (now,))
                db.execute("SAVEPOINT transition")
            try:
                yield db, now
            except Denied:
                if write:
                    # A rejected expired claim must not come back to life
                    # if the host clock subsequently jumps backwards.
                    db.execute("ROLLBACK TO transition")
                    db.commit()
                raise
            db.commit()  # On I/O failure no caller may proceed to egress.

    def enroll(self, device):
        require(type(device) is UUID)
        with self._transaction() as (db, _):
            row = db.execute("SELECT epoch FROM devices WHERE id=?", (str(device),)).fetchone()
            epoch = row[0] + 1 if row else 1
            require(amount(epoch))
            db.execute("""INSERT INTO devices VALUES(?,?,1) ON CONFLICT(id)
                          DO UPDATE SET epoch=excluded.epoch, active=1""", (str(device), epoch))
            return Session(self.pin, device, epoch)

    def _active(self, db, session):
        require(session.authority == self.pin and type(session.device) is UUID and amount(session.epoch)
                and db.execute("SELECT 1 FROM devices WHERE id=? AND epoch=? AND active=1",
                               (str(session.device), session.epoch)).fetchone(), "revoked")

    def revoke(self, session):
        with self._transaction() as (db, _):
            self._active(db, session)
            db.execute("UPDATE devices SET active=0 WHERE id=?", (str(session.device),))

    def approve(self, order, *, seconds):
        require(order.scope == self.scope and amount(seconds) and 1 <= seconds <= 86400)
        with self._transaction() as (db, now):
            # No upsert: even reconciled zero and cancelled retain their tombstone.
            result = db.execute("""INSERT INTO operations(origin,binding,currency,micros,deadline,state)
                    VALUES(?,?,?,?,?,'ready') ON CONFLICT(origin) DO NOTHING""",
                    (str(order.origin), order.binding, order.currency, order.micros, now + seconds))
            require(result.rowcount == 1, "already_registered")

    def _lookup(self, db, order):
        row = db.execute("SELECT * FROM operations WHERE origin=?", (str(order.origin),)).fetchone()
        require(order.scope == self.scope and row and row["binding"] == order.binding
                and row["currency"] == order.currency and row["micros"] == order.micros, "not_approved")
        return row

    @staticmethod
    def _balance(db, currency):
        wallet = db.execute("SELECT cap FROM wallet WHERE currency=?", (currency,)).fetchone()
        require(wallet and amount(wallet[0]), "storage")
        # Python integers avoid overflow even if a verified overrun exceeds the cap.
        left = wallet[0]
        for state, hold, actual in db.execute("""SELECT state,micros,actual FROM operations
                WHERE currency=? AND state IN ('held','unknown','settled')""", (currency,)):
            debit = actual if state == "settled" else hold
            require(amount(debit), "storage")
            left -= debit
        return left

    def status(self, order):
        with self._transaction(write=False) as (db, _):
            row = self._lookup(db, order)
            return dict(state=row["state"], currency=order.currency, actual=row["actual"],
                        held=order.micros if row["state"] in ("unknown", "held") else 0,
                        available=max(0, self._balance(db, order.currency)))

    def claim(self, order, session):
        with self._transaction() as (db, now):
            self._active(db, session)
            row = self._lookup(db, order)
            require(now < row["deadline"] and row["fence"] < MAX, "expired")
            if row["state"] == "ready":
                require(self._balance(db, order.currency) >= order.micros, "budget")
            else:
                require(row["state"] == "held" and now >= row["until"], "not_transferable")
                require(self._balance(db, order.currency) >= 0, "budget")
            fence = row["fence"] + 1
            db.execute("""UPDATE operations SET state='held',owner=?,epoch=?,fence=?,until=?
                          WHERE origin=?""", (str(session.device), session.epoch, fence,
                                              min(now + 30, row["deadline"]), str(order.origin)))
            return Lease(session, order.origin, fence)

    def consume(self, order, session, lease):
        """Gateway-only irreversible boundary, not a remote dispatch token.

        Commit unknown BEFORE the trusted host's hypothetical one attempt.
        A crash before any actual send also stays unknown. Never retry on
        timeout, revocation, restart or an ambiguous commit.
        """
        with self._transaction() as (db, now):
            self._active(db, session)
            row = self._lookup(db, order)
            require(lease.origin == order.origin and session == lease.session and amount(lease.fence)
                    and row["state"] == "held" and row["owner"] == str(session.device)
                    and row["epoch"] == session.epoch and row["fence"] == lease.fence
                    and now < row["until"] <= row["deadline"], "fenced")
            require(self._balance(db, order.currency) >= 0, "budget")
            db.execute("UPDATE operations SET state='unknown' WHERE origin=?", (str(order.origin),))

    def cancel(self, order):
        with self._transaction() as (db, _):
            require(self._lookup(db, order)["state"] in ("ready", "held"), "already_consumed")
            db.execute("UPDATE operations SET state='cancelled' WHERE origin=?", (str(order.origin),))

    def reconcile(self, order, *, receipt, actual):
        """Only verified host evidence can resolve unknown, never a local timeout."""
        require(digest(receipt) and amount(actual))
        with self._transaction() as (db, _):
            row = self._lookup(db, order)
            if row["state"] == "settled" and (row["receipt"], row["actual"]) == (receipt, actual):
                return
            require(row["state"] == "unknown", "not_unknown")
            require(not db.execute("SELECT 1 FROM operations WHERE receipt=?", (receipt,)).fetchone(),
                    "receipt_reused")
            db.execute("UPDATE operations SET state='settled',receipt=?,actual=? WHERE origin=?",
                       (receipt, actual, str(order.origin)))
