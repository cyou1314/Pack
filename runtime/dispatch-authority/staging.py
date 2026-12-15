"""Local staging egress for the Pack Debug dispatch seam. No network or signing.

Construct inside the trusted host with an independently pinned Ledger and
enrolled session. The wire has no method selector, device, scope, fence,
approval, receipt, path, endpoint, prompt or credentials. It can only attempt
the exact pre-approved order. A response is NEVER permission for a client to
send anything: this process owns the sole synthetic egress.
"""
from dataclasses import dataclass
import hashlib
import json
import os
import sqlite3
from uuid import UUID

from authority import Ledger, Session, Denied, Order, require, digest, amount


def _unique(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs))
    return obj


def _uuid(value):
    require(type(value) is str and len(value) == 36)
    parsed = UUID(value)
    require(str(parsed) == value.lower())
    return parsed


def decode_order(scope, wire):
    """Strict representation shared with the host's separate approval ceremony."""
    require(type(wire) is bytes and 0 < len(wire) <= 512 and wire.isascii())
    try:
        obj = json.loads(wire, object_pairs_hook=_unique)
        require(type(obj) is dict and set(obj) ==
                {"origin", "operation", "profile", "fingerprint", "micros"})
        require(digest(obj["fingerprint"]) and amount(obj["micros"]) and obj["micros"] > 0)
        origin = _uuid(obj["origin"])
        # The Swift fingerprint pins request, provider, model and approved pricing.
        # Scope and device come only from the host. The profile is synthetic;
        # there is no credential or proof of a live billing identity here.
        material = "\n".join(("pack-local-staging-v1", str(_uuid(obj["operation"])),
                              str(_uuid(obj["profile"])), obj["fingerprint"]))
        binding = hashlib.sha256(material.encode("ascii")).hexdigest()
        return Order(scope, origin, binding, "USD", obj["micros"])
    except ValueError:
        raise Denied("invalid") from None


@dataclass(frozen=True)
class StagingGateway:
    ledger: Ledger
    session: Session

    def attempt(self, wire):
        """Claim and consume under host authority. No lease ever leaves the host."""
        try:
            order = decode_order(self.ledger.scope, wire)
            lease = self.ledger.claim(order, self.session)
            self.ledger.consume(order, self.session, lease)
        except Denied:
            return "blocked"
        except (OSError, sqlite3.Error):
            return "unavailable"
        # This is the entire staging wire: one append of the original 16-byte
        # UUID, never an outbound HTTP call. Unknown was committed first. Even
        # an interrupted append cannot issue a second claim or release escrow.
        path = self.ledger.path.parent / "staging-attempts"
        try:
            flags = os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW
            with os.fdopen(os.open(path, flags, 0o600), "ab") as out:
                out.write(order.origin.bytes)
                out.flush()
                os.fsync(out.fileno())
        except OSError:
            return "unavailable"
        return "possible"
