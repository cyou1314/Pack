"""Witness for display-only local freshness after a wall-clock round trip."""
import base64
import hashlib
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import uuid
from unittest.mock import patch

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
import workspace_presence as presence


with tempfile.TemporaryDirectory(prefix="pack-presence-clock-") as scratch:
    root = Path(scratch)
    workspace = uuid.uuid4().hex
    directory = presence.Directory(root, workspace, ("fixture",))
    peer, forward_observer, return_observer = (Ed25519PrivateKey.generate() for _ in range(3))

    def public(key):
        return key.public_key().public_bytes_raw()

    def request(key, action, clock, ticket="", target="", consent=True):
        nonce = uuid.uuid4().hex
        packet = json.dumps(dict(action=action, workspace=workspace, nonce=nonce,
                                 target=target, ticket=ticket, key=public(key).hex()))
        proof = key.sign(b"PackTrialPresenceRequest/v1|" + packet.encode()).hex()
        challenge = root / (".pack-presence-" + nonce)
        digest = hashlib.sha256(packet.encode()).hexdigest()
        if action == "register" and consent:
            challenge.touch(mode=0o600, exist_ok=False)
            challenge.write_text(digest)
        with patch.object(presence, "time", SimpleNamespace(monotonic=lambda: clock[0], time=lambda: clock[1])):
            result = directory.apply(packet, proof)
        payload = base64.b64decode(result["payload"])
        directory.key.public_key().verify(bytes.fromhex(result["signature"]),
                                          b"PackTrialPresenceReceipt/v1|" + payload)
        if action == "register" and consent:
            assert challenge.read_bytes() == digest.encode() + public(directory.key)
            challenge.unlink()
        return json.loads(payload)

    id = hashlib.sha256(public(peer)).hexdigest()
    def reject(fn):
        try:
            fn()
        except ValueError:
            return
        raise AssertionError("disallowed request was accepted")

    reject(lambda: request(peer, "register", (10, 1000), consent=False))
    register = request(peer, "register", (10, 1000))
    assert register["devices"] == [{"id": id, "age": -1}]
    beat = request(peer, "beat", (11, 1001), register["next"])
    assert beat["devices"] == [{"id": id, "age": 1}]
    expired = request(forward_observer, "register", (12, 1200))
    assert next(row["age"] for row in expired["devices"] if row["id"] == id) == -1
    revived = request(return_observer, "register", (13, 1003))
    assert next(row["age"] for row in revived["devices"] if row["id"] == id) == -1
    assert directory.rows[id]["seen"] is None
    reject(lambda: request(peer, "beat", (13, 1003), register["next"]))
    renewed = request(peer, "beat", (14, 1004), beat["next"])
    assert next(row["age"] for row in renewed["devices"] if row["id"] == id) == 1
    revoked = request(return_observer, "revoke", (15, 1005), revived["next"], target=id)
    assert not any(row["id"] == id for row in revoked["devices"])
    reject(lambda: request(peer, "beat", (16, 1006), renewed["next"]))
    reject(lambda: request(return_observer, "read", (60, 1050), revoked["next"]))
    assert not list(root.iterdir())
    print("PASS local presence: observed stale sample cannot revive; valid new beat renews, consent and ticket/revoke guards held")
