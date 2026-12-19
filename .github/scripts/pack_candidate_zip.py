#!/usr/bin/env python3
"""CI-only full candidate ZIP receipt. Never publish the archive or launch the trial."""
import hashlib
import json
import os
from pathlib import Path
import platform
import stat
import subprocess
import sys
import zipfile

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parents[1] / "installer")]
import build_trial_candidate as build
import pack_doctor_recheck as doctor
from pack_listener_audit import AuditError

require = doctor.require
BASE = "0f427175a6b6780d1e3fdf106a34785d547b30df"
REVISION = "6449c684018670f37af826a3ce9eec8124f20bd8"


def sha(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def inventory(root, stage, reference=None):
    """Portable identity: compact ASCII JSON of sorted [relative path, mode, value].
    Mode includes POSIX type bits. Value is SHA-256, raw link text, or null for a
    directory. Timestamps, ownership, absolute build paths and inodes are excluded.
    """
    runtime = root / "PythonRuntime"
    entry = root / doctor.ENTRY
    require(entry.is_file() and not entry.is_symlink() and os.access(entry, os.X_OK)
            and stat.S_IMODE(entry.stat().st_mode) == 0o755, "ENTRY_NOT_EXECUTABLE")
    require((root / doctor.PY).resolve(strict=True) == root / doctor.PY
            and os.access(root / doctor.PY, os.X_OK), "BAD_INTERPRETER")
    rows = {}
    links = readonly = 0
    for rel, (_, mode, _, _, value) in doctor.snapshot(root).items():
        path = root / rel
        if stat.S_ISLNK(mode):
            value = os.readlink(path)
            require(path.is_relative_to(runtime) and not os.path.isabs(value)
                    and path.resolve(strict=True).is_relative_to(runtime), "BAD_RUNTIME_LINK")
            links += 1
        else:
            if path.is_relative_to(runtime):
                require(not mode & 0o222, "WRITABLE_RUNTIME_MEMBER")
                readonly += 1
            if stat.S_ISREG(mode):
                value = value.hex()
        rows[rel.as_posix()] = (mode, value)
    require(links > 0 and readonly > 1, "EMPTY_RUNTIME")
    if reference is not None:
        require(rows.keys() == reference.keys(), "PATH_SET_CHANGED")
        require(all(rows[p][0] == reference[p][0] for p in rows), "POSIX_MODE_CHANGED")
        require(rows == reference, "CONTENT_OR_LINK_CHANGED")
    encoded = json.dumps([[p, *rows[p]] for p in sorted(rows)], ensure_ascii=True,
                         separators=(",", ":")).encode("ascii")
    digest = hashlib.sha256(encoded).hexdigest()
    print("CANDIDATE_TREE", stage, "sha256", digest, "entries", len(rows),
          "command_mode=0755", "relative_links", links, "readonly_runtime", readonly, flush=True)
    return rows, digest


def ditto(*args):
    subprocess.run(["/usr/bin/sandbox-exec", "-p", "(version 1) (allow default) (deny network*)",
                    "/usr/bin/ditto", *args], check=True, timeout=120)


def inspect_zip(path, parent, rows):
    with zipfile.ZipFile(path, metadata_encoding="utf-8") as archive:
        require(archive.testzip() is None, "ZIP_CRC")
        names = archive.namelist()
        require(len(names) == len(set(names)) and all(
            name.startswith((parent + "/", "__MACOSX/")) and ".." not in name.split("/")
            for name in names), "ZIP_LAYOUT")
        require(archive.getinfo(parent + "/" + doctor.ENTRY).external_attr >> 16 & 0o111,
                "ZIP_COMMAND_MODE")
        for name, (mode, value) in rows.items():
            if not stat.S_ISLNK(mode):
                continue
            record = archive.getinfo(parent + "/" + name)
            require(stat.S_ISLNK(record.external_attr >> 16)
                    and archive.read(record) == os.fsencode(value), "ZIP_LINK_MISMATCH")


def main(source, original):
    require(sys.platform == "darwin" and platform.machine() == "arm64", "NOT_MAC_ARM64")
    work = original.parent
    require(source.parent.parent == work and source.name == "Pack 内测", "WRONG_CI_SOURCE")
    require((source / "Hub/SOURCE-REVISION").read_text().strip() == REVISION == build.REVISION,
            "WRONG_TRIAL_REVISION")
    receipt = build.trial.verify(original, build.ARTIFACT_SHA, REVISION, build.RUN, build.ATTEMPT)
    require(receipt["kit_sha256"] == build.KIT_SHA, "WRONG_KIT")
    require(sha(source / "Pack.app.zip") == receipt["files"]["Pack.app.zip"], "APP_MISMATCH")
    require(sha(source / "trial-launch.py") == sha(build.LAUNCHER), "LAUNCHER_MISMATCH")
    rows, identity = inventory(source, "assembled")
    archive = work / "Pack-Internal-ARM64.zip"
    unpack = work / "解压 副本"
    moved = work / "另一个 目录" / "已搬迁 Pack 试用"
    require(not any(os.path.lexists(p) for p in (archive, unpack, moved.parent)), "DIRTY_STAGE")

    ditto("-c", "-k", "--sequesterRsrc", "--keepParent", source, archive)
    inspect_zip(archive, source.name, rows)
    archive_sha = sha(archive)
    print("DITTO_ARCHIVE_CRC_PASS bytes", archive.stat().st_size, "sha256", archive_sha, flush=True)
    source.parent.rename(work / "原路径 已退役")
    require(not os.path.lexists(source), "BUILD_PATH_STILL_PRESENT")
    ditto("-x", "-k", archive, unpack)
    extracted = unpack / source.name
    inventory(extracted, "extracted", rows)
    moved.parent.mkdir(mode=0o700)
    extracted.rename(moved)
    require(not os.path.lexists(extracted) and not os.path.lexists(source), "OLD_PATH_STILL_PRESENT")
    inventory(moved, "relocated", rows)

    # Reuse the tested, empty-environment outbound fence and its negative controls.
    # --check also forbids bind. --doctor requires local bind for port readiness.
    doctor.verify_fence(moved)
    profile = doctor.PROFILE
    try:
        doctor.PROFILE = profile + "\n(deny network*)\n"
        checked = doctor.run_fenced(moved, "zip-check", [moved / doctor.ENTRY, "--check"])
    finally:
        doctor.PROFILE = profile
    require(checked.returncode == 0 and not checked.stderr
            and checked.stdout.splitlines() == ["试用包校验通过。"], "CHECK_FAILED")
    print("ZIP_REAL_ENTRY_CHECK_PASS no_trial_state=1", flush=True)
    doctor.check(moved, "zip-doctor")
    inventory(moved, "after-diagnostics", rows)
    require(sha(archive) == archive_sha, "ARCHIVE_CHANGED")
    evidence = {
        "candidate_base": BASE, "trial_revision": REVISION, "artifact_id": 17214277869,
        "original_artifact_sha256": receipt["artifact_sha256"], "kit_sha256": build.KIT_SHA,
        "app_zip_sha256": sha(moved / "Pack.app.zip"), "runtime_archive_sha256": build.RUNTIME_SHA,
        "launcher_blob": doctor.LAUNCHER_BLOB, "launcher_sha256": sha(moved / "trial-launch.py"),
        "command_sha256": sha(moved / doctor.ENTRY), "manifest_sha256": sha(moved / "SHA256SUMS"),
        "tree_sha256": identity, "zip_sha256": archive_sha, "zip_bytes": archive.stat().st_size,
        "scope": "temporary internal archive, local digests only, no distribution signature",
    }
    print("ZIP_RECEIPT", json.dumps(evidence, sort_keys=True, separators=(",", ":")))
    print("ZIP_ROUNDTRIP_PASS check=PASS doctor=PRELOADED/READY original_paths_absent=1 upload=0")


if __name__ == "__main__":
    try:
        main(*(Path(p).resolve(strict=True) for p in sys.argv[1:]))
    except (AuditError, OSError, subprocess.SubprocessError, zipfile.BadZipFile, KeyError) as error:
        import traceback
        location = traceback.extract_tb(error.__traceback__)[-1]
        print("ZIP_STOP", str(error) if isinstance(error, AuditError) else type(error).__name__,
              location.name, location.lineno)
        raise SystemExit(1) from None
