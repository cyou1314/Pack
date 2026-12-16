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


def fixture_jpeg(width: int, height: int) -> bytes:
    """A solid gray synthetic baseline-JPEG. No files, window or device are read."""
    def segment(marker: int, data: bytes) -> bytes:
        return bytes((255, marker)) + pack(">H", 2 + len(data)) + data

    blocks = ((width + 7) // 8) * ((height + 7) // 8)
    whole, partial = divmod(blocks * 2, 8)
    payload = bytes(whole) + (bytes(((1 << (8 - partial)) - 1,)) if partial else b"")
    huff = b"\x01" + bytes(16)
    return (
        b"\xff\xd8"
        + segment(219, b"\x00" + bytes([1] * 64))
        + segment(192, pack(">BHHBBBB", 8, height, width, 1, 1, 17, 0))
        + segment(196, b"\x00" + huff + b"\x10" + huff)
        + segment(218, bytes((1, 1, 0, 0, 63, 0)))
        + payload + b"\xff\xd9"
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


if __name__ == "__main__":
    if len(sys.argv) != 2 or sys.flags.optimize:
        raise SystemExit("usage: python3 -I tools/freefall_fixture_bridge.py <pinned upstream checkout>")
    self_test(Path(sys.argv[1]).resolve(strict=True))
