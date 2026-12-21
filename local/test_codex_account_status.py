from __future__ import annotations

import contextlib
import io
import os
import subprocess
import sys
import unittest

from codex_account_status import AccountStatus, probe_local_stdio


_FAKE = r'''
import json
import sys
import time

scenario = sys.argv[1]
raw_private_text = "dummy@fixture.invalid private-workspace PRIVATE_MARKER_NOT_A_CREDENTIAL"

def line():
    text = sys.stdin.buffer.readline()
    return json.loads(text) if text else None

def send(value):
    print(json.dumps(value, separators=(",", ":")), flush=True)

def expect_eof():
    # Any further client request, auth response, or retry is a fixture failure.
    assert sys.stdin.buffer.read() == b""

initialize = line()
assert set(initialize) == {"id", "method", "params"}
assert type(initialize["id"]) is int
assert initialize["method"] == "initialize"
assert set(initialize["params"]) == {"clientInfo"}
assert initialize["params"]["clientInfo"]["name"] == "pack_account_probe"
if scenario == "old_handshake":
    send({"id": initialize["id"], "error":{"code":-32601,"message":raw_private_text}})
    expect_eof()
    sys.exit()
send({"id": initialize["id"], "result":{"userAgent":"fixture","unused":raw_private_text}})
assert line() == {"method":"initialized","params":{}}
request = line()
assert set(request) == {"id","method","params"}
assert request["method"] == "account/read"
assert type(request["id"]) is int and request["id"] != initialize["id"]
assert set(request["params"]) == {"refreshToken"}
assert request["params"]["refreshToken"] is False
id = request["id"]
chat = {
    "type":"chatgpt", "email":"dummy@fixture.invalid", "planType":"pro",
    "workspaceName":"private-workspace", "ignoredProfileField":raw_private_text
}
response = {"account":chat,"requiresOpenaiAuth":True}
if scenario == "chatgpt_no_email":
    chat["email"] = None
elif scenario == "unexpected_plan":
    chat["planType"] = raw_private_text
elif scenario in ("api_key", "contradictory_api_key"):
    response["account"] = {"type":"apiKey","unrecognizedField":raw_private_text}
    if scenario == "contradictory_api_key":
        response["requiresOpenaiAuth"] = False
elif scenario == "not_signed_in":
    response["account"] = None
elif scenario == "auth_not_required":
    response = {"account":None,"requiresOpenaiAuth":False}
elif scenario == "other":
    response["account"] = {"type":"amazonBedrock","credentialSource":"codexManaged"}
elif scenario == "external_type":
    response["account"] = {"type":"chatgptAuthTokens"}
elif scenario == "old_shape":
    response = {"authMethod":"chatgpt","authToken":raw_private_text}
elif scenario == "boolean_string":
    response["requiresOpenaiAuth"] = "true"
elif scenario == "wrong_id":
    id += 1
elif scenario == "bool_id":
    id = True
elif scenario == "null_id":
    id = None
elif scenario == "notification":
    send({"method":"fixture/notice","params":{"diagnostic":raw_private_text}})
elif scenario == "auth_event":
    send({"method":"account/updated","params":{"authMode":"chatgpt","planType":"pro"}})
elif scenario == "server_request":
    send({"method":"account/chatgptAuthTokens/refresh","id":199,"params":{}})
elif scenario == "unsupported":
    send({"id":id,"error":{"code":-32601,"message":raw_private_text}})
    expect_eof()
    sys.exit()
elif scenario == "error":
    send({"id":id,"error":{"code":-32000,"message":raw_private_text}})
    expect_eof()
    sys.exit()
elif scenario == "disconnect":
    sys.exit()
elif scenario == "timeout":
    time.sleep(0.5)
    expect_eof()
    sys.exit()
elif scenario == "frame_limit":
    print(" " * 8200, flush=True)
    expect_eof()
    sys.exit()
elif scenario == "notification_limit":
    for i in range(25):
        send({"method":"fixture/notice"})
elif scenario == "duplicate_type":
    print('{"id":'+str(id)+',"result":{"account":{"type":"apiKey","type":"chatgpt"},'
          '"requiresOpenaiAuth":true}}', flush=True)
    expect_eof()
    sys.exit()
elif scenario == "mixed_result_error":
    send({"id":id,"result":response,"error":{"code":-32601}})
    expect_eof()
    sys.exit()

send({"id":id,"result":response})
expect_eof()
'''


class CodexAccountStdioTests(unittest.TestCase):
    def probe(self, scenario: str, *, timeout: float = 2) -> AccountStatus:
        with subprocess.Popen([sys.executable, "-I", "-B", "-c", _FAKE, scenario],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL) as process:
            self.assertIsNotNone(process.stdin)
            self.assertIsNotNone(process.stdout)
            stdin_fd, stdout_fd = process.stdin.fileno(), process.stdout.fileno()
            streams_before = os.get_blocking(stdin_fd), os.get_blocking(stdout_fd)
            buffered_output, buffered_errors = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(buffered_output), contextlib.redirect_stderr(buffered_errors):
                got = probe_local_stdio(stdin_fd, stdout_fd, timeout=timeout)
            self.assertEqual(buffered_output.getvalue(), "")
            self.assertEqual(buffered_errors.getvalue(), "")
            self.assertEqual((os.get_blocking(stdin_fd), os.get_blocking(stdout_fd)), streams_before)
            self.assertNotIn("PRIVATE_MARKER", got.value)
            self.assertNotIn("fixture.invalid", got.value)
            self.assertNotIn("private-workspace", got.value)
            process.stdin.close()
            try:
                self.assertEqual(process.wait(timeout=2), 0)
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait()
            return got

    def test_reported_chatgpt_never_confirms_subscription_or_returns_identity(self):
        for name in ("chatgpt", "chatgpt_no_email", "unexpected_plan", "notification"):
            with self.subTest(name=name):
                self.assertIs(self.probe(name), AccountStatus.CHATGPT_REPORTED)

    def test_distinct_documented_account_shapes(self):
        expected = {
            "api_key": AccountStatus.API_KEY,
            "not_signed_in": AccountStatus.NOT_SIGNED_IN,
            "auth_not_required": AccountStatus.OPENAI_ACCOUNT_NOT_REQUIRED,
            "other": AccountStatus.OTHER_ACCOUNT,
            "external_type": AccountStatus.OTHER_ACCOUNT,
        }
        for name, status in expected.items():
            with self.subTest(name=name):
                self.assertIs(self.probe(name), status)

    def test_unsupported_is_not_no_login(self):
        for name in ("old_handshake", "unsupported"):
            with self.subTest(name=name):
                self.assertIs(self.probe(name), AccountStatus.UNSUPPORTED)

    def test_malformed_or_ambiguous_responses_fail_closed(self):
        for name in ("old_shape", "boolean_string", "wrong_id", "bool_id", "null_id",
                     "duplicate_type", "mixed_result_error", "contradictory_api_key",
                     "frame_limit", "notification_limit"):
            with self.subTest(name=name):
                self.assertIs(self.probe(name), AccountStatus.PROTOCOL_ERROR)

    def test_account_change_does_not_prove_managed_mode(self):
        self.assertIs(self.probe("auth_event"), AccountStatus.UNAVAILABLE)

    def test_no_auth_refresh_response_even_when_server_requests_one(self):
        self.assertIs(self.probe("server_request"), AccountStatus.PROTOCOL_ERROR)

    def test_generic_errors_and_disconnect_are_not_no_login(self):
        for name in ("error", "disconnect"):
            with self.subTest(name=name):
                self.assertIs(self.probe(name), AccountStatus.UNAVAILABLE)

    def test_timeout_returns_fixed_status(self):
        self.assertIs(self.probe("timeout", timeout=0.20), AccountStatus.UNAVAILABLE)

    def test_no_file_or_network_fallback(self):
        self.assertIs(probe_local_stdio(-1, -2), AccountStatus.UNAVAILABLE)
        import socket
        left, right = socket.socketpair()
        with left, right:
            self.assertIs(probe_local_stdio(left.fileno(), right.fileno()), AccountStatus.UNAVAILABLE)


if __name__ == "__main__":
    unittest.main()
