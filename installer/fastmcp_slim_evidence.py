"""Pinned upstream evidence for one original Hub wheel.

Run this module separately to recheck the public sources. Importing it never
contacts a service. No upstream source or wheel is installed or executed.
"""
import hashlib
import json
from pathlib import Path
import sys
import tomllib

sys.path.insert(0, str(Path(__file__).resolve().parent))
from verify_trial_artifact import require, sha

WHEEL = "fastmcp_slim-4.1.8-py3-none-any.whl"
WHEEL_SHA = "2686ea58fe1112816101be10892ed2028aaf774c6205546c259be6e5f0c83530"
PYPI = "https://pypi.org/pypi/fastmcp-slim/4.1.8/json"
REPO = "https://github.com/PrefectHQ/fastmcp"
API = "https://api.github.com/repos/PrefectHQ/fastmcp"
TAG = "v4.1.8"
COMMIT = "7c4cd488dc4d3e80bb53c613c3aecd66dc7a37d4"
TREE = "d0b7b6bee701946aa2fe56b069f8d30665ab7c51"
COUNT = 2162
LICENSE_SHA = "43070e2d4e532684de521b885f385d0841030efa2b1a20bafb76133a5e1379c1"
PROJECT_SHA = "7453c5e2f9917b54644d820d8f31863ff6521ad20e4aa4ff2cd692928d147c41"
OUTPUT = "supplements/fastmcp-slim-4.1.8/LICENSE"
PROJECT = "fastmcp_slim/pyproject.toml"
BLOBS = {"LICENSE": "f49a4e16e68b128803cc2dcea614603632b04eac",
         PROJECT: "f5a06ae5cfbfb19b89a3144f0d7c62c8b155c00c"}
COPY = Path(__file__).resolve().parent / "license_sources/fastmcp-slim-4.1.8/LICENSE"


def check_tree(tag, commit, listing):
    require(tag["ref"] == "refs/tags/" + TAG and tag["object"]["type"] == "commit"
            and tag["object"]["sha"] == COMMIT, "tag mismatch")
    require(commit["sha"] == COMMIT and commit["tree"]["sha"] == TREE, "commit mismatch")
    require(listing["sha"] == TREE and listing["truncated"] is False, "incomplete tree")
    paths = {node["path"]: node for node in listing["tree"]}
    require(len(paths) == len(listing["tree"]) == COUNT, "tree count mismatch")
    require(not any("notice" in name.casefold() for name in paths), "NOTICE review required")
    require(not any(n["type"] == "commit" for n in paths.values()), "submodule review required")
    for name, oid in BLOBS.items():
        node = paths.get(name)
        require(node and node["mode"] == "100644" and node["type"] == "blob"
                and node["sha"] == oid, "upstream file mismatch")


def check_index(index):
    require(index["info"]["name"] == "fastmcp-slim" and index["info"]["version"] == "4.1.8",
            "PyPI project mismatch")
    entries = [f for f in index["urls"] if f["filename"] == WHEEL]
    require(len(entries) == 1 and entries[0]["packagetype"] == "bdist_wheel"
            and entries[0]["digests"]["sha256"] == WHEEL_SHA, "PyPI wheel mismatch")


def git_blob(data):
    # Git object identity, independently accompanied by SHA-256 for the contents.
    return hashlib.sha1(b"blob %d\0" % len(data) + data, usedforsecurity=False).hexdigest()


def supplement(wheels):
    """Bind a pinned source copy only to the exact, otherwise unmodified input."""
    candidates = [item for item in wheels if item["name"] == "fastmcp-slim"]
    require(len(candidates) == 1, "expected exactly one fastmcp-slim wheel")
    item = candidates[0]
    require(item["version"] == "4.1.8" and item["wheel"] == WHEEL and item["sha256"] == WHEEL_SHA,
            "fastmcp-slim wheel mismatch")
    require(item["labels"] == {"License-Expression": "Apache-2.0"}
            and item["files"] == [] and item["declared_files"] == []
            and item["unverified"] == ["no_notice_text"], "unexpected embedded evidence")
    require(COPY.is_file() and not COPY.is_symlink(), "missing pinned upstream copy")
    raw = COPY.read_bytes()
    require(sha(raw) == LICENSE_SHA and git_blob(raw) == BLOBS["LICENSE"],
            "pinned license mismatch")
    # Separate output even when identical bytes happen to exist in another wheel.
    record = {
        "origin": "upstream_source", "embedded_in_wheel": False,
        "wheel": WHEEL, "wheel_sha256": WHEEL_SHA, "index": PYPI,
        "repository": REPO, "tag": TAG, "commit": COMMIT, "tree": TREE,
        "tree_entries": COUNT, "tree_scan": "recursive_untruncated",
        "notice_paths_found": [], "notice_scope": "paths containing notice, case-insensitive",
        "project": {"path": PROJECT, "sha256": PROJECT_SHA, "license": "Apache-2.0"},
        "source": REPO + "/blob/" + COMMIT + "/LICENSE",
        "git_blob": BLOBS["LICENSE"], "sha256": LICENSE_SHA, "bytes": len(raw),
        "path": OUTPUT, "build_provenance_verified": False,
        "review": "Source association only. No wheel build attestation or third-party coverage inferred.",
    }
    return record, raw


def verify_public():
    from urllib.request import Request, urlopen
    import subprocess

    def github(path):
        if len(sys.argv) == 2 and sys.argv[1] == "--gh-api":
            return json.loads(subprocess.check_output(["gh", "api", "repos/PrefectHQ/fastmcp" + path]))
        return json.loads(get(API + path))

    def get(url):
        with urlopen(Request(url, headers={"User-Agent": "Pack-license-evidence"}), timeout=30) as r:
            require(r.url.startswith("https://"), "HTTPS required")
            return r.read(4 * 1024 * 1024)

    check_index(json.loads(get(PYPI)))
    check_tree(github("/git/ref/tags/" + TAG), github("/git/commits/" + COMMIT),
               github("/git/trees/" + TREE + "?recursive=1"))
    print("INDEX_MATCH", WHEEL, WHEEL_SHA)
    print("TAG_TREE_MATCH", TAG, COMMIT, TREE, "entries", COUNT, "notice_paths=0")
    for name, oid in BLOBS.items():
        data = get("https://raw.githubusercontent.com/PrefectHQ/fastmcp/" + COMMIT + "/" + name)
        require(git_blob(data) == oid and sha(data) == (PROJECT_SHA if name == PROJECT else LICENSE_SHA),
                "upstream content mismatch")
        if name == PROJECT:
            project = tomllib.loads(data.decode("utf-8"))["project"]
            require(project["name"] == "fastmcp-slim" and project["license"] == "Apache-2.0"
                    and project["urls"]["Repository"] == REPO, "project metadata mismatch")
        else:
            require(COPY.read_bytes() == data, "upstream license bytes mismatch")
        print("UPSTREAM_FILE_MATCH", name, len(data), sha(data))


if __name__ == "__main__":
    verify_public()
