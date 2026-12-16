#!/usr/bin/env python3
"""Future approved container entry point. No user input, tool or action interface."""
from __future__ import annotations

import asyncio
import base64
import hashlib
import io
import json
import os
import platform
from pathlib import Path
import re
import secrets
import signal
import subprocess
import sys
import sysconfig
from unittest.mock import patch

ROOT = Path("/probe")
PINS = json.loads((ROOT / "freefall-offline-2b-pins.json").read_bytes())
BASE = "http://127.0.0.1:11434/v1"
URL = BASE + "/chat/completions"
PROMPT = (
    "Read the centered four-character visual code. If there is no visible code "
    'reply {"label":"UNKNOWN"}. Otherwise reply with one JSON object with the '
    "key label whose value is the uppercase code. Do not add any other content."
)
ALPHABET = "ACDEHJKMNPRSTWX234679"
SSE_LIMIT = 16384
IMAGE_SIZE = (640, 360)


class Refused(Exception):
    pass


def need(ok, stage) -> None:
    if not ok:
        raise Refused(stage)


def isolation() -> None:
    status = Path("/proc/self/status").read_text()
    flags = dict(line.split(":\t", 1) for line in status.splitlines() if ":\t" in line)
    devices = {line.split(":", 1)[0].strip() for line in Path("/proc/net/dev").read_text().splitlines()[2:]}
    need(os.getuid() == 65532 and os.getgid() == 65532 and flags.get("NoNewPrivs") == "1"
         and int(flags.get("CapEff", "1"), 16) == 0, "non-root isolation missing")
    routes = Path("/proc/net/route").read_text().splitlines()[1:]
    need(devices == {"lo"} and all(route.split()[0] == "lo" for route in routes if route.strip()),
         "only loopback without an external route is allowed")
    need(not Path("/var/run/docker.sock").exists(), "host socket unexpectedly visible")
    need(not any(k.lower().endswith(("_proxy", "_api_key", "_token", "_secret"))
                 for k in os.environ), "ambient proxy or secret appeared")
    need(all(os.statvfs(path).f_flag & os.ST_RDONLY for path in ("/probe", "/runtime", "/models")),
         "approved inputs must be mounted read-only")


def review_model_inputs() -> None:
    manifest = Path("/models/manifests/registry.ollama.ai/library/qwen3-vl/2b").read_bytes()
    need(hashlib.sha256(manifest).hexdigest() == PINS["manifest"]["sha256"], "wrong mounted manifest")
    for digest, size in {digest: size for _, digest, size in PINS["manifest_items"]}.items():
        blob = Path("/models/blobs") / digest.replace(":", "-", 1)
        need(blob.is_file() and not blob.is_symlink() and blob.stat().st_size == size, "wrong mounted blob")
        with blob.open("rb") as source:
            need("sha256:" + hashlib.file_digest(source, "sha256").hexdigest() == digest,
                 "mounted weight hash mismatch")
    expected = (ROOT / "ollama-binary.sha256").read_text().strip()
    with Path("/runtime/bin/ollama").open("rb") as binary:
        need(hashlib.file_digest(binary, "sha256").hexdigest() == expected,
             "runtime binary differs from verified archive extraction")


def build_fixture(code):
    from PIL import Image, ImageDraw, ImageFont

    canvas = Image.new("RGB", IMAGE_SIZE, (255, 255, 255))
    if code is not None:
        painter = ImageDraw.Draw(canvas)
        font = ImageFont.load_default(size=112)
        painter.text((320, 180), code, font=font, fill=(12, 12, 12), anchor="mm")
    buffer = io.BytesIO()
    canvas.save(buffer, format="JPEG", quality=92, optimize=True)
    data = buffer.getvalue()
    need(0 < len(data) <= 65536 and data.startswith(b"\xff\xd8\xff"), "invalid generated fixture")
    return data


def strict_json(raw):
    def unique(pairs):
        result = {}
        for key, value in pairs:
            need(key not in result, "duplicate response field")
            result[key] = value
        return result
    try:
        return json.loads(raw, object_pairs_hook=unique)
    except (ValueError, UnicodeError) as error:
        raise Refused("malformed model response") from error


def verify_ollama_sse(raw):
    # Deliberately narrow candidate acceptance, not a generic SSE parser.
    normalized = raw.replace(b"\r\n", b"\n")
    events = normalized.split(b"\n\n")
    need(len(events) >= 3 and events[-2:] == [b"data: [DONE]", b""], "missing final SSE termination")
    stopped = False
    saw_text = False
    for part in events[:-2]:
        need(part.startswith(b"data: ") and b"\n" not in part and part != b"data: [DONE]",
             "unexpected SSE framing")
        value = strict_json(part[6:])
        allowed = {"id", "object", "created", "model", "choices", "system_fingerprint", "usage"}
        need(isinstance(value, dict) and set(value) <= allowed and value.get("model") == PINS["name"],
             "unexpected response or model identity")
        choices = value.get("choices")
        if stopped and choices == [] and isinstance(value.get("usage"), dict):
            continue
        need(not stopped and isinstance(choices, list) and len(choices) == 1, "unexpected stream choices")
        choice = choices[0]
        need(isinstance(choice, dict) and set(choice) <= {"index", "delta", "finish_reason", "logprobs"}
             and choice.get("index") == 0 and choice.get("logprobs") is None, "unexpected choice")
        delta = choice.get("delta")
        need(isinstance(delta, dict) and set(delta) <= {"role", "content"}
             and delta.get("role") in (None, "assistant") and isinstance(delta.get("content", ""), str),
             "tools, mixed fields or reasoning are disallowed")
        saw_text = saw_text or bool(delta.get("content", ""))
        reason = choice.get("finish_reason")
        need(reason in (None, "stop"), "truncated or nontext result")
        stopped = reason == "stop"
    need(stopped and saw_text, "no complete text result")


async def one_fixture(jpeg, answer):
    import httpx
    from freefall.providers import _http
    from freefall.providers.openai_compatible import OpenAICompatibleProvider
    from freefall.types import Frame, Message

    requests = []

    class ByteLimit(httpx.AsyncByteStream):
        def __init__(self, delegate):
            self.delegate = delegate

        async def __aiter__(self):
            length = 0
            async for block in self.delegate:
                length += len(block)
                need(length <= SSE_LIMIT, "response exceeded its byte budget")
                yield block

        async def aclose(self):
            await self.delegate.aclose()

    async def outgoing(req):
        need(str(req.url) == URL and req.method == "POST" and not requests,
             "unexpected target or repeated inference")
        need(not {"authorization", "proxy-authorization", "cookie"} & set(req.headers),
             "credentials are not allowed")
        requests.append(URL)
        need(len(req.content) <= 100000, "request exceeded its byte budget")
        body = strict_json(req.content)
        expected = {
            "model": PINS["name"],
            "messages": [{"role": "user", "content": [
                {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64," + base64.b64encode(jpeg).decode()}},
                {"type": "text", "text": PROMPT},
            ]}],
            "stream": True, "max_tokens": 32, "temperature": 0.2,
            "stream_options": {"include_usage": True}, "reasoning_effort": "none", "think": False,
        }
        need(body == expected, "unexpected image, tool or request body")

    async def incoming(response):
        need(response.status_code == 200
             and response.headers.get("content-type", "").split(";")[0].lower() == "text/event-stream"
             and response.headers.get("content-encoding", "identity").lower() == "identity",
             "non-200, redirect or unexpected response type")
        response.stream = ByteLimit(response.stream)
        verify_ollama_sse(await response.aread())

    async with httpx.AsyncClient(trust_env=False, follow_redirects=False, timeout=100.0,
                                headers={"accept-encoding": "identity"},
                                event_hooks={"request": [outgoing], "response": [incoming]}) as local:
        def only_local(base_url=""):
            need(base_url == BASE, "refused alternate provider destination")
            return local

        with patch.object(_http, "client", only_local):
            adapter = OpenAICompatibleProvider(model=PINS["name"], api_key=None, base_url=BASE,
                                               vendor="ollama", think_off=True)
            assembled = bytearray()
            async with asyncio.timeout(110):
                async for chunk in adapter.stream([Message("user", PROMPT)], images=[
                    Frame(jpeg, *IMAGE_SIZE, 0.0)
                ], tools=(), max_tokens=32):
                    assembled.extend(chunk.encode())
                    need(len(assembled) <= 256, "model text budget exceeded")
            result = strict_json(bytes(assembled))
            need(requests == [URL] and isinstance(result, dict) and set(result) == {"label"},
                 "incomplete one-frame receipt")
            label = result["label"]
            need(isinstance(label, str) and
                 (label == "UNKNOWN" or re.fullmatch("[" + ALPHABET + "]{4}", label) is not None)
                 and label == answer, "unexpected model label or abstention")


async def serve_cases():
    import httpx

    async with httpx.AsyncClient(trust_env=False, follow_redirects=False, timeout=2.0) as client:
        for _ in range(30):
            try:
                answer = await client.get("http://127.0.0.1:11434/api/version")
            except httpx.ConnectError:
                await asyncio.sleep(1)
                continue
            need(answer.status_code == 200 and answer.json().get("version") == PINS["version"],
                 "unverified runtime version")
            break
        else:
            raise Refused("loopback model runtime did not become ready")

    positives = set()
    while len(positives) < 2:
        positives.add("".join(secrets.choice(ALPHABET) for _ in range(4)))
    for code in sorted(positives):
        await one_fixture(build_fixture(code), code)
    await one_fixture(build_fixture(None), "UNKNOWN")
    print("PASS two different synthetic pixel-only labels and one blank abstention from the pinned local 2B model")


def run():
    isolation()
    need(sys.implementation.name == "cpython" and sys.version_info[:3] == (3, 12, 16)
         and platform.machine() == "x86_64"
         and sysconfig.get_config_var("SOABI") == "cpython-312-x86_64-linux-gnu",
         "runtime Python or binary wheel ABI drift")
    review_model_inputs()
    sys.path[:0] = [str(ROOT / "vendor"), str(ROOT / "upstream")]
    from importlib.metadata import version

    need(version("httpx") == "0.29.0" and version("Pillow") == "13.0.0", "dependency version drift")
    from freefall import __version__

    need(__version__ == "0.2.0", "upstream version drift")
    Path("/tmp/ollama").mkdir(mode=0o700)
    env = {
        "PATH": "/usr/local/bin:/usr/bin:/bin",
        "HOME": "/tmp/ollama",
        "TMPDIR": "/tmp/ollama",
        "OLLAMA_HOST": "127.0.0.1:11434",
        "OLLAMA_MODELS": "/models",
        "OLLAMA_NO_CLOUD": "1",
        "OLLAMA_NUM_PARALLEL": "1",
        "OLLAMA_MAX_LOADED_MODELS": "1",
        "OLLAMA_CONTEXT_LENGTH": "2048",
        "CUDA_VISIBLE_DEVICES": "-1",
    }
    # The only subprocess is the fixed, previously checked release binary;
    # no stdout/stderr from the engine, no shell and no user-provided paths.
    child = subprocess.Popen(["/runtime/bin/ollama", "serve"], env=env, cwd="/tmp/ollama",
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                             start_new_session=True)
    try:
        asyncio.run(serve_cases())
    finally:
        try:
            os.killpg(child.pid, signal.SIGTERM)
            child.wait(timeout=6)
        except ProcessLookupError:
            child.wait(timeout=2)
        except subprocess.TimeoutExpired:
            os.killpg(child.pid, signal.SIGKILL)
            child.wait(timeout=2)


if __name__ == "__main__":
    try:
        run()
    except Exception as error:
        # Record only safe failure categories, never raw frames/model output.
        print("FAIL offline inference: " + (str(error) if isinstance(error, Refused) else type(error).__name__),
              file=sys.stderr)
        raise SystemExit(1) from None
