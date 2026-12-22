"""One private test directory and one HTTPS listener per Swift probe."""
import base64
from contextlib import closing
from datetime import datetime, timedelta, timezone
import hashlib
from ipaddress import ip_address
import json
import os
from pathlib import Path
import secrets
import sqlite3
from socketserver import TCPServer
import ssl
import sys
import time

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, ed25519
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

from coordination import Coordinator
from transport import FixtureReadiness, LoopbackHub, _Handler, _READINESS


def publish(name, obj):
    tmp = Path(name + ".tmp")
    tmp.write_text(json.dumps(obj), encoding="utf-8")
    tmp.replace(name)


def b64(data):
    return base64.b64encode(data).decode("ascii")


def certificate(name, issuer, key):
    now = datetime.now(timezone.utc)
    return (x509.CertificateBuilder().subject_name(name).issuer_name(issuer)
            .public_key(key.public_key()).serial_number(x509.random_serial_number())
            .not_valid_before(now - timedelta(minutes=5))
            .not_valid_after(now + timedelta(hours=1)))


def authority():
    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "Pack isolated test CA")])
    cert = (certificate(name, name, key)
            .add_extension(x509.BasicConstraints(ca=True, path_length=0), critical=True)
            .add_extension(x509.KeyUsage(False, False, False, False, False, True, True, None, None), True)
            .add_extension(x509.SubjectKeyIdentifier.from_public_key(key.public_key()), False)
            .sign(key, hashes.SHA256()))
    return key, cert


def tls(mode):
    ca_key, root = authority()
    key = ec.generate_private_key(ec.SECP256R1())
    ip = "127.0.0.2" if mode == "wrongSAN" else "127.0.0.1"
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "Pack isolated HTTPS")])
    leaf = (certificate(name, root.subject, key)
            .add_extension(x509.BasicConstraints(ca=False, path_length=None), True)
            .add_extension(x509.KeyUsage(True, False, False, False, False, False, False, None, None), True)
            .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), False)
            .add_extension(x509.SubjectAlternativeName([x509.IPAddress(ip_address(ip))]), False)
            .add_extension(x509.AuthorityKeyIdentifier.from_issuer_public_key(ca_key.public_key()), False)
            .sign(ca_key, hashes.SHA256()))
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    pem = Path("server.pem")
    pem.write_bytes(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                      serialization.NoEncryption()) + leaf.public_bytes(serialization.Encoding.PEM))
    try:
        context.load_cert_chain(str(pem))
    finally:
        pem.unlink()
    if mode == "wrongCA":
        _, root = authority()
    return context, root.public_bytes(serialization.Encoding.DER), leaf.fingerprint(hashes.SHA256())


class ProbeHandler(_Handler):
    """Exercise the existing parser, signer and HTTP framing. Faults are operator-side only."""

    def parse_request(self):
        if not super().parse_request():
            return False
        self.server.requests += 1
        if (self.command != "POST" or self.path != _READINESS
                or any(self.headers.get_all(h) for h in ("Authorization", "Cookie", "Proxy-Authorization"))):
            self.server.unexpected += 1
            self.send_error(403)
            return False
        return True

    def _reply(self, status, data):
        if status != 200:
            self.server.unexpected += 1
            return super()._reply(status, data)
        self.server.proofs += 1
        mode = self.server.mode
        if mode == "disconnect":
            return  # No HTTP response after authenticating and reading the request.
        if mode == "redirect":
            self.send_response(307)
            self.send_header("Location", "/fixture/forbidden")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if mode == "extra":
            data = dict(data, dispatch=True)
        if mode == "oversize":
            data = dict(data, padding="x" * 513)
        if mode in ("switch", "stall"):
            if mode == "stall":
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", "104")
                self.end_headers()
                self.wfile.write(b"{")
                self.wfile.flush()
            Path("received").touch()
            until = time.monotonic() + 9
            target = Path("stop" if mode == "stall" else "resume")
            while not target.exists() and time.monotonic() < until:
                time.sleep(0.01)
            if not target.exists():
                self.server.unexpected += 1
                return
            if mode == "stall":
                return
        super()._reply(status, data)
        self.server.sent += 1


class WitnessHub(LoopbackHub):
    attempts = requests = proofs = unexpected = sent = 0

    def server_bind(self):
        # HTTPServer.server_bind calls getfqdn even for the fixed numeric
        # loopback host. Fixture readiness must not depend on reverse DNS.
        TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]
        if self.server_name != "127.0.0.1":
            raise RuntimeError("loopback fixture bound to unexpected address")

    def get_request(self):
        self.attempts += 1
        try:
            result = super().get_request()
        except OSError as error:
            print("Readiness fixture: handshake rejected", error.errno, file=sys.stderr, flush=True)
            raise
        print("Readiness fixture: handshake complete", file=sys.stderr, flush=True)
        return result


def main(mode, directory):
    os.umask(0o077)
    # Foundation's temporary path may be an alias of /private/var. Use
    # exactly the private directory allocated by the calling XCTest.
    work = Path(directory).resolve(strict=True)
    info = work.stat()
    if (not work.is_dir() or info.st_uid != os.geteuid() or info.st_mode & 0o077
            or not work.name.startswith("PackReadiness-")):
        raise RuntimeError("expected a private XCTest fixture directory")
    os.chdir(work)
    print("Readiness fixture: provisioning", file=sys.stderr, flush=True)
    ledger = Path("ledger.db")
    coord = Coordinator.provision(ledger)
    before = ledger.read_bytes()
    print("Readiness fixture: preparing TLS", file=sys.stderr, flush=True)
    context, root, leaf = tls(mode)
    key = ed25519.Ed25519PrivateKey.generate()
    device = secrets.token_bytes(32)
    workspace = secrets.token_bytes(32)
    signer = FixtureReadiness(coord.pin, leaf.hex(), key, device.hex(), workspace.hex())
    # No pairing desk. The signer holds only pins, two disposable identities and the disposable signing key.
    print("Readiness fixture: binding loopback", file=sys.stderr, flush=True)
    with WitnessHub(coord, context, readiness=signer) as server:
        server.mode = mode
        server.RequestHandlerClass = ProbeHandler
        server.timeout = 0.025
        publish("provision.json", dict(port=server.server_port, ca=b64(root), leaf=b64(leaf),
                                       ledger=b64(bytes.fromhex(coord.pin)),
                                       device=b64(device), workspace=b64(workspace),
                                       key=b64(key.public_key().public_bytes_raw())))
        print("Readiness fixture: provision published", file=sys.stderr, flush=True)
        deadline = time.monotonic() + 35
        while not Path("stop").exists():
            if time.monotonic() > deadline:
                raise TimeoutError("Swift test did not end the rehearsal")
            server.handle_request()
    with closing(sqlite3.connect(ledger.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        devices = db.execute("SELECT count(*) FROM devices").fetchone()[0]
        tasks = db.execute("SELECT count(*) FROM tasks").fetchone()[0]
        identities = db.execute("SELECT pin,clock FROM identity").fetchall()
    after = ledger.read_bytes()
    if (before != after or devices or tasks or identities != [(coord.pin, 0)]
            or list(Path(".").glob("ledger.db-*")) or server.unexpected):
        raise RuntimeError("diagnostic exceeded read-only scope")
    publish("witness.json", dict(attempts=server.attempts, requests=server.requests, proofs=server.proofs,
                                sent=server.sent, devices=devices, tasks=tasks, unexpected=server.unexpected,
                                digest=hashlib.sha256(after).hexdigest()))


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
