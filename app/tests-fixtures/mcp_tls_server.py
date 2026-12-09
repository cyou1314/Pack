"""Loopback-only TLS fixture for the Pack HTTPS integration test."""
import http.server
import json
import pathlib
import ssl
import socketserver
import subprocess
import sys

work = pathlib.Path(sys.argv[1]).resolve()
progress = work / "fixture-progress"
progress.write_text("starting certificate setup")
config = work / "extensions.cnf"
config.write_text("""[ca]
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
[leaf]
subjectAltName=DNS:mcp-fixture.test
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
""")

def openssl(*args):
    progress.write_text("openssl " + " ".join(args))
    result = subprocess.run(["/usr/bin/openssl", *args], cwd=work, stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=12)
    if result.returncode:
        progress.write_text(result.stderr.decode(errors="replace"))
        result.check_returncode()

openssl("req", "-new", "-nodes", "-newkey", "rsa:2048",
        "-subj", "/CN=Pack CI ephemeral CA", "-keyout", "ca.key", "-out", "ca.csr")
openssl("x509", "-req", "-in", "ca.csr", "-signkey", "ca.key", "-days", "1",
        "-extensions", "ca", "-extfile", str(config), "-out", "ca.pem")
openssl("req", "-new", "-nodes", "-newkey", "rsa:2048",
        "-subj", "/CN=mcp-fixture.test", "-keyout", "leaf.key", "-out", "leaf.csr")
openssl("x509", "-req", "-in", "leaf.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
        "-CAcreateserial", "-days", "1", "-extensions", "leaf",
        "-extfile", str(config), "-out", "leaf.pem")

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, code, body=b"", mime="application/json"):
        self.send_response(code)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Mcp-Session-Id", "local-fixture")
        if code == 302:
            self.send_header("Location", "/mcp")
        self.end_headers()
        if body:
            self.wfile.write(body)

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.headers.get("Host") != f"mcp-fixture.test:{self.server.server_port}":
            return self.reply(400)
        if self.path == "/redirect":
            return self.reply(302)
        if self.headers.get("Authorization") != "Bearer synthetic-test":
            return self.reply(403)
        method = request.get("method")
        if method == "initialize":
            result = {"protocolVersion": "2025-11-25", "capabilities": {"resources": {}}}
        elif self.headers.get("Mcp-Session-Id") != "local-fixture":
            return self.reply(400)
        elif self.headers.get("MCP-Protocol-Version") != "2025-11-25":
            return self.reply(400)
        elif method == "notifications/initialized":
            return self.reply(202)
        elif method == "resources/read":
            result = {"contents": [{"uri": request["params"]["uri"], "text": "Verified over fixture HTTPS"}]}
        else:
            return self.reply(400)
        body = json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}).encode()
        if method == "resources/read":
            ending = b"\r\n" if self.path == "/incomplete" else b"\r\n\r\n"
            try:
                return self.reply(200, b": fixture\r\n\r\ndata: " + body + ending, "text/event-stream")
            except (BrokenPipeError, ConnectionResetError):
                return
        self.reply(200, body)

class LoopbackServer(http.server.ThreadingHTTPServer):
    def server_bind(self):
        # HTTPServer.server_bind normally looks up the local hostname. The
        # hermetic fixture needs no reverse DNS and should not wait for it.
        socketserver.TCPServer.server_bind(self)
        self.server_name = "mcp-fixture.test"
        self.server_port = self.server_address[1]

progress.write_text("starting loopback listener")
with LoopbackServer(("127.0.0.1", 0), Handler) as server:
    progress.write_text("loading fixture certificate")
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(work / "leaf.pem", work / "leaf.key")
    progress.write_text("wrapping fixture socket")
    server.socket = context.wrap_socket(server.socket, server_side=True)
    (work / "port.tmp").write_text(str(server.server_port))
    (work / "port.tmp").replace(work / "port")
    progress.write_text("TLS fixture ready")
    server.serve_forever()
