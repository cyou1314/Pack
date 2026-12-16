"""Pack's development-only Freefall fixture bridge. No capture or input adapter."""
from __future__ import annotations

import asyncio
import hashlib
import json
import re
import sys
import tempfile
from contextlib import contextmanager
from pathlib import Path
from struct import pack

UPSTREAM = "3353e6265c6103ae8f437257df86f4077e17bda8"
FILES = {
    "LICENSE": "87ad63f884afba7ccea1ef3dade5e8a0885d172f",
    "src/freefall/__init__.py": "79f783435357fb1c07e73e405e554403d412f04b",
    "src/freefall/types.py": "9e6c76507fab10156f6ad2033996b207f73fa4cb",
    "src/freefall/providers/base.py": "48c63e15f0521ed85f64f1b0bd05d385ded13a90",
    "src/freefall/providers/fake.py": "e57ee5d61885c6b1abbb24f0ecc49ed13897aa8a"
}
MAX_TRANSCRIPT = 2048
POINT = re.compile(r"move ([0-9]{1,4}) ([0-9]{1,4})", re.ASCII)


@contextmanager
def verified_slice(root: Path):
    """Run only reviewed files. In particular do not import the real provider registry."""
    with tempfile.TemporaryDirectory(prefix="pack-freefall-fixture-") as temp:
        isolated = Path(temp)
        for path, expected in FILES.items():
            raw = (root / path).read_bytes()
            digest = hashlib.sha1(b"blob " + str(len(raw)).encode("ascii") + b"\0" + raw).hexdigest()
            if digest != expected:
                raise ValueError(f"Freefall fixture hash mismatch: {path}")
            if path == "LICENSE":
                continue
            destination = isolated / path.removeprefix("src/")
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(raw)
        # Namespace marker only. The upstream registry can load live providers.
        (isolated / "freefall/providers/__init__.py").touch()
        if any(name == "freefall" or name.startswith("freefall.") for name in sys.modules):
            raise RuntimeError("fixture needs a fresh Python process")
        sys.path.insert(0, temp)
        try:
            yield
        finally:
            sys.path.remove(temp)


# Two finite, application-owned canvases. They are not desktop coordinates.
WINDOWS = {
    "compose": ((160, 96), (80, 48)),
    "delivery": ((704, 416), (640, 360)),
}


def fixture_jpeg(width: int, height: int) -> bytes:
    """A synthetic gray window with a titlebar, preview area and one bright button.

    Encode constant 8x8 blocks with baseline JPEG DC differences and EOBs.
    No file, renderer, external codec or desktop capture backend participates.
    The upstream demo uses dimensions alone, not visual recognition.
    """
    def segment(marker: int, data: bytes) -> bytes:
        return bytes((255, marker)) + pack(">H", 2 + len(data)) + data

    def shade(x, y):
        if (width, height) == (160, 96):
            if y < 16:
                return 52
            if 64 <= x < 96 and 40 <= y < 56:
                return 248
            if 8 <= x < 40 and 24 <= y < 80:
                return 145
            return 84
        if y < 40:
            return 184
        if 592 <= x < 688 and 336 <= y < 384:
            return 248
        if 32 <= x < 496 and 64 <= y < 384:
            return 124 if (x // 64 + y // 64) % 2 else 148
        return 48

    # Q(0,0) = 8 so an 8x8 block's quantized DC is simply gray minus 128.
    if (width, height) not in (item[0] for item in WINDOWS.values()):
        raise ValueError("unknown fixture dimensions")
    bits = []
    previous = 0
    for y in range(0, height, 8):
        for x in range(0, width, 8):
            level = shade(x, y) - 128
            delta = level - previous
            previous = level
            size = abs(delta).bit_length()
            bits.append(f"{size:04b}")
            if size:
                amplitude = delta if delta > 0 else delta + (1 << size) - 1
                bits.append(f"{amplitude:0{size}b}")
            bits.append("0")  # end of block; no AC coefficients
    raw = "".join(bits)
    raw += "1" * (-len(raw) % 8)
    payload = bytes(int(raw[i:i + 8], 2) for i in range(0, len(raw), 8))
    dc = bytes((0, 0, 0, 9)) + bytes(12) + bytes(range(9))
    ac = b"\x01" + bytes(16)
    return (
        b"\xff\xd8"
        + segment(219, b"\x00" + bytes([8] * 64))
        + segment(192, pack(">BHHBBBB", 8, height, width, 1, 1, 17, 0))
        + segment(196, b"\x00" + dc + b"\x10" + ac)
        + segment(218, bytes((1, 1, 0, 0, 63, 0)))
        + payload.replace(b"\xff", b"\xff\x00") + b"\xff\xd9"
    )


def preview_point(transcript: str, width: int, height: int) -> tuple[int, int] | None:
    if len(transcript) > MAX_TRANSCRIPT or not transcript.endswith("\n"):
        return None
    candidates = []
    for line in transcript.split("\n"):
        if line == "move" or line.startswith(("move ", "move\t")):
            match = POINT.fullmatch(line)
            if not match:
                return None
            candidates.append(tuple(map(int, match.groups())))
    if len(candidates) != 1:
        return None
    x, y = candidates[0]
    return (x, y) if 0 <= x < width and 0 <= y < height else None


async def from_freefall(width: int, height: int) -> dict:
    from freefall.providers.fake import DEMO_SCRIPT, FakeProvider
    from freefall.types import Frame, Message

    frame = Frame(jpeg=fixture_jpeg(width, height), width=width, height=height, t=0, label="Pack synthetic fixture")
    adapter = FakeProvider("demo", script=DEMO_SCRIPT)
    transcript = ""
    async for delta in adapter.stream([Message("user", "Inspect the synthetic fixture.")], images=(frame,)):
        transcript += delta
        if len(transcript) > MAX_TRANSCRIPT:
            raise ValueError("oversized fixture transcript")
    if len(adapter.calls) != 1 or adapter.calls[0]["images"] != 1:
        raise RuntimeError("Freefall did not receive exactly one fixture")
    point = preview_point(transcript, width, height)
    if point is None:
        raise ValueError("Freefall did not return one in-frame preview point")
    # Do not surface, execute or log the upstream command stream.
    return {"mode": "synthetic-read-only", "provider": adapter.name, "point": list(point), "executed": False}


def self_test(root: Path) -> None:
    def deny_external(event, args):
        if event in {"socket.connect", "socket.bind", "socket.getaddrinfo", "subprocess.Popen",
                     "os.system", "os.exec", "os.spawn", "os.posix_spawn", "ctypes.dlopen"}:
            raise PermissionError("offline fixture: network and external execution are disabled")

    sys.addaudithook(deny_external)
    with verified_slice(root):
        # The real Freefall demo chooses its stock point or falls back to frame center.
        for width, height, point in ((160, 96, [80, 48]), (704, 416, [640, 360])):
            result = asyncio.run(from_freefall(width, height))
            assert result == {"mode": "synthetic-read-only", "provider": "fake:demo",
                              "point": point, "executed": False}
            print(json.dumps({"frame": [width, height], **result}))
        for line in ("click 80 48\n", "type hi\n", "move 160 48\n", "move -1 0\n",
                     "move 1 1\nmove 2 2\n", "move 1 1", "move\t1 1\n", "a" * 2048 + "\n"):
            assert preview_point(line, 160, 96) is None
        assert preview_point('click 5 5\nmove 80 48\ntype ignored\n', 160, 96) == (80, 48)
    print("PASS Freefall upstream fixture -> Pack read-only receipt; no actions dispatched")




# Exact upstream files from UPSTREAM, with the original MIT license.
# No CLI, desktop backend or real model provider is part of this fixture.
FIXTURE_SOURCES = {
    "LICENSE": "MIT License\n\nCopyright (c) 2026 Freefall contributors\n\nPermission is hereby granted, free of charge, to any person obtaining a copy\nof this software and associated documentation files (the \"Software\"), to deal\nin the Software without restriction, including without limitation the rights\nto use, copy, modify, merge, publish, distribute, sublicense, and/or sell\ncopies of the Software, and to permit persons to whom the Software is\nfurnished to do so, subject to the following conditions:\n\nThe above copyright notice and this permission notice shall be included in all\ncopies or substantial portions of the Software.\n\nTHE SOFTWARE IS PROVIDED \"AS IS\", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR\nIMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,\nFITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE\nAUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER\nLIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,\nOUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE\nSOFTWARE.\n",
    "src/freefall/__init__.py": "\"\"\"Freefall: open-source, model-agnostic voice-and-screen computer-use agent for macOS and Windows.\"\"\"\n\n__version__ = \"0.2.0\"\n",
    "src/freefall/types.py": "\"\"\"Shared value types used across providers, deciders, capture and the brain.\n\nKept dependency-free so every module (and every provider adapter) can import it.\n\"\"\"\n\nfrom __future__ import annotations\n\nimport base64\nfrom dataclasses import dataclass, field\nfrom typing import Any, Literal\n\n\n@dataclass\nclass Message:\n    \"\"\"One chat message. `content` is plain text; images travel separately.\"\"\"\n\n    role: Literal[\"system\", \"user\", \"assistant\"]\n    content: str\n\n\n@dataclass\nclass DisplayGeometry:\n    \"\"\"Where a captured display sits in global screen space.\n\n    The main display starts at (0, 0) and Y grows downward. Geometry is in\n    Quartz points on macOS and physical pixels on Windows (scale 1).\n    \"\"\"\n\n    display_id: int\n    x: float\n    y: float\n    width_pt: float\n    height_pt: float\n    scale: float = 2.0  # backing pixels per point (Retina = 2)\n    is_main: bool = True\n\n\n@dataclass\nclass Frame:\n    \"\"\"One captured, downscaled, JPEG-encoded screen frame.\"\"\"\n\n    jpeg: bytes\n    width: int  # screenshot pixel space the model sees (<= 1280 long edge)\n    height: int\n    t: float  # session clock seconds at capture\n    seq: int = 0\n    display: DisplayGeometry | None = None\n    changed: bool = True  # passed the change gate\n    diff: float = 0.0  # change score vs previous kept frame (0..255)\n    label: str = \"\"  # e.g. \"screen 1 of 2 (cursor here)\"\n    meta: dict[str, Any] = field(default_factory=dict)\n\n    @property\n    def mime(self) -> str:\n        return \"image/jpeg\"\n\n    def b64(self) -> str:\n        return base64.b64encode(self.jpeg).decode(\"ascii\")\n\n    def data_url(self) -> str:\n        return f\"data:image/jpeg;base64,{self.b64()}\"\n\n\n@dataclass\nclass ToolSpec:\n    \"\"\"Optional function/tool description. The MVP drives models with the\n    line-command grammar, so most adapters ignore tools.\"\"\"\n\n    name: str\n    description: str\n    parameters: dict[str, Any] = field(default_factory=dict)\n",
    "src/freefall/providers/base.py": "\"\"\"Provider contract shared by every model adapter.\n\nA provider streams plain text. The brain parses complete command lines out of\nthat text while the model is still writing, so adapters must yield text\ndeltas as soon as they arrive and never buffer the whole reply.\n\nAdapter conventions (all providers, including the OpenAI ones):\n\n- Module exposes `create(model: str, config) -> Provider`. `config` is an\n  `freefall.config.Config`; use `config.api_key(vendor)` and\n  `config.base_url(vendor)` instead of reading env vars directly.\n- Set `self.timing` (a `StreamTiming`) at the start of every `stream()` call so\n  the brain can split transport time from inference time. Optional: the brain\n  falls back to first-token time if it is missing.\n- Use httpx directly. No vendor SDKs.\n- Never log or raise with the API key in the message.\n\"\"\"\n\nfrom __future__ import annotations\n\nimport time\nfrom dataclasses import dataclass, field\nfrom typing import AsyncIterator, Protocol, Sequence, runtime_checkable\n\nfrom ..types import Frame, Message, ToolSpec\n\n__all__ = [\n    \"Frame\",\n    \"Message\",\n    \"ToolSpec\",\n    \"Provider\",\n    \"StreamTiming\",\n    \"ProviderError\",\n]\n\n\nclass ProviderError(RuntimeError):\n    \"\"\"Raised for HTTP or protocol errors. The message is scrubbed of\n    configured keys and token shapes (`freefall.redact`) as a backstop;\n    adapters should still never put a key in it.\"\"\"\n\n    def __init__(self, *args: object) -> None:\n        from ..redact import redact\n\n        super().__init__(*(redact(a) if isinstance(a, str) else a for a in args))\n\n\n@dataclass\nclass StreamTiming:\n    \"\"\"Wall-clock marks (time.monotonic seconds) for one streamed request.\"\"\"\n\n    request_start: float = field(default_factory=time.monotonic)\n    headers_at: float | None = None  # response headers received (transport done)\n    first_token_at: float | None = None  # first non-empty text delta\n    done_at: float | None = None\n    input_tokens: int | None = None\n    output_tokens: int | None = None\n\n    def mark_headers(self) -> None:\n        if self.headers_at is None:\n            self.headers_at = time.monotonic()\n\n    def mark_token(self) -> None:\n        if self.first_token_at is None:\n            self.first_token_at = time.monotonic()\n\n    def mark_done(self) -> None:\n        self.done_at = time.monotonic()\n\n\n@runtime_checkable\nclass Provider(Protocol):\n    name: str  # \"openai:gpt-6.1-terra\"\n    supports_images: bool\n    supports_audio_in: bool\n\n    def stream(\n        self,\n        messages: list[Message],\n        *,\n        images: Sequence[Frame] = (),\n        tools: Sequence[ToolSpec] = (),\n        max_tokens: int = 800,\n    ) -> AsyncIterator[str]:\n        \"\"\"Yield text deltas. Implemented as `async def ... yield`.\"\"\"\n        ...\n",
    "src/freefall/providers/fake.py": "\"\"\"Scripted provider for tests and offline demos: streams canned text in\nsmall chunks with optional delays, like a real model.\"\"\"\n\nfrom __future__ import annotations\n\nimport asyncio\nfrom typing import AsyncIterator, Sequence\n\nfrom .base import Frame, Message, StreamTiming, ToolSpec\n\nDEFAULT_SCRIPT = 'open \"Safari\"\\nwait 500\\ndone \"opened Safari (scripted)\"\\n'\n\n\ndef _demo_script(frame: Frame | None = None) -> str:\n    \"\"\"Keep the original demo target when it fits, otherwise use the screenshot center.\"\"\"\n    x, y = 640, 360\n    if frame is not None and (x >= frame.width or y >= frame.height):\n        x, y = frame.width // 2, frame.height // 2\n    return (\n        'say \"This is a dry run. I plan every click and key, and post nothing.\"\\n'\n        f\"move {x} {y}\\n\"\n        f\"click {x} {y}\\n\"\n        'type \"hello from Freefall\"\\n'\n        'done \"dry run finished, nothing was sent to your apps\"\\n'\n    )\n\n\nDEMO_SCRIPT = _demo_script()\nSCRIPTS = {\"demo\": DEMO_SCRIPT}\n\n\nclass FakeProvider:\n    supports_images = True\n    supports_audio_in = False\n\n    def __init__(\n        self,\n        model: str = \"\",\n        script: str | list[str] | None = None,\n        chunk: int = 7,\n        delay_s: float = 0.0,\n        first_token_s: float = 0.0,\n    ):\n        self.model = model or \"scripted\"\n        self.name = f\"fake:{self.model}\"\n        self.scripts = [script] if isinstance(script, str) else list(script or [DEFAULT_SCRIPT])\n        self.chunk = chunk\n        self.delay_s = delay_s\n        self.first_token_s = first_token_s  # simulated prefill: request -> headers and first token\n        self.calls: list[dict] = []\n        self.timing = StreamTiming()\n\n    async def stream(\n        self,\n        messages: list[Message],\n        *,\n        images: Sequence[Frame] = (),\n        tools: Sequence[ToolSpec] = (),\n        max_tokens: int = 800,\n    ) -> AsyncIterator[str]:\n        self.timing = StreamTiming()\n        self.calls.append({\"messages\": messages, \"images\": len(images)})\n        idx = min(len(self.calls) - 1, len(self.scripts) - 1)\n        text = self.scripts[idx]\n        if self.model == \"demo\" and text == DEMO_SCRIPT and images:\n            # The size comes from the last image sent. That is the screenshot\n            # on the demo's first turn; after an inspect it would be the zoom\n            # crop, so the fallback point is the crop's centre, not the screen's.\n            text = _demo_script(images[-1])\n        if self.first_token_s:\n            await asyncio.sleep(self.first_token_s)\n        self.timing.mark_headers()\n        for i in range(0, len(text), self.chunk):\n            if self.delay_s:\n                await asyncio.sleep(self.delay_s)\n            self.timing.mark_token()\n            yield text[i : i + self.chunk]\n        self.timing.mark_done()\n\n\ndef create(model: str, config) -> FakeProvider:\n    \"\"\"`fake:demo` plays the first-run dry run. Offline benchmarks can script replies without code:\n    FREEFALL_FAKE_SCRIPT_FILE names a text file with one reply per turn,\n    separated by a line `---` (the last reply repeats; read when the provider\n    is created, so once per task), FREEFALL_FAKE_TTFT_MS simulates the\n    model's time to first token and FREEFALL_FAKE_CHUNK_MS the gap between\n    streamed chunks.\"\"\"\n    import os\n    from pathlib import Path\n\n    path = os.environ.get(\"FREEFALL_FAKE_SCRIPT_FILE\")\n    raw = \"\"\n    if path:\n        try:\n            raw = Path(path).read_text(encoding=\"utf-8\")\n        except OSError as exc:\n            raise ValueError(f\"FREEFALL_FAKE_SCRIPT_FILE: cannot read {path} ({exc.strerror or exc})\") from exc\n        except UnicodeDecodeError as exc:\n            raise ValueError(f\"FREEFALL_FAKE_SCRIPT_FILE: {path} is not UTF-8 text\") from exc\n    script = [part.strip(\"\\n\") + \"\\n\" for part in raw.split(\"\\n---\\n\")] if raw.strip() else None\n    return FakeProvider(\n        model,\n        SCRIPTS.get(model) or script,\n        delay_s=float(os.environ.get(\"FREEFALL_FAKE_CHUNK_MS\") or 0) / 1000,\n        first_token_s=float(os.environ.get(\"FREEFALL_FAKE_TTFT_MS\") or 0) / 1000,\n    )\n"
}


def request_arguments(argv: list[str]) -> tuple[str, str] | None:
    if not argv:
        # Preserve the no-argument packaging smoke path from #146.
        return None
    if not (len(argv) == 4 and argv[0] == "--window" and argv[1] in WINDOWS
            and argv[2] == "--request" and re.fullmatch("[0-9a-f]{32}", argv[3], re.ASCII)):
        raise SystemExit(2)
    return argv[1], argv[3]


def trial_receipt() -> None:
    if not sys.flags.isolated or not sys.flags.no_site:
        raise SystemExit(2)
    request = request_arguments(sys.argv[1:])

    def deny_external(event, args):
        if event in {"socket.connect", "socket.bind", "socket.getaddrinfo",
                     "subprocess.Popen", "os.system", "os.exec", "os.spawn",
                     "os.posix_spawn", "ctypes.dlopen"}:
            raise PermissionError("fixture cannot use network or start programs")

    sys.addaudithook(deny_external)
    with tempfile.TemporaryDirectory(prefix="pack-bundled-fixture-") as temp:
        root = Path(temp)
        for relative, source in FIXTURE_SOURCES.items():
            destination = root / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(source.encode("utf-8"))
        with verified_slice(root):
            window = request[0] if request else "compose"
            size, expected = WINDOWS[window]
            result = asyncio.run(from_freefall(*size))
            if result["point"] != list(expected):
                raise ValueError("unexpected demo position")
            if request:
                result = {"version": 1, "window": window, "request": request[1], "frame": list(size), **result}
            print(json.dumps(result, separators=(",", ":")))


if __name__ == "__main__":
    trial_receipt()
