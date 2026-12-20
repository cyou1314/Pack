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

    def request(key, action, clock, ticket=""):
        nonce = uuid.uuid4().hex
        packet = json.dumps(dict(action=action, workspace=workspace, nonce=nonce,
                                 target="", ticket=ticket, key=public(key).hex()))
        proof = key.sign(b"PackTrialPresenceRequest/v1|" + packet.encode()).hex()
        challenge = root / (".pack-presence-" + nonce)
        digest = hashlib.sha256(packet.encode()).hexdigest()
        if action == "register":
            challenge.touch(mode=0o600, exist_ok=False)
            challenge.write_text(digest)
        with patch.object(presence, "time", SimpleNamespace(monotonic=lambda: clock[0], time=lambda: clock[1])):
            result = directory.apply(packet, proof)
        payload = base64.b64decode(result["payload"])
        directory.key.public_key().verify(bytes.fromhex(result["signature"]),
                                          b"PackTrialPresenceReceipt/v1|" + payload)
        if action == "register":
            assert challenge.read_bytes() == digest.encode() + public(directory.key)
            challenge.unlink()
        return json.loads(payload)

    id = hashlib.sha256(public(peer)).hexdigest()
    register = request(peer, "register", (10, 1000))
    assert register["devices"] == [{"id": id, "age": -1}]
    beat = request(peer, "beat", (11, 1001), register["next"])
    assert beat["devices"] == [{"id": id, "age": 1}]
    expired = request(forward_observer, "register", (12, 1200))
    assert next(row["age"] for row in expired["devices"] if row["id"] == id) == -1
    revived = request(return_observer, "register", (13, 1003))
    assert next(row["age"] for row in revived["devices"] if row["id"] == id) == 2001
    assert directory.rows[id]["seen"] == (11, 1001)
    assert not list(root.iterdir())
    print("BASELINE reproduced: observer A saw expiry; observer B saw old local heartbeat as recent without a new beat")
