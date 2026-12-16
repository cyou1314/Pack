#!/usr/bin/env python3
"""Pair a downloaded Actions artifact with trusted release metadata, without extracting it."""
import argparse
import hashlib
import io
import json
from pathlib import Path
import plistlib
import re
import stat
import struct
import sys
from xml.parsers.expat import ExpatError
import zipfile
import zlib


KIT = "Pack-First-Run"
FILES = {
    "Pack.app.zip", "SOURCE.txt", "ACCEPTANCE.md", "Start-Pack-Trial.command",
    "trial-launch.py", "trial-upgrade.py", "Hub/hub.py", "Hub/collaboration_policy.py",
    "Hub/collaboration_store.py", "Hub/collaboration_task_adapter.py", "Hub/room_team.py",
    "Hub/workspace_snapshot.py", "Hub/workspace_presence.py", "Hub/mac-trial.py", "Hub/requirements-trial.lock",
    "Hub/wheelhouse.zip", "Hub/SOURCE-REVISION",
}
# These known and already accepted pins predate the 17-file presence kit.
# An omitted presence module does not cause fall-back for a new commit.
LEGACY_16 = frozenset({
    "3d9881984f6cb2861af56fdc011ad4ce325a1245",
    "b1ad42a53d39be60376168c580c77c1fbb933f5f",
    "b5aa4c363cdada7558ab8826d0a486fe69146cd5",
    "32a9e3280637b095b3059eeee357f894a85df4e7",
    "b727bde54a556081b099553ad833607763f48edc",
})
PRESENCE_FILE = "Hub/workspace_presence.py"
MAX_BYTES = 128 * 1024 * 1024


class InvalidTrial(ValueError):
    pass


def require(condition, reason):
    if not condition:
        raise InvalidTrial(reason)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def files_in(archive):
    """Reject ambiguous or unexpected paths before selecting any member by name."""
    entries = archive.infolist()
    require(len(entries) <= 1024 and sum(x.file_size for x in entries) <= MAX_BYTES,
            "ZIP 文件数量或展开大小超限")
    seen, files = set(), set()
    for item in entries:
        name = item.filename
        path = name.removesuffix("/")
        require(name == item.orig_filename and "\\" not in path
                and not {"", ".", ".."}.intersection(path.split("/"))
                and path.casefold() not in seen, "ZIP 路径有歧义或重复")
        seen.add(path.casefold())
        kind = stat.S_IFMT(item.external_attr >> 16)
        require(kind in (0, stat.S_IFDIR if item.is_dir() else stat.S_IFREG)
                and not item.flag_bits & 1, "不接受链接、特殊文件或加密 ZIP")
        if not item.is_dir():
            files.add(name)
    return files


def checked_files(archive, prefix, expected):
    require(files_in(archive) == {prefix + name for name in expected | {"SHA256SUMS"}},
            "文件目录与试用包不符")
    manifest = archive.getinfo(prefix + "SHA256SUMS")
    require(manifest.file_size <= 16384, "校验清单超限")
    hashes = {}
    for line in archive.read(manifest).decode("ascii").splitlines():
        digest, separator, name = line.partition("  ")
        require(separator and name in expected and name not in hashes
                and re.fullmatch("[0-9a-f]{64}", digest), "校验清单不完整或重复")
        with archive.open(prefix + name) as handle:
            actual = hashlib.file_digest(handle, "sha256").hexdigest()
        require(actual == digest, f"包内校验失败：{name}")
        hashes[name] = digest
    require(hashes.keys() == expected, "校验清单有遗漏")
    return hashes


def arm64_macos_minimum(stream, file_size):
    """Read the current trial executable's build declaration, not its code."""
    header = stream.read(32)
    require(len(header) == 32, "arm64 试用程序头不完整")
    magic, cpu, subtype, kind, count, size, _, _ = struct.unpack("<8I", header)
    # Thin little-endian arm64 (not arm64e) MH_EXECUTE.
    require((magic, cpu, subtype & 0xffffff, kind) == (0xfeedfacf, 0x0100000c, 0, 2),
            "不是当前 arm64 试用程序")
    require(1 <= count <= 1024 and count * 8 <= size <= 1 << 20
            and size % 8 == 0 and 32 + size < file_size, "App 加载命令数量或长度不符")
    commands = stream.read(size)
    require(len(commands) == size, "App 加载命令不完整")
    offset, minimum = 0, None
    for _ in range(count):
        require(size - offset >= 8, "App 加载命令不完整")
        command, length = struct.unpack_from("<2I", commands, offset)
        require(8 <= length <= size - offset and length % 8 == 0, "App 加载命令长度不符")
        if command == 0x32:  # LC_BUILD_VERSION
            require(minimum is None and length >= 24, "App 构建版本声明重复或损坏")
            platform, minimum_os, _, tools = struct.unpack_from("<4I", commands, offset + 8)
            require(length == 24 + 8 * tools, "App 构建版本工具表长度不符")
            require(platform == 1 and minimum_os >> 16 > 0, "App 构建版本不是有效的 macOS 声明")
            minimum = minimum_os >> 16, (minimum_os >> 8) & 255, minimum_os & 255
        # Current arm64 trials use LC_BUILD_VERSION exclusively; do not pick
        # one of multiple or contradictory platform declarations.
        require(command not in (0x24, 0x25, 0x2f, 0x30), "不接受旧式或冲突的 App 系统版本声明")
        offset += length
    require(offset == size and minimum is not None, "App 缺少完整的 macOS 构建版本声明")
    return minimum


def app_minimum(app, commit):
    contents = "Pack.app/Contents/"
    files = files_in(app)
    require(all(name.startswith(contents) for name in files), "App 目录不符")
    plist = app.getinfo(contents + "Info.plist")
    require(plist.file_size <= 65536, "App 元数据超限")
    try:
        info = plistlib.loads(app.read(plist))
    except (ValueError, TypeError, plistlib.InvalidFileException, ExpatError, OverflowError, RecursionError) as exc:
        raise InvalidTrial("App 元数据无法读取") from exc
    require(isinstance(info, dict) and info.get("CFBundleIdentifier") == "com.cyou.pack.trial"
            and info.get("CFBundleExecutable") == "PackApp"
            and info.get("PackTrialRevision") == commit, "试用 App 身份或提交不符")
    minimum = info.get("LSMinimumSystemVersion")
    require(isinstance(minimum, str) and re.fullmatch(r"[0-9]{1,3}(\.[0-9]{1,3}){1,2}", minimum),
            "App 缺少最低系统版本")
    binary = app.getinfo(contents + "MacOS/PackApp")
    require(binary.external_attr >> 16 & 0o111, "arm64 试用程序不可执行")
    version = tuple(map(int, minimum.split(".")))
    with app.open(binary) as handle:
        actual = arm64_macos_minimum(handle, binary.file_size)
    require(actual == version + (0,) * (3 - len(version)), "App 二进制最低 macOS 与 plist 不一致")
    return minimum


def verify(path, digest, commit, run, attempt):
    require(re.fullmatch("[0-9a-f]{40}", commit) and run > 0 and attempt > 0,
            "请提供完整提交、运行编号及尝试次数")
    expected = digest.removeprefix("sha256:")
    require(re.fullmatch("[0-9a-f]{64}", expected), "需要 GitHub 外层产物的 SHA-256")
    require(path.is_file() and not path.is_symlink(), "需要下载的原始 ZIP 文件")
    with path.open("rb") as stream:
        data = stream.read(MAX_BYTES + 1)
    require(len(data) <= MAX_BYTES, "试用包超过大小上限")
    # The artifact itself must not supply its own trust anchor. Check the exact
    # bytes that we then parse, not a second open of the input path.
    actual = sha(data)
    require(actual == expected, "外层 SHA-256 不符，请核对下载的原始产物")
    with zipfile.ZipFile(io.BytesIO(data)) as outer:
        outer_hashes = checked_files(outer, "", {KIT + ".zip"})
        kit_bytes = outer.read(KIT + ".zip")
    prefix = KIT + "/"
    with zipfile.ZipFile(io.BytesIO(kit_bytes)) as kit:
        expected_kit = FILES - {PRESENCE_FILE} if commit in LEGACY_16 else FILES
        hashes = checked_files(kit, prefix, expected_kit)
        require(kit.getinfo(prefix + "Start-Pack-Trial.command").external_attr >> 16 & 0o111,
                "试用启动器不可执行")
        require(kit.read(prefix + "Hub/SOURCE-REVISION") == (commit + "\n").encode(),
                "Hub 提交不符")
        with zipfile.ZipFile(io.BytesIO(kit.read(prefix + "Pack.app.zip"))) as app:
            minimum = app_minimum(app, commit)
        source = (f"Pack app commit: {commit}\nHub source commit: {commit}\n"
                  f"Actions run: {run} (attempt {attempt})\nArchitecture: arm64\n"
                  f"Minimum macOS: {minimum}\nSignature: ad-hoc development signature\n"
                  "Hub dependencies: bundled wheels for CPython 3.12 and Apple silicon\n")
        require(kit.read(prefix + "SOURCE.txt") == source.encode(),
                "SOURCE.txt 与预期提交、运行、尝试次数或试用配置不符")
    return {"kind": "pack-first-try", "commit": commit, "run_id": run, "attempt": attempt,
            "bytes": len(data), "artifact_sha256": actual, "kit_sha256": outer_hashes[KIT + ".zip"],
            "files": hashes, "architecture": "arm64", "minimum_macos": minimum,
            "python": "3.12", "signature_verified": False, "release_verified": False}


def main():
    parser = argparse.ArgumentParser(description="离线核对 Pack 试用包，不解压或运行包内程序。")
    parser.add_argument("archive", type=Path, help="从 GitHub Actions 下载的原始外层 ZIP")
    parser.add_argument("--sha256", required=True, help="GitHub 产物摘要（不是包内 SHA256SUMS）")
    parser.add_argument("--commit", required=True, help="CI 的 40 位提交编号")
    parser.add_argument("--run", required=True, type=int, help="Actions 运行编号")
    parser.add_argument("--attempt", required=True, type=int, help="本次运行的尝试次数")
    parser.add_argument("--json", action="store_true", help="输出可保存的 JSON 文件校验记录")
    args = parser.parse_args()
    try:
        receipt = verify(args.archive, args.sha256, args.commit, args.run, args.attempt)
    except InvalidTrial as exc:
        parser.exit(1, f"校验失败：{exc}\n")
    except (OSError, ValueError, KeyError, RuntimeError, EOFError, zipfile.BadZipFile, zlib.error):
        parser.exit(1, "校验失败：ZIP 或必要元数据损坏，无法核对。\n")
    if args.json:
        print(json.dumps(receipt, indent=2, sort_keys=True))
    else:
        print(f"Pack 试用包配对通过：{args.commit}\n"
              f"Actions #{args.run} / 第 {args.attempt} 次 · Apple 芯片 · "
              f"macOS {receipt['minimum_macos']}+ · Python 3.12\n"
              f"外层 ZIP SHA-256：{receipt['artifact_sha256']}\n"
              f"内层 ZIP SHA-256：{receipt['kit_sha256']}\n"
              f"已核对 {len(receipt['files'])} 个文件。仅核对字节与来源标记，不验证 Apple 签名或正式发布。")


if __name__ == "__main__":
    main()
