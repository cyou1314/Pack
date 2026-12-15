"""Temporary host harness. Administrative setup exists only in this test file."""
from dataclasses import replace
import hashlib
import json
import multiprocessing
from pathlib import Path
import sys
import tempfile
import unittest
from uuid import UUID, uuid4

# The Swift harness runs isolated Python (-I) with no user site or PYTHONPATH.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from authority import Ledger, Session, private_path
from staging import StagingGateway, decode_order


SCOPE = hashlib.sha256(b"fixture-owner\0fixture-vault\0fixture-workspace").hexdigest()


def start_host(root, approved):
    order = decode_order(SCOPE, approved)
    ledger = Ledger.provision(root, SCOPE, usd=order.micros, cny=0)
    devices = [ledger.enroll(uuid4()), ledger.enroll(uuid4())]
    ledger.approve(order, seconds=600)
    # Test-only, separate from clients' ordinary workspace history.
    with (root / "fixture.json").open("x") as out:
        json.dump({"pin": str(ledger.pin), "devices": [str(s.device) for s in devices],
                   "order": approved.decode("ascii")}, out)


def reopen(root):
    private_path(root, directory=True)
    fixture = json.loads((root / "fixture.json").read_bytes())
    db = Ledger(root / "authority.sqlite", SCOPE, UUID(fixture["pin"]))
    sessions = [Session(db.pin, UUID(device), 1) for device in fixture["devices"]]
    return db, sessions, decode_order(SCOPE, fixture["order"].encode("ascii"))


def verify(root):
    db, _, order = reopen(root)
    if ((root / "staging-attempts").read_bytes() != order.origin.bytes
            or db.status(order) != dict(state="unknown", currency="USD",
                                        held=order.micros, actual=None, available=0)):
        raise AssertionError("expected exactly one possible send and one unresolved hold")
    return "unknown-held-once"


def contender(root, index, wire, barrier):
    db, devices, _ = reopen(root)
    gateway = StagingGateway(db, devices[index])
    barrier.wait(timeout=10)
    (root / str(index)).write_text(gateway.attempt(wire))


class StagingTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.intent = dict(origin=str(uuid4()), operation=str(uuid4()), profile=str(uuid4()),
                           fingerprint="b" * 64, micros=13)
        self.wire = json.dumps(self.intent).encode()
        start_host(self.root, self.wire)
        self.db, self.devices, self.order = reopen(self.root)

    def test_competing_hosts_and_no_client_reconciliation(self):
        ctx = multiprocessing.get_context("spawn")
        barrier = ctx.Barrier(2)
        children = [ctx.Process(target=contender, args=(self.root, i, self.wire, barrier)) for i in range(2)]
        try:
            for child in children:
                child.start()
            for child in children:
                child.join(15)
                self.assertEqual(child.exitcode, 0)
        finally:
            for child in children:
                if child.is_alive():
                    child.terminate()
                    child.join(3)
        self.assertCountEqual([(self.root / str(i)).read_text() for i in range(2)], ["possible", "blocked"])
        for session in self.devices:
            client = StagingGateway(self.db, session)
            for extra in ({}, {"action": "cancel"}, {"actual": 0, "receipt": "f" * 64},
                          {"state": "settled"}, {"epoch": 2, "fence": 2}):
                self.assertEqual(client.attempt(json.dumps(self.intent | extra).encode()), "blocked")
        self.assertEqual(verify(self.root), "unknown-held-once")

    def test_no_unreviewed_origin_payload_scope_or_privilege(self):
        device = self.devices[0]
        client = StagingGateway(self.db, device)
        for change in ({"micros": True}, {"micros": 12}, {"origin": str(uuid4())},
                       {"profile": str(uuid4())}, {"operation": str(uuid4())},
                       {"fingerprint": "c" * 64}, {"prompt": "do not accept raw prompts"},
                       {"scope": SCOPE}, {"action": "approve"}):
            self.assertEqual(client.attempt(json.dumps(self.intent | change).encode()), "blocked")
        for malformed in (b"", b"[]", b"x" * 513, self.wire[:-1] + b',"micros":13}'):
            self.assertEqual(client.attempt(malformed), "blocked")
        foreign = StagingGateway(replace(self.db, scope="d" * 64), device)
        self.assertEqual(foreign.attempt(self.wire), "blocked")
        self.db.revoke(device)
        self.assertEqual(client.attempt(self.wire), "blocked")
        self.assertEqual(self.db.status(self.order)["state"], "ready")
        self.assertFalse((self.root / "staging-attempts").exists())

    def test_failed_witness_stays_unknown(self):
        path = self.root / "staging-attempts"
        path.mkdir()  # Simulate an unavailable staging sink after commit.
        self.assertEqual(StagingGateway(self.db, self.devices[0]).attempt(self.wire), "unavailable")
        self.assertEqual(StagingGateway(self.db, self.devices[1]).attempt(self.wire), "blocked")
        self.assertEqual(self.db.status(self.order)["state"], "unknown")
        self.assertEqual(self.db.status(self.order)["held"], 13)


def swift_harness(root, mode):
    # The supervisor selects the slot, never the client envelope. Processes
    # share a UID in this fixture; this is not real device authentication.
    if not root.is_absolute() or not root.name.startswith("PackDispatchHost-"):
        raise ValueError("test host required")
    if mode == "prepare":
        start_host(root, sys.stdin.buffer.read(513))
        return "ready"
    if mode == "inspect":
        return verify(root)
    db, devices, _ = reopen(root)
    session = devices[{"a": 0, "b": 1}[mode]]
    return StagingGateway(db, session).attempt(sys.stdin.buffer.read(513))


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "--swift-fixture":
        print(swift_harness(Path(sys.argv[2]), sys.argv[3]))
    else:
        result = unittest.main(exit=False, verbosity=2).result
        if result.testsRun != 3 or result.skipped or not result.wasSuccessful():
            raise SystemExit(1)
        print("PASS staging gateway: 3/3; two workers, one possible attempt; client cannot settle")
