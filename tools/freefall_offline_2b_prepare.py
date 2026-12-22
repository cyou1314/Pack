#!/usr/bin/env python3
"""Approved-run preparation only. Downloads pinned public assets; no inference."""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import sys
import tarfile
from urllib.parse import urlsplit
from urllib.request import (Request, ProxyHandler, HTTPRedirectHandler, build_opener)

from freefall_provider_mock_gate import git_blob, validate_sources
from freefall_offline_2b_diagnostics import precreate_v2_root, require_layout

HERE = Path(__file__).resolve().parent
PINS = json.loads((HERE / "freefall-offline-2b-pins.json").read_bytes())
CLOUD_LIMIT = 3_600_000_000  # model+runtime only; base image and PyPI are separate pinned assets
UNPACK_LIMIT = 4_500_000_000
GB = 1_000_000_000


def need(ok, code):
    if not ok:
        raise RuntimeError(code)


def permitted(url):
    info = urlsplit(url)
    hostname = info.hostname or ""
    cdn = hostname.endswith(".r2.cloudflarestorage.com")
    return (info.scheme == "https" and info.port in (None, 443)
            and info.username is None and info.password is None and not info.fragment
            and (cdn or hostname in {"github.com", "release-assets.githubusercontent.com",
                                     "objects.githubusercontent.com", "registry.ollama.ai",
                                     "registry.ollama.com", "ollama.com", "storage.googleapis.com"}))


class StrictRedirect(HTTPRedirectHandler):
    max_redirections = 3
    max_repeats = 1

    def redirect_request(self, req, fp, code, message, headers, newurl):
        need(permitted(newurl), "unapproved-download-redirect")
        return super().redirect_request(req, fp, code, message, headers, newurl)


def fetch(asset, output):
    url = asset["url"]
    expected = asset["bytes"]
    need(permitted(url) and 0 < expected < CLOUD_LIMIT, "unapproved-asset")
    opener = build_opener(ProxyHandler({}), StrictRedirect())
    request = Request(url, headers={"Accept-Encoding": "identity"})
    digest = hashlib.sha256()
    with opener.open(request, timeout=45) as stream, output.open("xb") as target:
        need(stream.status == 200, "asset-download-status")
        declared = stream.headers.get("Content-Length")
        need(declared is None or int(declared) == expected, "asset-download-length")
        need(stream.headers.get("Content-Encoding") in (None, "identity"), "asset-encoding")
        total = 0
        while True:
            block = stream.read(min(1024 * 1024, expected - total + 1))
            if not block:
                break
            total += len(block)
            need(total <= expected, "asset-too-large")
            target.write(block)
            digest.update(block)
    need(total == expected and digest.hexdigest() == asset["sha256"], "asset-integrity")


def unpack_verified_runtime(archive, target):
    # zstd runs only on the verified official archive in this preparation
    # phase. The runtime executable itself is launched only in the container.
    sys.stdout.flush()
    with subprocess.Popen(["zstd", "-dc", str(archive)], stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL) as decompressor:
        try:
            with tarfile.open(fileobj=decompressor.stdout, mode="r|", errorlevel=2) as package:
                written = 0
                seen = set()
                for member in package:
                    relative = PurePosixPath(member.name)
                    if relative == PurePosixPath(".") and member.isdir():
                        continue
                    need(not relative.is_absolute() and ".." not in relative.parts and relative.parts,
                         "archive-path")
                    # Only distributed CPU program and libraries. Skip optional
                    # GPU directories and any unrelated packaging artefacts.
                    if relative.parts[0] not in {"bin", "lib"}:
                        continue
                    if len(relative.parts) >= 3 and relative.parts[0:2] == ("lib", "ollama"):
                        if relative.parts[2].lower().startswith(("cuda", "rocm", "vulkan", "hip")):
                            continue
                    name = str(relative)
                    need(name not in seen, "duplicate-runtime-entry")
                    seen.add(name)
                    need(member.isdir() or member.isfile() or member.issym() or member.islnk(),
                         "nonregular-runtime-entry")
                    written += member.size
                    need(written <= UNPACK_LIMIT, "runtime-unpacked-limit")
                    package.extract(member, path=target, filter="data")
            need(decompressor.wait(timeout=30) == 0, "runtime-decompression")
        finally:
            if decompressor.poll() is None:
                decompressor.kill()
                decompressor.wait()
    binary = target / "bin/ollama"
    need(binary.is_file() and not binary.is_symlink(), "missing-approved-runtime")
    # Runtime/data are bind-mounted read-only later. Remove package permission
    # variations so the non-root container user can read executable resources.
    for file in target.rglob("*"):
        if file.is_symlink():
            need(file.resolve(strict=True).is_relative_to(target), "runtime-symlink")
        elif file.is_dir():
            file.chmod(0o755)
        else:
            file.chmod(0o555 if file == binary or (file.stat().st_mode & 0o111) else 0o444)


def prepare(upstream, stage):
    files, _ = validate_sources(upstream)
    lock = (upstream / "scripts/brain-lock.txt").read_bytes()
    need(git_blob(lock) == "5d916f7f048e4d2922236dec442b80744c8f7f09", "wrong-lock")
    lines = lock.splitlines(keepends=True)
    start = next(i for i, line in enumerate(lines) if line.startswith(b"pillow==13.0.0 "))
    end = next(i for i in range(start + 1, len(lines)) if not lines[i].startswith(b" "))
    need(b"".join(lines[start:end]) == (HERE / "freefall-offline-2b-pillow.lock").read_bytes(),
         "pillow-lock-mismatch")

    sizes = {digest: size for _, digest, size in PINS["manifest_items"]}
    need(sum(sizes.values()) + PINS["linux"]["bytes"] + PINS["manifest"]["bytes"] <= CLOUD_LIMIT,
         "declared-download-limit")
    need(stage.parent.exists() and shutil.disk_usage(stage.parent).free >= 10 * GB, "disk-headroom")
    stage.mkdir(mode=0o755, exist_ok=False)
    program = stage / "program"
    runtime = stage / "runtime"
    models = stage / "models"
    for directory in (program, runtime, models):
        directory.mkdir(mode=0o755)
    for relative, data in files.items():
        out = program / "upstream" / relative.removeprefix("src/")
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_bytes(data)
        out.chmod(0o444)
    for filename in ("freefall_offline_2b_probe.py", "freefall_offline_2b_diagnostics.py",
                     "freefall-offline-2b-pins.json"):
        path = program / filename
        shutil.copyfile(HERE / filename, path)
        path.chmod(0o444)

    precreate_v2_root(models)
    tag = models / "manifests/registry.ollama.ai/library/qwen3-vl/2b"
    tag.parent.mkdir(parents=True)
    fetch(PINS["manifest"], tag)
    manifest = json.loads(tag.read_bytes())
    items = [[item["mediaType"], item["digest"], item["size"]]
             for item in [manifest["config"], *manifest["layers"]]]
    need(items == PINS["manifest_items"], "model-manifest-drift")
    blobs = models / "blobs"
    blobs.mkdir()
    for digest, size in sizes.items():
        kind, value = digest.split(":", 1)
        need(kind == "sha256" and len(value) == 64 and all(c in "0123456789abcdef" for c in value),
             "invalid-model-digest")
        target = blobs / ("sha256-" + value)
        fetch({"url": "https://registry.ollama.ai/v2/library/qwen3-vl/blobs/" + digest,
               "bytes": size, "sha256": value}, target)
        target.chmod(0o444)
    tag.chmod(0o444)
    require_layout(models, set(sizes))
    archive = stage / "ollama.tar.zst"
    fetch(PINS["linux"], archive)
    unpack_verified_runtime(archive, runtime)
    with (runtime / "bin/ollama").open("rb") as binary:
        measurement = hashlib.file_digest(binary, "sha256").hexdigest()
    identity = program / "ollama-binary.sha256"
    identity.write_text(measurement + "\n", encoding="ascii")
    identity.chmod(0o444)
    archive.unlink()
    need(shutil.disk_usage(stage).free >= 2 * GB, "remaining-disk-budget")
    print("PASS preparation only: pinned manifest, four unique blobs, legacy and empty v2 roots, exact archive and source locks")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("upstream", type=Path)
    parser.add_argument("stage", type=Path)
    args = parser.parse_args()
    try:
        prepare(args.upstream.resolve(strict=True), args.stage.resolve())
    except Exception as error:
        # No signed CDN URL, proxy diagnostics, raw body or local path in logs.
        code = str(error) if type(error) is RuntimeError and str(error).replace("-", "").isalnum() else type(error).__name__
        print("FAIL preparation: " + code, file=sys.stderr)
        raise SystemExit(1) from None


if __name__ == "__main__":
    main()
