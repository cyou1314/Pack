"""Loopback-only HTTPS rehearsal, never imported by the Pack App or live Hub."""
import base64
import hashlib
import hmac
import http.client
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import re
import secrets
import sqlite3
import ssl
import sys
from threading import Lock
import time

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

from coordination import Refused, hexval, message, require

_PATH = "/fixture/coordination/v1"
_LIMIT = 4096
_READINESS = "/fixture/readiness/v1"
_NONCE = re.compile(r"[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}")
_FIELDS = {"device", "seq", "issued", "op", "origin", "digest", "fence", "proof"}


def _json_read(data):
    def unique(items):
        obj = dict(items)
        require(len(obj) == len(items))
        return obj
    payload = json.loads(data, object_pairs_hook=unique)
    require(type(payload) is dict)
    return payload


def pairing_message(ledger, certificate, device, challenge):
    return b"PackOfflinePairing/v1:" + ":".join((ledger, certificate, device, challenge)).encode("ascii")


class PairingDesk:
    """In-process operator only. One pending approval; restart discards it."""

    def __init__(self, coord, certificate_pin, clock=time.monotonic):
        require(hexval(certificate_pin, 64))
        self.coord, self.cert, self.clock = coord, certificate_pin, clock
        self._lock = Lock()
        self._pending = None

    def operator_approve(self, device):
        require(hexval(device, 64))
        with self._lock:
            proof_id = secrets.token_hex(32)
            self._pending = (device, proof_id, self.clock())
            return proof_id

    def complete(self, device, challenge, proof):
        require(hexval(device, 64) and hexval(challenge, 64) and hexval(proof, 128))
        with self._lock:
            current = self._pending
            require(current is not None and current[:2] == (device, challenge)
                    and 0 <= self.clock() - current[2] <= 60)
            self._pending = None
            try:
                Ed25519PublicKey.from_public_bytes(bytes.fromhex(device)).verify(
                    bytes.fromhex(proof), pairing_message(self.coord.pin, self.cert, device, challenge))
            except InvalidSignature:
                raise Refused("pairing refused") from None
            self.coord.enroll(device)


def readiness_message(nonce, ledger, certificate, device, workspace):
    # The signed message carries its own version, so a proof issued without
    # the device and workspace identities can never verify against a v2
    # verifier. The request path stays at /fixture/readiness/v1.
    return f"PackFixtureReadiness/v2|{nonce}|{ledger}|{certificate}|{device}|{workspace}".encode("ascii")


class FixtureReadiness:
    """Inert signing fixture; deliberately holds no ledger handle or device key."""

    def __init__(self, ledger, certificate, signing_key, device, workspace):
        require(hexval(ledger, 64) and hexval(certificate, 64)
                and hexval(device, 64) and hexval(workspace, 64))
        self.ledger, self.certificate, self.signing_key = ledger, certificate, signing_key
        self.device, self.workspace = device, workspace

    def respond(self, data):
        require(set(data) == {"nonce"} and isinstance(data["nonce"], str)
                and _NONCE.fullmatch(data["nonce"]) is not None)
        signature = self.signing_key.sign(readiness_message(
            data["nonce"], self.ledger, self.certificate, self.device, self.workspace))
        return {"signature": base64.b64encode(signature).decode("ascii")}


class LoopbackHub(HTTPServer):
    def __init__(self, coord, context, *, readiness=None):
        self.coord, self.readiness = coord, readiness
        self.drop_reply = None  # injected by the rehearsal only, not a request field
        self.tls = context
        self.tls.minimum_version = ssl.TLSVersion.TLSv1_2
        super().__init__(("127.0.0.1", 0), _Handler)

    def handle_error(self, request, client_address):
        # An intentional pin rejection can close TLS before HTTP starts.
        if isinstance(sys.exc_info()[1], (BrokenPipeError, ConnectionResetError)):
            return
        super().handle_error(request, client_address)

    def get_request(self):
        plain, addr = super().get_request()
        try:
            plain.settimeout(2)
            return self.tls.wrap_socket(plain, server_side=True), addr
        except OSError:
            plain.close()
            raise


class _Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass  # Do not log signed bodies or device data.

    def do_POST(self):
        readiness = self.path == _READINESS and self.server.readiness is not None
        if self.path != _PATH and not readiness:
            self._reply(404, {})
            return
        try:
            lengths = self.headers.get_all("Content-Length") or []
            require(len(lengths) == 1 and lengths[0].isascii() and lengths[0].isdigit()
                    and len(lengths[0]) <= 4 and not self.headers.get_all("Transfer-Encoding")
                    and self.headers.get_content_type() == "application/json")
            size = int(lengths[0])
            require(0 < size <= _LIMIT)
            data = self.rfile.read(size)
            require(len(data) == size)
            packet = _json_read(data)
            if readiness:
                self._reply(200, self.server.readiness.respond(packet))
                return
            require(set(packet) == _FIELDS)
            state, fence = self.server.coord.request(**packet)
        except (ValueError, TypeError, RecursionError):
            self._reply(403, {})
            return
        except (sqlite3.Error, TimeoutError):
            self._reply(503, {})
            return
        if self.server.drop_reply == packet["op"]:
            self.server.drop_reply = None
            return
        self._reply(200, {"state": state, "fence": fence})

    def _reply(self, status, data):
        payload = json.dumps(data, separators=(",", ":")).encode("ascii")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


class LoopbackClient:
    """Port and both pins come from the fixture operator, not the response."""

    def __init__(self, *, port, ca_file, certificate_pin, ledger_pin, key, reserve_sequence, clock=time.time):
        require(type(port) is int and 1 <= port <= 65535)
        require(hexval(certificate_pin, 64) and hexval(ledger_pin, 64))
        self.port, self.cert, self.ledger = port, certificate_pin, ledger_pin
        self.key, self.reserve_sequence, self.clock = key, reserve_sequence, clock
        self.device = key.public_key().public_bytes_raw().hex()
        self.tls = ssl.create_default_context(cafile=ca_file)
        self.tls.minimum_version = ssl.TLSVersion.TLSv1_2
        self._lock = Lock()

    def request(self, op, origin, digest, fence=0):
        # One attempt per call. A lost response must be handled by an explicit
        # status or lease recovery, not by transparently resending a mutation.
        with self._lock:
            connection = http.client.HTTPSConnection("127.0.0.1", self.port, context=self.tls, timeout=4)
            try:
                connection.connect()
                peer = hashlib.sha256(connection.sock.getpeercert(binary_form=True)).hexdigest()
                require(hmac.compare_digest(peer, self.cert))
                seq, issued = self.reserve_sequence(), int(self.clock())
                proof = self.key.sign(message(self.ledger, self.device, seq, issued, op, origin, digest, fence))
                payload = dict(op=op, origin=origin, digest=digest, fence=fence, seq=seq,
                               issued=issued, proof=proof.hex(), device=self.device)
                connection.request("POST", _PATH, json.dumps(payload), {"Content-Type": "application/json"})
                response = connection.getresponse()
                require(response.status == 200)
                raw = response.read(_LIMIT + 1)
                require(len(raw) <= _LIMIT)
                data = _json_read(raw)
                require(set(data) == {"state", "fence"} and data["state"] in
                        ("missing", "leased", "granted", "unresolved", "finished"))
                token = data["fence"]
                require((type(token) is int and 0 < token < 2**63) if data["state"] == "granted" else token is None)
                return data["state"], token
            finally:
                connection.close()
