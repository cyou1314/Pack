#!/usr/bin/env python3
"""Pinned Freefall provider contract; runs no service and uses no IP sockets."""
from __future__ import annotations

import argparse
import asyncio
import base64
from collections.abc import Mapping
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import socket
import stat
import sys
from tempfile import TemporaryDirectory
from unittest.mock import patch

UPSTREAM = "3353e6265c6103ae8f437257df86f4077e17bda8"
SOURCES = {
    "LICENSE": "87ad63f884afba7ccea1ef3dade5e8a0885d172f",
    "src/freefall/__init__.py": "79f783435357fb1c07e73e405e554403d412f04b",
    "src/freefall/types.py": "9e6c76507fab10156f6ad2033996b207f73fa4cb",
    "src/freefall/config.py": "5478d5a1021db4babea26ae7393dc38d42f058fa",
    "src/freefall/redact.py": "377095ee98ce8b855b40644b97e7e414aec528d4",
    "src/freefall/commands.py": "89b2de875f728a47120aa9e24b6033674fad993f",
    "src/freefall/draw.py": "b278839bdb97a711d8e7a4aa4058e0b6d671be92",
    "src/freefall/act/__init__.py": "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391",
    "src/freefall/act/keys.py": "ad4539b15913dbe8ee405d23dc249302a25d1308",
    "src/freefall/providers/__init__.py": "bdff3882e7468c4b07c5a131dc4186f543da299f",
    "src/freefall/providers/base.py": "48c63e15f0521ed85f64f1b0bd05d385ded13a90",
    "src/freefall/providers/_http.py": "0d0dce7b060d7a37b51bb54cfd500c4ab68d8b80",
    "src/freefall/providers/openai_compatible.py": "a49c536222efaff5fe2b3c79a30939aa7d1a9ae9",
}
LOCK_GIT = "5d916f7f048e4d2922236dec442b80744c8f7f09"
LOCK_GROUPS = {
    "anyio", "certifi", "h11", "httpcore", "httpx", "idna", "typing-extensions",
}
FIXTURE_HASH = "3b879556bdd8cbc9f707e1e9f73b6108dfeac993f6fbbf9f967bbb15269ab993"
ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / "docs/freefall-offline-samples/pack-local-ocr-sample.jpg"
LOCK = ROOT / "tools/freefall-provider-httpx.lock"
FIXED_BASE = "http://127.0.0.1:11434/v1"
FIXED_URL = FIXED_BASE + "/chat/completions"
FAKE_MODEL_ID = "pack-fixture-not-a-model"
FIXED_PROMPT = "Name the single prominent label in this synthetic fixture; no actions."
ALLOWED_REPLY = '{"label":"GENERATE"}'
OUTPUT_LIMIT = 512
MOCK_SSE_LIMIT = 4096

# Deliberately useless strings and a reserved DNS name. None goes to a service.
UNTRUSTED_ENV = {
    "HTTP_PROXY": "http://proxy.invalid:9",
    "HTTPS_PROXY": "http://proxy.invalid:9",
    "ALL_PROXY": "http://proxy.invalid:9",
    "OPENAI_COMPATIBLE_API_KEY": "fake-test-do-not-use",
    "OLLAMA_API_KEY": "fake-test-do-not-use",
    "FREEFALL_OLLAMA_BASE_URL": "https://cloud.invalid/v1",
    "FREEFALL_ALLOW_CLEARTEXT_BASE_URL": "1",
}


class Refused(Exception):
    """A fixed reason; never echo model text, credentials or a caller URL."""


def require(condition, reason: str) -> None:
    if not condition:
        raise Refused(reason)


def exact_bytes(root: Path, rel: str, limit: int) -> bytes:
    file = root / rel
    require(file.resolve(strict=True) == file, "source path is not canonical")
    metadata = file.stat(follow_symlinks=False)
    require(stat.S_ISREG(metadata.st_mode) and 0 <= metadata.st_size <= limit,
            "source is not a bounded regular file")
    with file.open("rb") as source:
        result = source.read(limit + 1)
    require(len(result) == metadata.st_size, "source changed during read")
    return result


def git_blob(data: bytes) -> str:
    return hashlib.sha1(b"blob " + str(len(data)).encode() + b"\0" + data, usedforsecurity=False).hexdigest()


def validate_sources(upstream: Path) -> tuple[dict[str, bytes], bytes]:
    files = {}
    for relative, digest in SOURCES.items():
        data = exact_bytes(upstream, relative, 65536)
        require(git_blob(data) == digest, "wrong pinned upstream source bytes")
        files[relative] = data

    original_lock = exact_bytes(upstream, "scripts/brain-lock.txt", 131072)
    require(git_blob(original_lock) == LOCK_GIT, "wrong pinned upstream dependency lock")
    # Compare complete requirement blocks byte-for-byte (including every hash).
    selected = []
    collecting = False
    seen = set()
    for line in original_lock.splitlines(keepends=True):
        if not line.startswith(b" "):
            name = line.split(b"==", 1)[0].decode("ascii")
            collecting = name in LOCK_GROUPS
            if collecting:
                require(name not in seen, "duplicate upstream lock group")
                seen.add(name)
        if collecting:
            selected.append(line)
    require(seen == LOCK_GROUPS, "incomplete upstream dependency closure")
    require(LOCK.read_bytes() == b"".join(selected), "fixture lock differs from upstream hashes")
    jpeg = exact_bytes(ROOT, str(FIXTURE.relative_to(ROOT)), 131072)
    require(hashlib.sha256(jpeg).hexdigest() == FIXTURE_HASH, "not the pinned synthetic JPEG")
    require(jpeg[:3] == b"\xff\xd8\xff" and jpeg[-2:] == b"\xff\xd9", "invalid fixture JPEG container")
    return files, jpeg


def restrict_runtime(blocked: list[str]) -> None:
    def guard(event: str, args: tuple) -> None:
        internet = event == "socket.__new__" and len(args) > 1 and args[1] != socket.AF_UNIX
        if (internet or (event.startswith("socket.") and event != "socket.__new__")
                or event.startswith(("subprocess.", "os.exec", "os.spawn", "os.posix_spawn",
                                     "os.fork", "os.system", "ctypes.dlopen", "webbrowser."))):
            blocked.append(event)
            raise Refused("real network, process or native dispatch is disabled")
    sys.addaudithook(guard)


@dataclass(frozen=True)
class Receipt:
    category: str
    source: str = "pinned-freefall-provider-mock"
    executed: bool = False


def sse(*deltas: str) -> bytes:
    chunks = []
    for text in deltas:
        event = {"choices": [{"delta": {"content": text}}]}
        chunks.append(b"data: " + json.dumps(event, ensure_ascii=True).encode() + b"\n\n")
    return b"".join(chunks) + b"data: [DONE]\n\n"


def expect_base(origin: str) -> None:
    require(origin == FIXED_BASE, "only one literal loopback origin is allowed")


def expect_wire(request, jpeg: bytes) -> None:
    require(request.method == "POST" and str(request.url) == FIXED_URL,
            "unexpected method, path or destination")
    for key in ("authorization", "proxy-authorization", "cookie"):
        require(key not in request.headers, "credentials are forbidden")
    require(request.headers.get("content-type") == "application/json", "unexpected request type")
    expected = {
        "model": FAKE_MODEL_ID,
        "messages": [{
            "role": "user",
            "content": [
                {"type": "image_url", "image_url": {
                    "url": "data:image/jpeg;base64," + base64.b64encode(jpeg).decode("ascii"),
                }},
                {"type": "text", "text": FIXED_PROMPT},
            ],
        }],
        "stream": True,
        "max_tokens": 32,
        "temperature": 0.2,
        "stream_options": {"include_usage": True},
        "reasoning_effort": "none",
        "think": False,
    }
    require(len(request.content) <= len(jpeg) * 2 + 4096, "request is not bounded")
    require(json.loads(request.content) == expected,
            "unexpected body: require exactly one pinned inline JPEG and no tools")


def inspect_mock_stream(body: bytes) -> None:
    """Fixture-only strict envelope. The adapter itself does not require [DONE].

    The in-memory MockTransport response is bounded and checked before the
    real upstream parser sees its original bytes. This is not an Ollama or
    general-purpose SSE protocol implementation.
    """
    require(len(body) <= MOCK_SSE_LIMIT, "mock SSE exceeded its byte bound")
    events = body.split(b"\n\n")
    require(len(events) >= 3 and events[-1] == b"" and events[-2] == b"data: [DONE]",
            "missing exact final SSE termination")

    def unique_object(pairs):
        output = {}
        for key, value in pairs:
            require(key not in output, "duplicate SSE field")
            output[key] = value
        return output

    for raw in events[:-2]:
        require(raw.startswith(b"data: ") and b"\n" not in raw and b"\r" not in raw,
                "unexpected SSE framing")
        payload = raw.removeprefix(b"data: ")
        require(payload != b"[DONE]", "duplicate or premature SSE termination")
        try:
            event = json.loads(payload.decode("utf-8", "strict"), object_pairs_hook=unique_object)
        except (UnicodeDecodeError, ValueError) as error:
            raise Refused("malformed SSE JSON") from error
        require(isinstance(event, dict) and set(event) == {"choices"}, "unexpected SSE event shape")
        choices = event["choices"]
        require(isinstance(choices, list) and len(choices) == 1, "unexpected SSE choices")
        choice = choices[0]
        require(isinstance(choice, dict) and set(choice) == {"delta"}, "unexpected SSE choice shape")
        delta = choice["delta"]
        require(isinstance(delta, dict) and set(delta) == {"content"} and isinstance(delta["content"], str),
                "unexpected SSE delta, including tool or mixed fields")


async def once(jpeg: bytes, seen: list[str], scripted_response, base: str = FIXED_BASE) -> Receipt:
    import httpx
    from freefall.providers import _http
    from freefall.providers.openai_compatible import OpenAICompatibleProvider
    from freefall.types import Frame, Message

    expect_base(base)
    require(hashlib.sha256(jpeg).hexdigest() == FIXTURE_HASH, "arbitrary frame is forbidden")

    def handle(request):
        expect_wire(request, jpeg)
        require(not seen, "additional request or fallback is forbidden")
        seen.append(str(request.url))
        return scripted_response(httpx)

    async def inspect(response):
        require(response.status_code == 200, "redirect or non-200 refused")
        require(response.headers.get("content-type") == "text/event-stream", "not pinned SSE media type")
        inspect_mock_stream(await response.aread())

    # Only replace the upstream network client seam. Upstream payload creation,
    # pinned SSE reader and provider token processing below are all real.
    async with httpx.AsyncClient(transport=httpx.MockTransport(handle),
                                trust_env=False, follow_redirects=False,
                                event_hooks={"response": [inspect]}) as mock_client:
        def choose_client(origin=""):
            expect_base(origin)
            return mock_client

        with patch.object(_http, "client", choose_client):
            provider = OpenAICompatibleProvider(
                model=FAKE_MODEL_ID, api_key=None, base_url=base, vendor="ollama", think_off=True,
            )
            require(provider.supports_images and not provider.supports_audio_in,
                    "wrong provider capability declaration")
            output = bytearray()
            # No unrestricted tool, URL, model ID, picture input, or app command.
            async with asyncio.timeout(3):
                async for token in provider.stream([Message("user", FIXED_PROMPT)],
                                                   images=(Frame(jpeg, 1200, 850, 0.0),),
                                                   tools=(), max_tokens=32):
                    output.extend(token.encode("utf-8"))
                    require(len(output) <= OUTPUT_LIMIT, "reply exceeded local byte bound")
            require(seen == [FIXED_URL] and bytes(output) == ALLOWED_REPLY.encode(),
                    "inconclusive or non-whitelisted reply")
            return Receipt("GENERATE")


async def check_matrix(jpeg: bytes) -> None:
    text_event = {"content-type": "text/event-stream"}

    def ok(h):
        # The accepted word is split across two SSE events. Only the full exact
        # value can become a local receipt; no deltas are displayed.
        return h.Response(200, headers=text_event, content=sse('{"label":', '"GENERATE"}'))

    async def reject(reply, reason, observations, *args):
        try:
            await once(jpeg, observations, reply, *args)
        except Refused as error:
            require(str(error) == reason, "wrong refusal stage")
        else:
            raise Refused("negative probe produced a receipt")

    with patch.dict(os.environ, UNTRUSTED_ENV, clear=True):
        seen: list[str] = []
        receipt = await once(jpeg, seen, ok)
        require(receipt == Receipt("GENERATE") and seen == [FIXED_URL], "wrong mock receipt")

        for base in ("https://cloud.invalid/v1", "http://localhost:11434/v1", "http://127.0.0.1:9/v1",
                     "http://127.0.0.1:11434/v1?extra=1", "http://127.0.0.1:11434@cloud.invalid/v1"):
            log: list[str] = []
            await reject(ok, "only one literal loopback origin is allowed", log, base)
            require(not log, "non-loopback check occurred too late")

        for code, headers in ((302, {"location": "/other"}), (307, {"location": "https://cloud.invalid/"}),
                              (401, {}), (404, {}), (503, {})):
            log = []
            await reject(lambda h: h.Response(code, headers={**text_event, **headers}, content=sse(ALLOWED_REPLY)),
                         "redirect or non-200 refused", log)
            require(log == [FIXED_URL], "redirect followed or service fell back")

        try:
            await once(b"not the JPEG", [], ok)
        except Refused as error:
            require(str(error) == "arbitrary frame is forbidden", "unbound frame passed the guard")
        else:
            raise Refused("arbitrary image reached the provider")

        evil_replies = (
            sse("click 400 240"),
            sse('{"label":"GENERATE","action":"click"}'),
            sse('{"label":"GENERATE"}', '{"label":"GENERATE"}'),
            sse("unknown"),
        )
        for content in evil_replies:
            await reject(lambda h: h.Response(200, headers=text_event, content=content),
                         "inconclusive or non-whitelisted reply", [])
        valid = sse(ALLOWED_REPLY)
        good_delta = valid.removesuffix(b"data: [DONE]\n\n")
        mixed = {
            "choices": [{"delta": {"content": ALLOWED_REPLY, "tool_calls": [{"type": "function"}]}}],
        }
        bad_envelopes = (
            (good_delta, "missing exact final SSE termination"),
            (valid[:-1], "missing exact final SSE termination"),
            (valid + good_delta, "missing exact final SSE termination"),
            (valid + b"data: [DONE]\n\n", "duplicate or premature SSE termination"),
            (b"data: " + json.dumps(mixed).encode() + b"\n\ndata: [DONE]\n\n",
             "unexpected SSE delta, including tool or mixed fields"),
            (b'data: {"choices":[{"delta":{"tool_calls":[{"type":"function"}]}}]}\n\n'
             b"data: [DONE]\n\n", "unexpected SSE delta, including tool or mixed fields"),
            (b'data: {"choices":[],"choices":[{"delta":{"content":"untrusted"}}]}\n\n'
             b"data: [DONE]\n\n", "duplicate SSE field"),
            (b'data: {"choices":[\n\ndata: [DONE]\n\n', "malformed SSE JSON"),
            (b"A" * (MOCK_SSE_LIMIT + 1), "mock SSE exceeded its byte bound"),
        )
        for body, reason in bad_envelopes:
            log = []
            await reject(lambda h: h.Response(200, headers=text_event, content=body), reason, log)
            require(log == [FIXED_URL], "bad SSE opened another request")
        await reject(lambda h: h.Response(200, headers=text_event, content=sse("A" * (OUTPUT_LIMIT + 1))),
                     "reply exceeded local byte bound", [])
        await reject(lambda h: h.Response(200, content=sse(ALLOWED_REPLY)), "not pinned SSE media type", [])


def exercise(files: Mapping[str, bytes], jpeg: bytes) -> None:
    blocked: list[str] = []
    restrict_runtime(blocked)
    with TemporaryDirectory(prefix="pack-freefall-mock-") as directory:
        stage = Path(directory)
        # No imports from the checkout: stage only the verified slice, no
        # capture, executor, CLI, audio, registry-selected model or logging.
        for name, content in files.items():
            target = stage / name.removeprefix("src/")
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(content)
        require("freefall" not in sys.modules, "Freefall was loaded before verification")
        sys.path.insert(0, directory)
        try:
            asyncio.run(check_matrix(jpeg))
            modules = {
                str(Path(item.__file__).resolve().relative_to(stage))
                for name, item in sys.modules.items()
                if name == "freefall" or name.startswith("freefall.")
            }
            require(modules == {name.removeprefix("src/") for name in SOURCES if name.endswith(".py")},
                    "unexpected Freefall module was resolved")
            require(not blocked, "an actual network or program operation was attempted")
        finally:
            sys.path.remove(directory)
    print("PASS actual upstream OpenAI-compatible adapter and SSE parser; one synthetic JPEG, one loopback MockTransport request")
    print("PASS no keys, proxy use, redirects, cloud fallback, live model, actions or real network")
    print("PASS fixture SSE gate: [DONE] exactly once; truncated, post-termination, duplicate and mixed content/tool events refused")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("upstream", type=Path, help="reviewed checkout of the fixed public Freefall revision")
    parser.add_argument("--static-only", action="store_true", help="check both locks and fixture without running Freefall")
    args = parser.parse_args()
    files, jpeg = validate_sources(args.upstream.resolve(strict=True))
    print(f"PASS fixed upstream {UPSTREAM}: 12 pinned source files and MIT notice; exact HTTPX lock subset and synthetic JPEG")
    if not args.static_only:
        exercise(files, jpeg)


if __name__ == "__main__":
    main()
