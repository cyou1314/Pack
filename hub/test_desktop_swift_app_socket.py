#!/usr/bin/env python3
"""Socket lifecycle regressions for the authenticated desktop CI fixture."""
import socket
import threading
import unittest
from urllib.request import urlopen

import uvicorn

import test_desktop_swift_app as fixture


async def http_ok_app(scope, receive, send):
    if scope["type"] == "http":
        await send({"type": "http.response.start", "status": 200,
                    "headers": [(b"content-type", b"text/plain")]})
        await send({"type": "http.response.body", "body": b"fixture"})
        return
    raise AssertionError(f"unexpected ASGI scope: {scope['type']}")


async def startup_failure_app(scope, receive, send):
    if scope["type"] == "lifespan":
        await receive()
        await send({"type": "lifespan.startup.failed", "message": "intentional test failure"})
        return
    raise AssertionError(f"unexpected ASGI scope: {scope['type']}")


class DesktopFixtureSocketTests(unittest.TestCase):
    def test_active_listener_is_rejected_without_displacing_it(self):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as owner:
            owner.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            owner.bind(("127.0.0.1", 0))
            owner.listen(1)
            port = owner.getsockname()[1]
            with self.assertRaises(OSError):
                fixture.bind_fixture_listener(port)

            # The original listener still owns the endpoint and accepts its own
            # connection; the fixture never attached to or contacted it.
            owner.settimeout(2)
            with socket.create_connection(("127.0.0.1", port), timeout=2) as client:
                accepted, _ = owner.accept()
                accepted.close()

    def test_time_wait_endpoint_is_reused_and_served_on_prebound_loopback(self):
        old_listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        old_listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        old_listener.bind(("127.0.0.1", 0))
        old_listener.listen(1)
        port = old_listener.getsockname()[1]
        client = socket.create_connection(("127.0.0.1", port), timeout=2)
        accepted, _ = old_listener.accept()
        try:
            accepted.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            # Make the old server-side connection close actively so that its
            # endpoint enters TIME_WAIT before the fixture binds again.
            accepted.shutdown(socket.SHUT_WR)
            self.assertEqual(client.recv(1), b"")
        finally:
            client.close()
            accepted.close()
            old_listener.close()

        with fixture.bind_fixture_listener(port) as listener:
            self.assertEqual(listener.getsockname(), ("127.0.0.1", port))
            server = uvicorn.Server(uvicorn.Config(
                http_ok_app, lifespan="off", log_level="critical"))
            thread = threading.Thread(target=server.run, kwargs={"sockets": [listener]}, daemon=True)
            thread.start()
            try:
                fixture.wait_for_fixture_server(server, thread)
                with urlopen(f"http://127.0.0.1:{port}/health", timeout=2) as response:
                    self.assertEqual(response.status, 200)
                    self.assertEqual(response.read(), b"fixture")
            finally:
                server.should_exit = True
                thread.join(timeout=5)
                self.assertFalse(thread.is_alive(), "test Uvicorn server did not stop")

    def test_startup_failure_is_not_reported_as_ready(self):
        with fixture.bind_fixture_listener(0) as listener:
            server = uvicorn.Server(uvicorn.Config(
                startup_failure_app, lifespan="on", log_level="critical"))
            thread = threading.Thread(target=server.run, kwargs={"sockets": [listener]}, daemon=True)
            thread.start()
            try:
                with self.assertRaisesRegex(RuntimeError, "isolated test Hub unavailable"):
                    fixture.wait_for_fixture_server(server, thread, timeout=2)
                self.assertFalse(server.started)
            finally:
                server.should_exit = True
                thread.join(timeout=5)
                self.assertFalse(thread.is_alive(), "failed-start Uvicorn server did not stop")


if __name__ == "__main__":
    unittest.main()
