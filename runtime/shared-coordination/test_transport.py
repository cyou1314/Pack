"""Local synthetic CA, two independent signing keys, no external connections."""
import base64
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager
from datetime import datetime, timedelta, timezone
import hashlib
import json
from http.client import HTTPSConnection, RemoteDisconnected
from ipaddress import ip_address
from pathlib import Path
import secrets
import sqlite3
import ssl
from tempfile import TemporaryDirectory
from threading import Thread
import unittest

from cryptography import x509
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, ed25519
from cryptography.x509.oid import NameOID

from coordination import Coordinator, Refused
from transport import (FixtureReadiness, LoopbackClient, LoopbackHub, PairingDesk,
                       pairing_message, readiness_message)

ORIGIN, DIGEST = "ab"*32, "cd"*32


def test_certificate(directory):
    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "Pack local test")])
    now = datetime.now(timezone.utc)
    cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name)
            .public_key(key.public_key()).serial_number(x509.random_serial_number())
            .not_valid_before(now - timedelta(minutes=5)).not_valid_after(now + timedelta(hours=1))
            .add_extension(x509.SubjectAlternativeName([x509.IPAddress(ip_address("127.0.0.1"))]), False)
            .add_extension(x509.BasicConstraints(ca=True, path_length=0), True)
            .sign(key, hashes.SHA256()))
    pem = directory / "fixture.pem"
    private = directory / "fixture-private.pem"
    pem.write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    private.write_bytes(key.private_bytes(serialization.Encoding.PEM,
                                           serialization.PrivateFormat.PKCS8,
                                           serialization.NoEncryption()))
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(pem, private)
    return ctx, pem, hashlib.sha256(cert.public_bytes(serialization.Encoding.DER)).hexdigest()


class TransportTests(unittest.TestCase):
    def setUp(self):
        td = TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.root = Path(td.name)
        self.context, self.ca, self.fingerprint = test_certificate(self.root)
        self.now = 100
        self.clock = lambda: self.now
        self.db = self.root / "ledger.db"
        self.coord = Coordinator.provision(self.db, clock=self.clock)
        self.pin = self.coord.pin
        self.keys = [ed25519.Ed25519PrivateKey.generate() for _ in range(2)]
        self.devices = [k.public_key().public_bytes_raw().hex() for k in self.keys]
        self.sequence_db = [self.root / f"sequence-{i}.db" for i in range(2)]
        for path in self.sequence_db:
            with closing(sqlite3.connect(path)) as db, db:
                db.execute("CREATE TABLE counter (n INTEGER NOT NULL)")
                db.execute("INSERT INTO counter VALUES (0)")
        self.desk = PairingDesk(self.coord, self.fingerprint, self.clock)

    def reserve(self, i):
        with closing(sqlite3.connect(self.sequence_db[i])) as db, db:
            db.execute("UPDATE counter SET n=n+1")
            return db.execute("SELECT n FROM counter").fetchone()[0]

    def approve(self, i):
        device = self.devices[i]
        challenge = self.desk.operator_approve(device)
        proof = self.keys[i].sign(pairing_message(self.pin, self.fingerprint, device, challenge)).hex()
        self.desk.complete(device, challenge, proof)
        return challenge, proof

    @contextmanager
    def listening(self, *, readiness=None):
        with LoopbackHub(self.coord, self.context, readiness=readiness) as hub:
            worker = Thread(target=hub.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
            worker.start()
            try:
                yield hub
            finally:
                hub.shutdown()
                worker.join(timeout=3)

    def client(self, hub, i, **override):
        config = dict(port=hub.server_port, ca_file=str(self.ca), certificate_pin=self.fingerprint,
                      ledger_pin=self.pin, key=self.keys[i], reserve_sequence=lambda: self.reserve(i),
                      clock=self.clock)
        return LoopbackClient(**(config | override))

    def test_explicit_pairing_requires_device_proof_and_is_single_use(self):
        i = 0
        device = self.devices[i]
        challenge = self.desk.operator_approve(device)
        other_proof = self.keys[1].sign(pairing_message(self.pin, self.fingerprint, device, challenge)).hex()
        with self.assertRaises(Refused):
            self.desk.complete(device, challenge, other_proof)
        with self.listening() as hub:
            with self.assertRaises(Refused):
                self.client(hub, i).request("status", ORIGIN, DIGEST)
            challenge, proof = self.approve(i)
            with self.assertRaises(Refused):
                self.desk.complete(device, challenge, proof)
            self.assertEqual(self.client(hub, i).request("status", ORIGIN, DIGEST), ("missing", None))

    def test_peer_pin_before_signing_and_independent_ledger_pin(self):
        self.approve(0)
        with self.listening() as hub:
            def must_not_sign():
                self.fail("transport sent application data before checking pin")
            with self.assertRaises(Refused):
                self.client(hub, 0, certificate_pin="00"*32, reserve_sequence=must_not_sign).request(
                    "claim", ORIGIN, DIGEST)
            with self.assertRaises(Refused):
                self.client(hub, 0, ledger_pin="11"*32).request("claim", ORIGIN, DIGEST)
            self.assertEqual(self.client(hub, 0).request("status", ORIGIN, DIGEST), ("missing", None))

    def test_lost_claim_and_start_replies_do_not_duplicate_after_reconnect(self):
        self.approve(0)
        self.approve(1)
        with self.listening() as hub:
            hub.drop_reply = "claim"
            with self.assertRaises(RemoteDisconnected):
                self.client(hub, 0).request("claim", ORIGIN, DIGEST)
        self.coord = Coordinator(self.db, self.pin, clock=self.clock)
        with self.listening() as hub:
            self.assertEqual(self.client(hub, 1).request("recover", ORIGIN, DIGEST), ("leased", None))
            self.assertEqual(self.client(hub, 0).request("recover", ORIGIN, DIGEST), ("granted", 1))
            hub.drop_reply = "start"
            with self.assertRaises(RemoteDisconnected):
                self.client(hub, 0).request("start", ORIGIN, DIGEST, 1)
        self.coord = Coordinator(self.db, self.pin, clock=self.clock)
        self.now += 31
        with self.listening() as hub:
            self.assertEqual(self.client(hub, 0).request("status", ORIGIN, DIGEST), ("unresolved", None))
            self.assertEqual(self.client(hub, 1).request("claim", ORIGIN, DIGEST), ("unresolved", None))
            self.coord.revoke(self.devices[0])
        with self.listening() as hub:
            with self.assertRaises(Refused):
                self.client(hub, 0).request("status", ORIGIN, DIGEST)
            self.assertEqual(self.client(hub, 1).request("recover", ORIGIN, DIGEST), ("unresolved", None))

    def test_inert_readiness_proof_never_mutates_the_ledger(self):
        key = ed25519.Ed25519PrivateKey.generate()
        device, workspace = self.devices[0], secrets.token_hex(32)
        readiness = FixtureReadiness(self.pin, self.fingerprint, key, device, workspace)
        nonce = "9FE46436-A63A-40B4-B7BF-747B9201458E"
        before = self.db.read_bytes()

        def post(hub, data):
            with closing(HTTPSConnection("127.0.0.1", hub.server_port, timeout=3,
                         context=ssl.create_default_context(cafile=self.ca))) as conn:
                conn.request("POST", "/fixture/readiness/v1", json.dumps(data),
                             {"Content-Type": "application/json"})
                response = conn.getresponse()
                return response.status, json.loads(response.read())

        with self.listening() as hub:
            self.assertEqual(post(hub, {"nonce": nonce})[0], 404)
        with self.listening(readiness=readiness) as hub:
            code, body = post(hub, {"nonce": nonce})
            self.assertEqual(code, 200)
            key.public_key().verify(base64.b64decode(body["signature"]),
                                    readiness_message(nonce, self.pin, self.fingerprint, device, workspace))
            self.assertEqual(post(hub, {"nonce": nonce, "op": "start"})[0], 403)
        self.assertEqual(self.db.read_bytes(), before)

    def test_readiness_proof_is_bound_to_device_and_workspace(self):
        key = ed25519.Ed25519PrivateKey.generate()
        device, workspace = self.devices[0], secrets.token_hex(32)
        other_device, other_workspace = self.devices[1], secrets.token_hex(32)
        self.assertNotEqual(other_device, device)
        self.assertNotEqual(other_workspace, workspace)
        readiness = FixtureReadiness(self.pin, self.fingerprint, key, device, workspace)
        nonce = "9FE46436-A63A-40B4-B7BF-747B9201458E"
        before = self.db.read_bytes()

        with self.listening(readiness=readiness) as hub:
            with closing(HTTPSConnection("127.0.0.1", hub.server_port, timeout=3,
                         context=ssl.create_default_context(cafile=self.ca))) as conn:
                conn.request("POST", "/fixture/readiness/v1", json.dumps({"nonce": nonce}),
                             {"Content-Type": "application/json"})
                response = conn.getresponse()
                self.assertEqual(response.status, 200)
                body = json.loads(response.read())
                # Neither identity travels in the answer.
                self.assertEqual(set(body), {"signature"})
                signature = base64.b64decode(body["signature"])

        # An identity sent in the request is refused: neither travels on the wire.
        for extra in ({"device": other_device}, {"workspace": other_workspace}):
            with self.listening(readiness=readiness) as hub:
                with closing(HTTPSConnection("127.0.0.1", hub.server_port, timeout=3,
                             context=ssl.create_default_context(cafile=self.ca))) as conn:
                    conn.request("POST", "/fixture/readiness/v1", json.dumps({"nonce": nonce, **extra}),
                                 {"Content-Type": "application/json"})
                    response = conn.getresponse()
                    self.assertEqual(response.status, 403)
                    response.read()

        public = key.public_key()
        public.verify(signature, readiness_message(nonce, self.pin, self.fingerprint, device, workspace))
        # A proof issued for one device or workspace must not verify for another.
        for wrong in ((other_device, workspace), (device, other_workspace), (other_device, other_workspace)):
            with self.assertRaises(InvalidSignature):
                public.verify(signature, readiness_message(nonce, self.pin, self.fingerprint, *wrong))
        # The previous message, which covered neither identity, no longer verifies.
        with self.assertRaises(InvalidSignature):
            public.verify(signature, f"PackFixtureReadiness/v1|{nonce}|{self.pin}|{self.fingerprint}".encode("ascii"))
        self.assertEqual(self.db.read_bytes(), before)

    def test_readiness_wire_vector_matches_swift(self):
        key = ed25519.Ed25519PrivateKey.from_private_bytes(bytes(range(32)))
        signature = key.sign(readiness_message("9FE46436-A63A-40B4-B7BF-747B9201458E",
                                               "31"*32, "92"*32, "5a"*32, "a5"*32))
        self.assertEqual(key.public_key().public_bytes_raw().hex(),
                         "03a107bff3ce10be1d70dd18e74bc09967e4d6309ba50d5f1ddc8664125531b8")
        self.assertEqual(base64.b64encode(signature).decode("ascii"),
                         "tjr6BYS8a8uktyLH7W58tvQC5lqE+9xDYfUAl/yHpQe1fbHOIUPnqVeUuFNtyG40TI9DilrRPaxZdOnM66FyAA==")

    def test_two_connections_share_one_lease(self):
        self.approve(0)
        self.approve(1)
        with self.listening() as hub, ThreadPoolExecutor(max_workers=2) as pool:
            def claim(i):
                return self.client(hub, i).request("claim", ORIGIN, DIGEST)
            self.assertCountEqual(list(pool.map(claim, (0, 1))),
                                  [("granted", 1), ("leased", None)])

    def test_expiry_denial_survives_backward_clock_after_restart(self):
        self.approve(0)
        with self.listening() as hub:
            self.assertEqual(self.client(hub, 0).request("claim", ORIGIN, DIGEST), ("granted", 1))
            self.now += 31
            with self.assertRaises(Refused):
                self.client(hub, 0).request("start", ORIGIN, DIGEST, 1)
        self.now -= 3
        self.coord = Coordinator(self.db, self.pin, clock=self.clock)
        with self.listening() as hub:
            with self.assertRaises(Refused):
                self.client(hub, 0).request("start", ORIGIN, DIGEST, 1)


if __name__ == "__main__":
    unittest.main()
