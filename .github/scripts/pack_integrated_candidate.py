#!/usr/bin/env python3
"""Single-run acceptance of the 9137cea8 candidate. No historical receipt is inherited."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import pack_local_rebuild as local
import pack_candidate_zip as kit
from pack_candidate_zip import AuditError, build, doctor, require, sha

BASE = "e3e53026722c04a9dd32b937fbe645c11d4af358"
TREE = "9137cea894b7922db63e52e21be1af6fbbb7bbebcbbe85de26aafe71114e63da"


def exact(root, stage, reference=None):
    rows, digest = kit.inventory(root, stage, reference)
    require(digest == TREE, "NEW_CANDIDATE_TREE_MISMATCH")
    return rows


def assemble(work, source):
    # Only the local builder and its canary; no historical comparison or second build.
    artifact, runtime = work / "trial.zip", work / "CPython 预备.tar.gz"
    source.parent.mkdir(mode=0o700)
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        probe.listen(1)
        subprocess.run(["/usr/bin/sandbox-exec", "-p", local.FENCE, sys.executable, "-I", "-B",
                        local.__file__, "--inside", str(probe.getsockname()[1])],
                       cwd=source.parent, timeout=180, check=True)
    subprocess.run([sys.executable, "-I", "-B", local.__file__, "--cli", artifact, runtime, source],
                   cwd=source.parent, timeout=180, check=True)
    require(sha(artifact) == build.ARTIFACT_SHA and sha(runtime) == build.RUNTIME_SHA, "INPUT_CHANGED")
    rows = exact(source, "assembled")
    local.check_input_files(source, runtime, rows)
    print("INTEGRATED_BUILD_PASS", TREE, "local_inputs=1 curl_exec=denied", flush=True)


def relocate(work, source, moved, archive):
    # Compare the actual ZIP to the assembled tree. No permission or link repair.
    unpack = work / "解压 副本"
    require(not any(os.path.lexists(p) for p in (archive, unpack, moved.parent)), "DIRTY_STAGE")
    rows = exact(source, "before-zip")
    kit.ditto("-c", "-k", "--sequesterRsrc", "--keepParent", source, archive)
    kit.inspect_zip(archive, source.name, rows)
    digest = sha(archive)
    (work / "archive.sha256").write_text(digest + "\n", encoding="ascii")
    print("DITTO_ARCHIVE_CRC_PASS", archive.stat().st_size, digest, flush=True)
    source.parent.rename(work / "装配目录 已退役")
    require(not os.path.lexists(source), "BUILD_PATH_STILL_PRESENT")
    kit.ditto("-x", "-k", archive, unpack)
    extracted = unpack / source.name
    exact(extracted, "extracted", rows)
    moved.parent.mkdir(mode=0o700)
    extracted.rename(moved)
    require(not os.path.lexists(extracted) and not os.path.lexists(source), "OLD_PATH_STILL_PRESENT")
    exact(moved, "relocated", rows)
    # The separate doctor process keeps its bind permission. This --check has none.
    doctor.PROFILE += "\n(deny network*)\n"
    result = doctor.run_fenced(moved, "zip-check", [moved / doctor.ENTRY, "--check"])
    require(result.returncode == 0 and not result.stderr
            and result.stdout.splitlines() == ["试用包校验通过。"], "ZIP_CHECK_FAILED")
    print("INTEGRATED_ZIP_PASS check=PASS original_paths_absent=1 no_trial_state=1")


def receipt(work, moved, archive):
    exact(moved, "after-warm-hub")
    digest = sha(archive)
    require(digest == (work / "archive.sha256").read_text().strip(), "ARCHIVE_CHANGED")
    data = {
        "base": BASE, "tree_sha256": TREE, "trial_revision": build.REVISION,
        "original_artifact_sha256": build.ARTIFACT_SHA, "kit_sha256": build.KIT_SHA,
        "runtime_archive_sha256": build.RUNTIME_SHA, "app_zip_sha256": sha(moved / "Pack.app.zip"),
        "launcher_sha256": sha(moved / "trial-launch.py"), "command_sha256": sha(moved / doctor.ENTRY),
        "manifest_sha256": sha(moved / "SHA256SUMS"), "zip_sha256": digest,
        "zip_bytes": archive.stat().st_size,
        "scope": "CI only, no Finder, App, first-run provisioning, accounts, release or upload",
    }
    print("INTEGRATED_RECEIPT", json.dumps(data, sort_keys=True, separators=(",", ":")))


def main(stage, work):
    source = work / "离线 构建一" / "Pack 内测"
    moved = work / "另一个 目录" / "已搬迁 Pack 试用"
    archive = work / "Pack-Internal-ARM64.zip"
    if stage == "assemble":
        assemble(work, source)
    elif stage == "zip":
        relocate(work, source, moved, archive)
    elif stage == "doctor":
        doctor.main(moved)
        exact(moved, "after-doctor")
    elif stage == "receipt":
        receipt(work, moved, archive)
    else:
        raise SystemExit("UNKNOWN_STAGE")


if __name__ == "__main__":
    try:
        main(sys.argv[1], Path(sys.argv[2]).resolve(strict=True))
    except (AuditError, OSError, subprocess.SubprocessError, zipfile.BadZipFile, KeyError) as error:
        import traceback
        location = traceback.extract_tb(error.__traceback__)[-1]
        reason = str(error) if isinstance(error, AuditError) else type(error).__name__
        print("INTEGRATED_STOP", sys.argv[1], reason, location.name, location.lineno, flush=True)
        raise SystemExit(1) from None
