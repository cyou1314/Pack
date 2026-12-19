#!/usr/bin/env python3
"""Offline evidence collector. Use Python 3.14 with stdlib zstd support.

python3.14 -I -B installer/trial_license_inventory.py ORIGINAL.zip INSTALL.tar.gz FULL.tar.zst OUT

Pass the original Actions artifact and both Astral assets named below. The new
directory contains inventory.json, original notice bytes in notices/ and the
separate fastmcp-slim upstream copy in supplements/.
No archive member is installed or executed. Success means collection succeeded,
never permission to distribute. No network, environment dump or source paths.
"""
import argparse
from email import policy
from email.parser import BytesHeaderParser
import io
import json
from pathlib import Path
import re
import sys
import tarfile
import tempfile
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_trial_candidate as build
import fastmcp_slim_evidence as slim
from verify_trial_artifact import KIT, MAX_BYTES, files_in, require, sha, verify

# https://github.com/astral-sh/python-build-standalone/releases/tag/20261215
# See src/release.rs::convert_to_install_only and docs/distributions.md at that tag.
FULL = "cpython-3.12.16+20261215-aarch64-apple-darwin-pgo+lto-full.tar.zst"
FULL_SHA = "048c169011966390a1532ff083434b22a8e2fbbf8d70d8a315f4ed1b65152ba2"
FULL_URL = build.URL.rsplit("/", 1)[0] + "/" + FULL
WHEEL_COUNT = 62
NOTICE = re.compile(r"(?i)(?:licen[cs]es?|copying|copyright|notices?|authors)(?:[._ -].*)?")


def checked(path, expected):
    require(path.is_file() and not path.is_symlink(), "need original archive")
    with path.open("rb") as source:
        data = source.read(MAX_BYTES + 1)
    require(len(data) <= MAX_BYTES and sha(data) == expected, "archive SHA-256 mismatch")
    return data


def relative(name):
    require(re.fullmatch(r"[a-zA-Z0-9_+.,() /-]+", name)
            and not {"", ".", ".."}.intersection(name.split("/")), "unsafe evidence path")
    return name


def notice(name):
    base = name.split("/")[-1]
    return ("/licenses/" in "/" + name.lower() or bool(NOTICE.fullmatch(base))) and not (
        base.lower().endswith((".py", ".pyc", ".so", ".whl")))


def evidence(files, declared, texts):
    """A matching label or an unrelated NOTICE does not satisfy a missing file."""
    copies, issues = [], []
    for path, raw in sorted(files.items()):
        relative(path)
        if not raw.strip():
            issues.append("empty:" + path)
            continue
        digest = sha(raw)
        texts[digest] = raw
        copies.append({"path": path, "sha256": digest, "bytes": len(raw)})
    found = {item["path"] for item in copies}
    for path in sorted(set(declared) - found):
        issues.append("missing:" + relative(path))
    if not copies:
        issues.append("no_notice_text")
    return {"declared_files": sorted(declared), "files": copies, "unverified": issues}


def canonical(name):
    return re.sub(r"[-_.]+", "-", name).lower()


def wheel(filename, raw, texts):
    require(re.fullmatch(r"[A-Za-z0-9_.+]+-[A-Za-z0-9_.+]+-[A-Za-z0-9_.+-]+\.whl", filename),
            "bad wheel name")
    project, version, _ = filename.split("-", 2)
    with zipfile.ZipFile(io.BytesIO(raw)) as archive:
        files = files_in(archive)
        info = f"{project}-{version}.dist-info/"
        meta_path = info + "METADATA"
        require([p for p in files if p.endswith(".dist-info/METADATA")] == [meta_path],
                "ambiguous wheel metadata")
        data = archive.read(meta_path)
        headers = BytesHeaderParser(policy=policy.default).parsebytes(data)
        for field in ("Name", "Version", "Metadata-Version"):
            require(len(headers.get_all(field, [])) == 1, "missing or duplicate wheel identity")
        name = canonical(project)
        require(canonical(headers["Name"]) == name and headers["Version"] == version,
                "wheel identity mismatch")
        schema = headers["Metadata-Version"]
        require(re.fullmatch(r"\d+\.\d+", schema), "bad metadata version")
        modern = tuple(map(int, schema.split("."))) >= (2, 4)
        declared = []
        for field in headers.get_all("License-File", []):
            leaf = relative(str(field))
            path = info + "licenses/" + leaf
            if not modern and path not in files:
                path = info + leaf
            declared.append(path)
        materials = {p: archive.read(p) for p in files if notice(p) or p in declared}
    report = evidence(materials, declared, texts)
    # AUTHORS / NOTICE alone are useful context but not a substitute for terms.
    if report["files"] and not any(
        f["path"] in declared or re.match(r"(?i)(licen[cs]e|copying)", f["path"].split("/")[-1])
        for f in report["files"]
    ):
        report["unverified"].append("only_supplementary_notices")
    # Never copy a free-form License field, email, URI or raw METADATA into JSON.
    # Keep a fingerprint for legacy text and expose short labels only.
    labels = {}
    for key in ("License-Expression", "License"):
        values = headers.get_all(key, [])
        require(len(values) <= 1, "duplicate license header")
        if values:
            value = str(values[0]).strip()
            if re.fullmatch(r"[A-Za-z0-9_.()+ -]{1,160}", value) and value.upper() != "UNKNOWN":
                labels[key] = value
            else:
                report["unverified"].append("inspect_freeform_" + key)
                labels[key + "_sha256"] = sha(value.encode())
    classifiers = sorted(str(v) for v in headers.get_all("Classifier", [])
                         if re.fullmatch(r"License :: [A-Za-z0-9_:.,()+ -]+", str(v)))
    if not classifiers and not labels:
        report["unverified"].append("no_license_label")
    if "License" in headers and "License-Expression" in headers:
        report["unverified"].append("conflicting_license_headers")
    return {"name": name, "version": version, "wheel": filename, "sha256": sha(raw),
            "metadata_sha256": sha(data), "metadata_version": str(schema), "labels": labels,
            "license_classifiers": classifiers, **report}


def wheels(lock, bundle, texts):
    pins = {}
    for line in lock.decode("ascii").splitlines():
        pair = re.fullmatch(r"([A-Za-z0-9_.-]+)==([A-Za-z0-9_.+]+)", line)
        require(pair and canonical(pair[1]) not in pins, "invalid or duplicate lock entry")
        pins[canonical(pair[1])] = pair[2]
    require(len(pins) == WHEEL_COUNT, "wrong lock size")
    with zipfile.ZipFile(io.BytesIO(bundle)) as archive:
        names = sorted(files_in(archive))
        require(len(names) == WHEEL_COUNT, "wrong wheel count")
        result = []
        for filename in names:
            item = wheel(filename, archive.read(filename), texts)
            require(pins.pop(item["name"], None) == item["version"], "unmatched or duplicate wheel")
            result.append(item)
    require(not pins, "missing locked wheel")
    return result


def original(path, texts):
    # Read from the very bytes bound to the outer digest, even if the path changes.
    data = checked(path, build.ARTIFACT_SHA)
    receipt = verify(path, build.ARTIFACT_SHA, build.REVISION, build.RUN, build.ATTEMPT)
    require(receipt["kit_sha256"] == build.KIT_SHA, "inner digest mismatch")
    with zipfile.ZipFile(io.BytesIO(data)) as outer:
        inner = outer.read(KIT + ".zip")
    with zipfile.ZipFile(io.BytesIO(inner)) as kit:
        lock = kit.read(KIT + "/Hub/requirements-trial.lock")
        bundle = kit.read(KIT + "/Hub/wheelhouse.zip")
    return {"source": "https://github.com/cyou1314/Pack/actions/runs/50266238416/artifacts/17214277869",
            "revision": build.REVISION, "attempt": build.ATTEMPT,
            "artifact_sha256": sha(data), "kit_sha256": sha(inner), "lock_sha256": sha(lock),
            "wheelhouse_sha256": sha(bundle), "wheels": wheels(lock, bundle, texts)}


def scan(data, full):
    """Hash regular files and compare links as links. Never extract a tar to disk."""
    prefix = "python/install/" if full else "python/"
    payload, materials, nested, metadata = {}, {}, {}, None
    seen = set()
    with tarfile.open(fileobj=io.BytesIO(data), mode="r|zst" if full else "r|gz") as archive:
        for item in archive:
            name = item.name
            require(name.startswith("python/") or name == "python", "unexpected archive root")
            require(name not in seen and ".." not in name.split("/"), "ambiguous runtime member")
            seen.add(name)
            if item.isdir():
                continue
            require(item.isfile() or item.issym() or item.islnk(), "special runtime member")
            raw = archive.extractfile(item).read() if item.isfile() else None
            if name == "python/PYTHON.json" and full:
                metadata = raw
            if name.startswith(prefix):
                path = name.removeprefix(prefix)
                payload[path] = (item.type, item.mode, sha(raw) if raw is not None else item.linkname)
                if not full and raw is not None and name.endswith(".whl"):
                    nested[relative(path)] = raw
            # Full archive notices outside install/ supply the build declarations.
            if raw is not None and notice(name) and (not full or not name.startswith(prefix)):
                materials[relative(name.removeprefix("python/"))] = raw
    return payload, materials, nested, metadata


def runtime_info(raw, installed, available, texts):
    require(raw, "missing PYTHON.json")
    meta = json.loads(raw)
    identity = {"python_version": "3.12.16", "target_triple": "aarch64-apple-darwin",
                "build_options": "pgo+lto", "python_implementation_name": "cpython"}
    require(all(meta.get(k) == v for k, v in identity.items()), "wrong Astral build metadata")
    require("bin/python3.12" in installed and all(available.get(k) == v for k, v in installed.items()),
            "install_only payload does not match full archive")
    used = set()

    def declaration(item, python=False):
        licenses = item.get("licenses") or []
        require(isinstance(licenses, list) and all(re.fullmatch(r"[a-zA-Z0-9.+_-]+", v)
                                                  for v in licenses), "bad license identifier")
        paths = ([item["license_path"]] if python and item.get("license_path")
                 else item.get("license_paths") or [])
        require(isinstance(paths, list), "bad license paths")
        used.update(relative(p) for p in paths)
        public_domain = item.get("license_public_domain") is True
        gaps = []
        if not licenses and not public_domain:
            gaps.append("no_license_identifier")
        if not paths and not public_domain:
            gaps.append("no_declared_text")
        gaps.extend("missing:" + p for p in paths if not texts.get(p, b"").strip())
        return {"license_ids": sorted(licenses), "declared_files": sorted(paths),
                "public_domain_claim": public_domain, "unverified": gaps}

    python = declaration(meta, python=True)
    extensions = []
    for module, variants in sorted(meta["build_info"]["extensions"].items()):
        require(re.fullmatch(r"\w+", module), "bad module name")
        for item in variants:
            shared = item.get("shared_lib")
            if shared and shared.removeprefix("install/") not in installed:
                continue
            # PYTHON.json extension license fields cover additional linked libraries.
            libraries = sorted(link["name"] for link in item["links"]
                               if not link.get("system") and not link.get("framework"))
            require(all(re.fullmatch(r"[\w.+-]+", lib) for lib in libraries), "bad library name")
            if libraries or any(k in item for k in ("licenses", "license_paths", "license_public_domain")):
                extensions.append({"module": module, "libraries": libraries, **declaration(item)})
    return {**identity, "metadata_sha256": sha(raw), "matched_payload_members": len(installed),
            "python": python, "linked_library_declarations": extensions}, used


def runtime(install, full, texts):
    installed, bundled, nested, _ = scan(checked(install, build.RUNTIME_SHA), False)
    available, materials, _, metadata = scan(checked(full, FULL_SHA), True)
    info, declared = runtime_info(metadata, installed, available, materials)
    return {**info, "install_only": {"url": build.URL, "sha256": build.RUNTIME_SHA,
                                     **evidence(bundled, [], texts)},
            "full": {"url": FULL_URL, "sha256": FULL_SHA, **evidence(materials, declared, texts)},
            "embedded_wheels": [{"location": p, **wheel(p.split("/")[-1], raw, texts)}
                                for p, raw in sorted(nested.items())]}


def gaps(hub, runtime):
    sections = [("hub/" + w["name"], w) for w in hub["wheels"]]
    sections += [("runtime/" + k, runtime[k]) for k in ("python", "full", "install_only")]
    sections += [("embedded/" + w["name"], w) for w in runtime["embedded_wheels"]]
    sections += [("extension/" + x["module"], x) for x in runtime["linked_library_declarations"]]
    return [{"component": name, "issues": item["unverified"]}
            for name, item in sections if item["unverified"]]


def collect(artifact, install, full, destination):
    require(not destination.exists() and not destination.is_symlink(), "output already exists")
    texts = {}
    report = {"schema": 1, "distribution_approved": False, "review": "required",
              "scope": "Original Hub wheels, Astral runtime inputs and separately attributed upstream material",
              "manual_review": ["transitive and vendored code", "native library coverage",
                                "notice completeness and obligations", "final assembled contents"],
              "hub": original(artifact, texts), "runtime": runtime(install, full, texts)}
    supplement, license_bytes = slim.supplement(report["hub"]["wheels"])
    report["supplements"] = [supplement]
    report["unverified"] = gaps(report["hub"], report["runtime"])
    data = (json.dumps(report, sort_keys=True, indent=2, ensure_ascii=True) + "\n").encode()
    with tempfile.TemporaryDirectory(dir=destination.parent) as tmp:
        out = Path(tmp) / "evidence"
        (out / "notices").mkdir(parents=True)
        for digest, raw in texts.items():
            (out / "notices" / (digest + ".txt")).write_bytes(raw)
        external = out / slim.OUTPUT
        external.parent.mkdir(parents=True)
        external.write_bytes(license_bytes)
        (out / "inventory.json").write_bytes(data)
        require(not destination.exists() and not destination.is_symlink(), "output appeared")
        out.rename(destination)
    for gap in report["unverified"]:
        print("UNVERIFIED", gap["component"], ", ".join(gap["issues"]))
    print("UPSTREAM_SUPPLEMENT", supplement["wheel"], supplement["sha256"],
          "embedded_in_wheel=false build_provenance_verified=false")
    print(f"INVENTORY_SHA256={sha(data)} notices={len(texts)} distribution_approved=false")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("artifact", "install", "full", "destination"):
        parser.add_argument(arg, type=Path)
    args = parser.parse_args()
    collect(**vars(args))
