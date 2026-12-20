"""Compare detached Pack handoff records. Never sign, mount or authorize."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys


def need(condition, reason):
    if not condition:
        raise ValueError(reason)


def token(value, pattern, reason):
    need(isinstance(value, str) and re.fullmatch(pattern, value), reason)
    return value


def unique(pairs):
    result = dict(pairs)
    need(len(result) == len(pairs), "duplicate_field")
    return result


def read(path, pin=None):
    """Only fixed names from the caller. No paths or URLs from a document."""
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as f:
        info = os.fstat(f.fileno())
        need(stat.S_ISREG(info.st_mode) and info.st_size > 0, "invalid_file")
        if pin is None:
            return hashlib.file_digest(f, "sha256").hexdigest()
        raw = f.read(65537)
    need(len(raw) <= 65536 and hashlib.sha256(raw).hexdigest() == pin, path.name)
    obj = json.loads(raw.decode("utf-8"), object_pairs_hook=unique)
    need(type(obj) is dict, "invalid_document")
    return obj


def check(stage, evidence, image, pack, review_pin, build_pin, release_pin=None):
    final = stage == "pre-mount"
    need(final or (stage == "pre-sign" and release_pin is None), "stage")
    token(pack, r"[0-9a-f]{40}", "pack_commit")
    for pin, name in [(review_pin, "review"), (build_pin, "build"),
                      *([(release_pin, "release")] if final else [])]:
        token(pin, r"[0-9a-f]{64}", name + "_pin")
    need(stat.S_ISDIR(evidence.lstat().st_mode), "evidence_directory")
    review = read(evidence / "review.json", review_pin)
    build = read(evidence / "build.json", build_pin)
    source = {
        "pack_commit": pack,
        "engine_repo": token(review["engine_repo"], r"[\w.-]+/[\w.-]+/[\w.-]+", "repo_id"),
        "engine_commit": token(review["engine_commit"], r"[0-9a-f]{40}([0-9a-f]{24})?", "revision"),
    }
    for field in ("engine_team", "pack_team"):
        token(review[field], r"[A-Z0-9]{10}", field)
    lock_pin = token(review["lock_sha256"], r"[0-9a-f]{64}", "lock_pin")
    need(review == {
        "kind": "pack-engine-review-v1", **source, "lock_sha256": lock_pin,
        "source_record_sha256": read(evidence / "source.record"),
        "engine_team": review["engine_team"], "pack_team": review["pack_team"],
    }, "review_binding")
    # The authoritative payload check remains engine-lock.py verify.
    lock = read(evidence / "engine.lock.json", lock_pin)
    need(type(lock.get("schema_version")) is int and lock["schema_version"] == 1
         and lock["source_revision"] == source["engine_commit"], "lock_source")
    tree = token(lock["electron_tree_sha256"], r"[0-9a-f]{64}", "electron_tree")
    build_id = token(build["build_id"], r"[A-Za-z0-9._-]{1,128}", "build_id")
    unsigned = token(build["unsigned_dmg_sha256"], r"[0-9a-f]{64}", "unsigned_image")
    artifact = read(evidence / "engine.artifact")
    engine_report = read(evidence / "engine.codesign")
    need(build == {
        "kind": "pack-dmg-build-v1", **source, "build_id": build_id,
        "review_sha256": review_pin, "lock_sha256": lock_pin,
        "engine_sha256": artifact, "unsigned_dmg_sha256": unsigned,
        "engine_signature": {
            "target": "Electron.app", "engine_sha256": artifact, "electron_tree_sha256": tree,
            "team_id": review["engine_team"], "authority": "Developer ID Application",
            "strict_verify": "passed", "record_sha256": engine_report,
        },
    }, "build_binding")

    expected = unsigned
    if final:
        release = read(evidence / "release.json", release_pin)
        expected = token(release["final_dmg_sha256"], r"[0-9a-f]{64}", "final_image")
        need(expected != unsigned, "unsigned_as_final")
        report = read(evidence / "dmg.codesign")
        need(report != engine_report and release == {
            "kind": "pack-dmg-release-v1", "build_id": build_id, "build_sha256": build_pin,
            "unsigned_dmg_sha256": unsigned, "final_dmg_sha256": expected,
            "dmg_signature": {
                "target": "Pack.dmg", "dmg_sha256": expected, "team_id": review["pack_team"],
                "authority": "Developer ID Application", "strict_verify": "passed",
                "record_sha256": report,
            },
        }, "release_binding")
    need(read(image) == expected, "whole_image")
    return {"pack_commit": pack, "review_sha256": review_pin, "build_sha256": build_pin,
            "release_sha256": release_pin, "dmg_sha256": expected}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("stage", choices=["pre-sign", "pre-mount"])
    parser.add_argument("--evidence", required=True, type=Path)
    parser.add_argument("--image", required=True, type=Path)
    parser.add_argument("--pack-commit", required=True)
    for name in ("review", "build", "release"):
        parser.add_argument("--" + name + "-sha256", dest=name + "_pin")
    args = parser.parse_args(argv)
    result = {"stage": args.stage, "distribution_approved": False,
              "signature_verified_by_tool": False, "source_verified_by_tool": False}
    try:
        receipt = check(args.stage, args.evidence, args.image, args.pack_commit,
                        args.review_pin, args.build_pin, args.release_pin)
    except (OSError, KeyError, TypeError, RecursionError, ValueError) as exc:
        reason = str(exc) if type(exc) is ValueError and len(str(exc)) <= 40 else "missing_or_invalid"
        print(json.dumps(dict(result, status="BLOCKED", reason=reason), sort_keys=True))
        return 1
    print(json.dumps(dict(result, status="CONSISTENT_ONLY", **receipt), sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
