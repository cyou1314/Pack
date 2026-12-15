from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import sqlite3
from tempfile import TemporaryDirectory
from threading import Barrier
import unittest

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

from coordination import Coordinator, Refused, message


class Tests(unittest.TestCase):
    def setUp(self):
        td = TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.path = Path(td.name) / "authority.db"
        self.now = 100
        self.clock = lambda: self.now
        self.hub = Coordinator.provision(self.path, clock=self.clock)
        self.pin = self.hub.pin
        self.keys = [Ed25519PrivateKey.generate() for x in range(2)]
        self.devices = [k.public_key().public_bytes_raw().hex() for k in self.keys]
        for device in self.devices:
            self.hub.enroll(device)

    def packet(self, n, seq, op, fence=0, digest="bb"*32, pin=None):
        addr = self.devices[n]
        origin = "aa"*32
        proof = self.keys[n].sign(message(pin or self.pin, addr, seq, self.now, op, origin, digest, fence))
        return dict(device=addr, seq=seq, issued=self.now, op=op, origin=origin,
                    digest=digest, fence=fence, proof=proof.hex())

    def send(self, *args, **kwargs):
        return self.hub.request(**self.packet(*args, **kwargs))

    def reopen(self):
        self.hub = Coordinator(self.path, self.pin, clock=self.clock)

    def test_two_devices_compete_for_single_fence(self):
        gate = Barrier(2)
        def invoke(n):
            client = Coordinator(self.path, self.pin, clock=self.clock)
            gate.wait(timeout=5)
            return client.request(**self.packet(n, 1, "claim"))
        with ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(invoke, range(2)))
        self.assertCountEqual(results, [("granted", 1), ("leased", None)])

    def test_expired_unstarted_lease_fences_prior_worker(self):
        self.assertEqual(self.send(0, 1, "claim"), ("granted", 1))
        self.now += 30
        self.assertEqual(self.send(1, 1, "claim"), ("granted", 2))
        with self.assertRaises(Refused):
            self.send(0, 2, "start", 1)
        self.assertEqual(self.send(1, 2, "start", 2), ("unresolved", None))
        self.assertEqual(self.send(1, 3, "finish", 2), ("finished", None))
        self.assertEqual(self.send(0, 3, "claim"), ("finished", None))

    def test_commit_before_ack_no_transfer_after_reopen(self):
        self.send(0, 1, "claim")
        packet = self.packet(0, 2, "start", 1)
        self.hub.request(**packet)  # discard the response as a disconnected client would
        self.reopen()
        self.now += 900
        self.hub.revoke(self.devices[0])
        self.assertEqual(self.send(1, 1, "claim"), ("unresolved", None))
        with self.assertRaises(Refused):
            self.hub.request(**packet)
        with self.assertRaises(Refused):
            self.send(1, 2, "finish", 1)
        self.assertEqual(self.send(1, 3, "status"), ("unresolved", None))

    def test_revoke_before_start_allows_new_owner_but_not_revoked_owner(self):
        self.send(0, 1, "claim")
        self.hub.revoke(self.devices[0])
        with self.assertRaises(Refused):
            self.send(0, 2, "start", 1)
        self.assertEqual(self.send(1, 1, "claim"), ("granted", 2))
        with self.assertRaises(Refused):
            self.hub.enroll(self.devices[0])

    def test_signature_protects_payload_domain_and_sequence(self):
        packet = self.packet(0, 1, "claim")
        with self.assertRaises(Refused):
            self.hub.request(**(packet | {"digest": "cc"*32}))
        with self.assertRaises(Refused):
            self.hub.request(**self.packet(0, 1, "claim", pin="00"*32))
        self.hub.request(**packet)
        self.reopen()
        with self.assertRaises(Refused):
            self.hub.request(**packet)
        with self.assertRaises(Refused):
            self.send(1, 2, "claim", digest="cc"*32)

    def test_delayed_signed_packet_refused(self):
        packet = self.packet(0, 1, "claim")
        self.now += 31
        with self.assertRaises(Refused):
            self.hub.request(**packet)
        self.assertEqual(self.send(1, 1, "claim"), ("granted", 1))

    def test_missing_wrong_ledger_and_regressing_clock_refused(self):
        self.send(0, 1, "claim")
        self.now -= 1
        with self.assertRaises(Refused):
            self.send(1, 1, "claim")
        self.now += 1
        other = self.pin
        self.hub = Coordinator(self.path, "00"*32, clock=self.clock)
        with self.assertRaises(Refused):
            self.send(1, 1, "claim")
        self.path.unlink()
        self.hub = Coordinator(self.path, other, clock=self.clock)
        with self.assertRaises(sqlite3.OperationalError):
            self.send(1, 1, "claim")
        self.assertFalse(self.path.exists())


if __name__ == "__main__":
    unittest.main()
