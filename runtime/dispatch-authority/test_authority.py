"""Offline independent-process tests. The only wire is a temporary witness file."""
from dataclasses import replace
import multiprocessing
import os
from pathlib import Path
import sqlite3
import tempfile
import unittest
from unittest.mock import patch
from uuid import uuid4

from authority import Denied, Ledger, Lease, Order


def worker(barrier, tick, db, order, session, lease, fault):
    """Spawn, never fork a connection. Return 10 only for a policy denial."""
    with patch("authority.time") as clock:
        clock.time_ns.return_value = tick * 1_000_000_000
        if fault == "before_commit":
            connect = sqlite3.connect

            def traced(*args, **kwargs):
                con = connect(*args, **kwargs)
                updated = False

                def trace(statement):
                    nonlocal updated
                    if statement.startswith("UPDATE operations SET state='unknown'"):
                        updated = True
                    if updated and statement.strip().upper().startswith("COMMIT"):
                        os._exit(41)

                con.set_trace_callback(trace)
                return con

            sqlite3.connect = traced
        barrier.wait(timeout=10)
        try:
            if lease is None:
                acquired = db.claim(order, session)
                (db.path.parent / str(session.device)).write_text(str(acquired.fence))
                return
            db.consume(order, session, lease)
        except Denied:
            raise SystemExit(10)
        if fault == "after_commit":
            os._exit(42)
        with (db.path.parent / "attempts").open("ab") as out:
            out.write(order.origin.bytes)
            out.flush()
            os.fsync(out.fileno())
        if fault == "lost_ack":
            os._exit(43)


class DispatchLedgerTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.folder = Path(temporary.name)
        self.attempts = self.folder / "attempts"
        self.attempts.touch()
        clock = patch("authority.time")
        self.clock = clock.start()
        self.addCleanup(clock.stop)
        self.at(1000)
        self.db = Ledger.provision(self.folder, "a" * 64, usd=10, cny=10)
        self.a = self.db.enroll(uuid4())
        self.b = self.db.enroll(uuid4())

    def at(self, tick):
        self.tick = tick
        self.clock.time_ns.return_value = tick * 1_000_000_000

    def approved(self, currency="USD", micros=10):
        order = Order(self.db.scope, uuid4(), "b" * 64, currency, micros)
        self.db.approve(order, seconds=600)
        return order

    def race(self, *operations):
        ctx = multiprocessing.get_context("spawn")
        barrier = ctx.Barrier(len(operations))
        children = [ctx.Process(target=worker, args=(barrier, self.tick, self.db, *op))
                    for op in operations]
        try:
            for child in children:
                child.start()
            for child in children:
                child.join(15)
                self.assertIsNotNone(child.exitcode)
            return [child.exitcode for child in children]
        finally:
            for child in children:
                if child.is_alive():
                    child.terminate()
                    child.join(3)

    def test_unique_origin_and_single_consumption(self):
        order = self.approved()
        sessions = [self.a, self.b]
        result = self.race(*[(order, s, None, None) for s in sessions])
        self.assertCountEqual(result, [0, 10])
        winner = sessions[result.index(0)]
        fence = int((self.folder / str(winner.device)).read_text())
        lease = Lease(winner, order.origin, fence)
        same = (order, winner, lease, None)
        self.assertCountEqual(self.race(same, same), [0, 10])
        self.assertEqual(self.attempts.read_bytes(), order.origin.bytes)
        self.assertEqual(self.db.status(order), dict(state="unknown", currency="USD",
                                                   held=10, actual=None, available=0))
        with self.assertRaises(Denied):
            self.db.approve(order, seconds=600)

    def test_last_budget_race_and_independent_currency(self):
        orders = [self.approved(), self.approved()]
        result = self.race((orders[0], self.a, None, None), (orders[1], self.b, None, None))
        self.assertCountEqual(result, [0, 10])
        self.assertEqual(self.db.status(orders[result.index(10)])["state"], "ready")
        yuan = self.approved("CNY")
        self.db.claim(yuan, self.b)
        self.db.cancel(orders[result.index(0)])
        self.db.claim(orders[result.index(10)], self.a)
        self.assertEqual(self.db.status(yuan)["available"], 0)
        with self.assertRaises(Denied):
            self.db.claim(orders[result.index(0)], self.a)

    def test_crash_boundaries_reopen_and_rollback(self):
        expected = b""
        recover = []
        for mode, code in [("before_commit", 41), ("after_commit", 42), ("lost_ack", 43)]:
            order = self.approved(micros=3)
            lease = self.db.claim(order, self.a)
            self.assertEqual(self.race((order, self.a, lease, mode)), [code])
            db = Ledger(self.db.path, self.db.scope, self.db.pin)
            self.assertEqual(db.status(order)["state"], "held" if code == 41 else "unknown")
            recover.append((order, lease))
            if code == 43:
                expected += order.origin.bytes
            self.assertEqual(self.attempts.read_bytes(), expected)
        self.at(1030)
        first, stale = recover[0]
        replacement = db.claim(first, self.b)
        self.assertGreater(replacement.fence, stale.fence)
        self.assertEqual(self.race((first, self.a, stale, None),
                                   (first, self.b, replacement, None)), [10, 0])
        self.assertEqual(self.attempts.read_bytes(), expected + first.origin.bytes)
        db.revoke(self.a)
        self.at(1100)
        for order, _ in recover:
            replay = replace(order)  # pre-dispatch content from older history
            with self.assertRaises(Denied):
                db.claim(replay, self.b)
            with self.assertRaises(Denied):
                db.cancel(replay)
            self.assertEqual(db.status(order)["available"], 1)

    def test_expiry_epoch_scope_and_missing_authority(self):
        order = self.approved()
        first = self.db.claim(order, self.a)
        self.db.revoke(self.a)
        signed_in = self.db.enroll(self.a.device)
        with self.assertRaises(Denied):
            self.db.consume(order, self.a, first)
        with self.assertRaises(Denied):
            self.db.consume(order, signed_in, replace(first, session=signed_in))
        self.at(1030)
        next_lease = self.db.claim(order, signed_in)
        with self.assertRaises(Denied):
            self.db.consume(order, signed_in, replace(first, session=signed_in))
        for bad in [replace(order, binding="c" * 64), replace(order, scope="d" * 64),
                    replace(order, currency="CNY"), replace(order, micros=1)]:
            with self.assertRaises(Denied):
                self.db.consume(bad, signed_in, next_lease)
        with self.assertRaises(Denied):
            replace(self.db, pin=uuid4()).consume(order, signed_in, next_lease)
        self.at(1060)
        with self.assertRaisesRegex(Denied, "fenced"):
            self.db.consume(order, signed_in, next_lease)
        self.at(1050)
        with self.assertRaisesRegex(Denied, "clock_regressed"):
            self.db.consume(order, signed_in, next_lease)
        self.db.path.rename(self.folder / "unavailable")
        with self.assertRaises(FileNotFoundError):
            self.db.consume(order, signed_in, next_lease)
        self.assertFalse(self.db.path.exists())

    def test_verified_reconciliation_receipt_and_overrun(self):
        first, second, yuan = self.approved(micros=5), self.approved(micros=5), self.approved("CNY")
        self.db.consume(first, self.a, self.db.claim(first, self.a))
        waiting = self.db.claim(second, self.b)
        self.db.consume(yuan, self.b, self.db.claim(yuan, self.b))
        receipt = "e" * 64
        for _ in range(2):
            self.db.reconcile(first, receipt=receipt, actual=8)
        with self.assertRaisesRegex(Denied, "budget"):
            self.db.consume(second, self.b, waiting)
        with self.assertRaises(Denied):
            self.db.reconcile(first, receipt=receipt, actual=0)
        self.db.cancel(second)
        self.assertEqual(self.db.status(first)["available"], 2)
        with self.assertRaisesRegex(Denied, "receipt_reused"):
            self.db.reconcile(yuan, receipt=receipt, actual=0)
        with self.assertRaises(Denied):
            self.db.reconcile(yuan, receipt="f" * 64, actual=False)
        self.db.reconcile(yuan, receipt="f" * 64, actual=0)
        self.assertEqual(self.db.status(yuan)["available"], 10)
        with self.assertRaises(Denied):
            self.db.claim(yuan, self.a)


if __name__ == "__main__":
    outcome = unittest.main(exit=False, verbosity=2).result
    if outcome.testsRun != 5 or outcome.skipped or not outcome.wasSuccessful():
        raise SystemExit(1)
    print("PASS SQLite dispatch authority: 5/5; independent writers, crash, epoch, escrow; no network")
