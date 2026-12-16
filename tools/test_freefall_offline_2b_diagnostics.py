#!/usr/bin/env python3
"""Mock-only diagnostics and in-memory directory tests. No real endpoints."""
from __future__ import annotations

import json
from pathlib import PurePosixPath
import unittest

import httpx

from freefall_offline_2b_diagnostics import (
    META_LIMIT, MODEL_SHOW_URL, Refused, precreate_v2_root, require_layout,
    require_response, verify_local_capabilities, verify_ollama_sse,
)


class InMemoryPath:
    def __init__(self, entries, name="/models"):
        self.entries = entries
        self.path = PurePosixPath(name)

    def __truediv__(self, child):
        return InMemoryPath(self.entries, self.path / child)

    @property
    def name(self):
        return self.path.name

    def is_dir(self):
        return self.entries.get(self.path) == "dir"

    def is_file(self):
        return self.entries.get(self.path) == "file"

    def is_symlink(self):
        return self.entries.get(self.path) == "link"

    def iterdir(self):
        return (InMemoryPath(self.entries, p) for p in self.entries
                if p != self.path and p.parent == self.path)

    def mkdir(self, mode):
        if self.path in self.entries or self.entries.get(self.path.parent) != "dir" or mode != 0o755:
            raise AssertionError("unexpected synthetic mkdir")
        self.entries[self.path] = "dir"


class ReadOnlyLayoutTests(unittest.TestCase):
    def test_requires_bare_v2_mount_without_shadow_or_staging_files(self):
        dirs = ["/models", "/models/blobs", "/models/manifests",
                "/models/manifests/registry.ollama.ai", "/models/manifests/registry.ollama.ai/library",
                "/models/manifests/registry.ollama.ai/library/qwen3-vl"]
        entries = {PurePosixPath(name): "dir" for name in dirs}
        manifest = PurePosixPath("/models/manifests/registry.ollama.ai/library/qwen3-vl/2b")
        known = "sha256:" + "a" * 64
        blob = PurePosixPath("/models/blobs/" + known.replace(":", "-"))
        entries.update({manifest: "file", blob: "file"})
        root = InMemoryPath(entries)
        with self.assertRaisesRegex(Refused, "model store layout"):
            require_layout(root, {known})
        precreate_v2_root(root)
        require_layout(root, {known})
        for path in ("/models/manifests-v2/shadow", "/models/blobs/.ollama-split-old",
                     "/models/manifests/registry.ollama.ai/library/qwen3-vl/other"):
            with self.subTest(path=path):
                item = PurePosixPath(path)
                entries[item] = "dir"
                with self.assertRaises(Refused):
                    require_layout(root, {known})
                del entries[item]
        entries[blob] = "link"
        with self.assertRaisesRegex(Refused, "unexpected blob file type"):
            require_layout(root, {known})


class MockHeaderTests(unittest.IsolatedAsyncioTestCase):
    async def test_status_type_and_encoding_are_separate_without_body_or_header_leaks(self):
        for status, headers, expected in (
            (404, {"content-type": "application/json"}, "HTTP=404 mime=application/json encoding=identity"),
            (200, {"content-type": "application/json"}, "HTTP=200 mime=application/json encoding=identity"),
            (200, {"content-type": "text/event-stream", "content-encoding": "gzip"},
             "HTTP=200 mime=text/event-stream encoding=gzip"),
            (302, {"content-type": "text/event-stream", "location": "https://cloud.invalid"},
             "HTTP=302 mime=text/event-stream encoding=identity"),
            (200, {"content-type": "private-do-not-log", "content-encoding": "private-encoding"},
             "HTTP=200 mime=other encoding=other"),
        ):
            seen = []
            with self.subTest(status=status, headers=headers):
                def serve(request):
                    seen.append(str(request.url))
                    return httpx.Response(status, headers=headers,
                                          stream=httpx.ByteStream(b"private-response-marker"))

                async with httpx.AsyncClient(transport=httpx.MockTransport(serve),
                                            trust_env=False, follow_redirects=False) as client:
                    async with client.stream("POST", "http://127.0.0.1:11434/v1/chat/completions") as response:
                        with self.assertRaises(Refused) as error:
                            require_response(response, "text/event-stream", "chat-refused")
                self.assertEqual(str(error.exception), "chat-refused " + expected)
                self.assertEqual(seen, ["http://127.0.0.1:11434/v1/chat/completions"])

    async def test_valid_sse_still_passes_and_missing_mime_fails(self):
        require_response(httpx.Response(200, headers={"content-type": "text/event-stream; charset=utf-8"}),
                         "text/event-stream", "chat-refused")
        with self.assertRaisesRegex(Refused, "HTTP=200 mime=missing encoding=identity"):
            require_response(httpx.Response(200), "text/event-stream", "chat-refused")


class MockShowTests(unittest.IsolatedAsyncioTestCase):
    async def show(self, status, body, headers=None):
        def serve(request):
            self.assertEqual(str(request.url), MODEL_SHOW_URL)
            self.assertEqual(request.method, "POST")
            self.assertEqual(json.loads(request.content), {"model": "qwen3-vl:2b", "verbose": False})
            self.assertNotIn("authorization", request.headers)
            return httpx.Response(status, headers=headers or {"content-type": "application/json"}, content=body)

        async with httpx.AsyncClient(transport=httpx.MockTransport(serve),
                                    trust_env=False, follow_redirects=False) as client:
            await verify_local_capabilities(client, "qwen3-vl:2b")

    async def test_show_distinguishes_absence_and_capability_and_remote_metadata(self):
        await self.show(200, b'{"capabilities":["vision","completion"],"ignored":"private-marker"}')
        with self.assertRaisesRegex(Refused, "show-refused HTTP=404 mime=application/json"):
            await self.show(404, b'{"error":"private-model-absent-marker"}')
        with self.assertRaisesRegex(Refused, "lacks declared vision"):
            await self.show(200, b'{"capabilities":["completion"]}')
        with self.assertRaisesRegex(Refused, "lacks declared vision or completion"):
            await self.show(200, b'{"capabilities":["vision"]}')
        with self.assertRaisesRegex(Refused, "remote model metadata refused"):
            await self.show(200, b'{"capabilities":["vision","completion"],"remote_host":"https://cloud.invalid"}')
        with self.assertRaisesRegex(Refused, "show-metadata exceeds budget"):
            await self.show(200, b"x" * (META_LIMIT + 1))



class MockUsageSSE(unittest.IsolatedAsyncioTestCase):
    model = "qwen3-vl:2b"

    def frames(self):
        def event(choices, **extra):
            return {"model": self.model, "object": "chat.completion.chunk", "id": "chatcmpl-fixture",
                    "created": 123, "system_fingerprint": "fixture", "choices": choices, **extra}

        chunk = event([{"index": 0, "delta": {"role": "assistant", "content": '{"label":"T2PW"}'},
                        "finish_reason": None}])
        stop = event([{"index": 0, "delta": {}, "finish_reason": "stop"}])
        summary = event([], usage={"prompt_tokens": 48, "completion_tokens": 7, "total_tokens": 55,
                                   "prompt_tokens_details": {"cached_tokens": 1}},
                        timings={"prompt_n": 48, "prompt_ms": 21.0, "prompt_per_token_ms": 0.44,
                                 "prompt_per_second": 2300.1, "predicted_n": 7, "predicted_ms": 80.0,
                                 "predicted_per_token_ms": 11.43, "predicted_per_second": 87.5})
        return chunk, stop, summary

    async def check(self, events):
        data = b"".join((b"data: " + json.dumps(event).encode() + b"\n\n") for event in events)
        url = "http://127.0.0.1:11434/v1/chat/completions"

        def send(request):
            self.assertEqual(str(request.url), url)
            return httpx.Response(200, content=data + b"data: [DONE]\n\n",
                                  headers={"content-type": "text/event-stream"})

        async with httpx.AsyncClient(transport=httpx.MockTransport(send),
                                    trust_env=False, follow_redirects=False) as local:
            async with local.stream("POST", url) as response:
                require_response(response, "text/event-stream", "chat-refused")
                verify_ollama_sse(await response.aread(), self.model)

    async def test_published_v04022_summary_has_one_optional_numeric_timings_trailer(self):
        chunk, stop, summary = self.frames()
        await self.check([chunk, stop, summary])
        without_timing = {k: v for k, v in summary.items() if k != "timings"}
        await self.check([chunk, stop, without_timing])

    async def test_rejects_early_duplicate_extra_tool_and_invalid_number_trailers(self):
        chunk, stop, summary = self.frames()
        early_timing = {**chunk, "timings": summary["timings"]}
        early_usage = {**chunk, "usage": summary["usage"]}
        wrong_count = {**summary, "timings": {**summary["timings"], "prompt_n": 1}}
        infinite_rate = {**summary, "timings": {**summary["timings"], "predicted_per_second": float("inf")}}
        bool_counter = {**summary, "timings": {**summary["timings"], "prompt_ms": True}}
        extra_action = {**summary, "timings": {**summary["timings"], "action": "click"}}
        extra_content = {**summary, "content": "unexpected"}
        action_chunk = {**summary, "choices": [{"index": 0, "delta": {"tool_calls": [{"type": "function"}]}}]}
        bad_sequences = (
            [early_timing, stop, summary], [early_usage, stop, summary], [chunk, summary, stop],
            [chunk, stop, summary, summary], [chunk, stop, summary, chunk], [chunk, stop, wrong_count],
            [chunk, stop, infinite_rate], [chunk, stop, bool_counter], [chunk, stop, extra_action],
            [chunk, stop, extra_content], [chunk, stop, action_chunk],
        )
        for seq in bad_sequences:
            with self.subTest(events=len(seq)), self.assertRaises(Refused):
                await self.check(seq)


if __name__ == "__main__":
    unittest.main()
