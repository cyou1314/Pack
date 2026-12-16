"""Process-boundary acceptance for the isolated, no-provider loopback fixture."""
from contextlib import closing, contextmanager
from http.client import RemoteDisconnected
import multiprocessing
import os
import sqlite3
import ssl
import unittest

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

from coordination import Coordinator, Refused
import test_transport as fixture
from test_transport import ORIGIN, DIGEST
from transport import LoopbackClient, LoopbackHub


_SPAWN = multiprocessing.get_context("spawn")
_CRASH_AFTER_COMMIT = 71


@contextmanager
def _worker(target, *args):
    receive, send = _SPAWN.Pipe(duplex=False)
    with receive, send:
        child = _SPAWN.Process(target=target, args=(send, *args))
        child.start()
        send.close()
        try:
            yield child, receive
        finally:
            if child.is_alive():
                child.terminate()
                child.join(3)
            if child.is_alive():
                child.kill()
            child.join(3)
            child.close()


def _race_claim(send, barrier, port, ca, cert, pin, raw_key, counter, now):
    # Only a synthetic device's private key crosses its own process boundary.
    # No implicit shared sequence state or in-process client mutex.
    def reserve():
        with closing(sqlite3.connect(counter)) as db, db:
            db.execute("UPDATE counter SET n=n+1")
            return db.execute("SELECT n FROM counter").fetchone()[0]

    client = LoopbackClient(port=port, ca_file=str(ca), certificate_pin=cert,
                            ledger_pin=pin, key=Ed25519PrivateKey.from_private_bytes(raw_key),
                            reserve_sequence=reserve, clock=lambda: now)
    barrier.wait(timeout=10)
    send.send(client.request("claim", ORIGIN, DIGEST))


def _crash_hub(send, path, pin, ca, now, crash_on):
    class AbruptStop(Coordinator):
        def request(self, **packet):
            result = super().request(**packet)
            # Only exit this dedicated child. The transaction has already
            # committed; the HTTP handler has not yet produced any reply.
            if packet["op"] == crash_on:
                os._exit(_CRASH_AFTER_COMMIT)
            return result

    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(ca, ca.with_name("fixture-private.pem"))
    coord = AbruptStop(path, pin, clock=lambda: now)
    with LoopbackHub(coord, context) as hub:
        send.send(hub.server_port)
        hub.timeout = 10
        hub.handle_request()


class ProcessRecoveryTests(unittest.TestCase):
    def setUp(self):
        self.fx = fixture.TransportTests()
        self.addCleanup(self.fx.doCleanups)
        self.fx.setUp()
        for i in (0, 1):
            self.fx.approve(i)

    def reopen(self, elapsed=0):
        fx = self.fx
        fx.now += elapsed
        fx.coord = Coordinator(fx.db, fx.pin, clock=fx.clock)

    def lost_reply(self, op, fence=0):
        fx = self.fx
        with _worker(_crash_hub, fx.db, fx.pin, fx.ca, fx.now, op) as (server, pipe):
            self.assertTrue(pipe.poll(15), "child Hub failed to bind")
            port = pipe.recv()
            client = LoopbackClient(port=port, ca_file=str(fx.ca), certificate_pin=fx.fingerprint,
                                    ledger_pin=fx.pin, key=fx.keys[0],
                                    reserve_sequence=lambda: fx.reserve(0), clock=fx.clock)
            with self.assertRaises((RemoteDisconnected, ConnectionResetError)):
                client.request(op, ORIGIN, DIGEST, fence)
            server.join(5)
            self.assertEqual(server.exitcode, _CRASH_AFTER_COMMIT)
        self.reopen()

    def test_separate_clients_race_then_expired_fence_cannot_start(self):
        fx = self.fx
        gate = _SPAWN.Barrier(2)
        with fx.listening() as hub:
            def device(i):
                return _worker(_race_claim, gate, hub.server_port, fx.ca, fx.fingerprint,
                               fx.pin, fx.keys[i].private_bytes_raw(), fx.sequence_db[i], fx.now)

            with device(0) as first, device(1) as second:
                answers = []
                for process, pipe in (first, second):
                    self.assertTrue(pipe.poll(15), "device never returned a claim")
                    answers.append(pipe.recv())
                    process.join(5)
                    self.assertEqual(process.exitcode, 0)
        self.assertCountEqual(answers, [("granted", 1), ("leased", None)])
        old = answers.index(("granted", 1))
        new = 1 - old
        self.reopen(29)
        with fx.listening() as hub:
            self.assertEqual(fx.client(hub, old).request("recover", ORIGIN, DIGEST), ("granted", 1))
            self.assertEqual(fx.client(hub, new).request("recover", ORIGIN, DIGEST), ("leased", None))
        # Recovering the original lease must not extend it, even by one second.
        self.reopen(1)
        with fx.listening() as hub:
            successor = fx.client(hub, new)
            self.assertEqual(successor.request("claim", ORIGIN, DIGEST), ("granted", 2))
            with self.assertRaises(Refused):
                fx.client(hub, old).request("start", ORIGIN, DIGEST, 1)
            self.assertEqual(successor.request("start", ORIGIN, DIGEST, 2), ("unresolved", None))

    def test_crash_after_claim_then_start_keeps_unknown_blocked(self):
        fx = self.fx
        self.lost_reply("claim")
        with fx.listening() as hub:
            self.assertEqual(fx.client(hub, 0).request("recover", ORIGIN, DIGEST), ("granted", 1))
        self.lost_reply("start", 1)
        self.reopen(86400)
        with fx.listening() as hub:
            for i in (0, 1):
                client = fx.client(hub, i)
                for op in ("status", "recover", "claim"):
                    self.assertEqual(client.request(op, ORIGIN, DIGEST), ("unresolved", None))
                with self.assertRaises(Refused):
                    client.request("start", ORIGIN, DIGEST, 1)
                with self.assertRaises(Refused):
                    client.request("claim", ORIGIN, "ef" * 32)
        fx.coord.revoke(fx.devices[0])
        self.reopen(1)
        with fx.listening() as hub:
            other = fx.client(hub, 1)
            self.assertEqual(other.request("claim", ORIGIN, DIGEST), ("unresolved", None))
            with self.assertRaises(Refused):
                other.request("finish", ORIGIN, DIGEST, 1)
            self.assertEqual(other.request("claim", "11" * 32, DIGEST), ("granted", 1))

    def test_crash_after_finish_is_terminal_for_both_devices(self):
        fx = self.fx
        with fx.listening() as hub:
            client = fx.client(hub, 0)
            self.assertEqual(client.request("claim", ORIGIN, DIGEST), ("granted", 1))
            self.assertEqual(client.request("start", ORIGIN, DIGEST, 1), ("unresolved", None))
        self.lost_reply("finish", 1)
        self.reopen(3600)
        with fx.listening() as hub:
            for i in (0, 1):
                client = fx.client(hub, i)
                for op in ("status", "recover", "claim"):
                    self.assertEqual(client.request(op, ORIGIN, DIGEST), ("finished", None))
                with self.assertRaises(Refused):
                    client.request("finish", ORIGIN, DIGEST, 1)

    def test_ledger_write_timeout_does_not_commit_or_retry_start(self):
        fx = self.fx
        with fx.listening() as hub:
            client = fx.client(hub, 0)
            self.assertEqual(client.request("claim", ORIGIN, DIGEST), ("granted", 1))
            with closing(sqlite3.connect(fx.db)) as busy:
                busy.execute("BEGIN IMMEDIATE")
                with self.assertRaises(Refused):
                    client.request("start", ORIGIN, DIGEST, 1)
            with closing(sqlite3.connect(fx.sequence_db[0])) as db:
                self.assertEqual(db.execute("SELECT n FROM counter").fetchone(), (2,))
        self.reopen(30)
        with fx.listening() as hub:
            other = fx.client(hub, 1)
            self.assertEqual(other.request("status", ORIGIN, DIGEST), ("leased", None))
            self.assertEqual(other.request("claim", ORIGIN, DIGEST), ("granted", 2))


if __name__ == "__main__":
    unittest.main()
