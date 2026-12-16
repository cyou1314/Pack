"""One no-model, no-DMG source/scope preflight. No installer calls or test context injected."""
from pathlib import Path
from contextlib import closing
import base64
import hashlib
import http.client
import json
import os
import re
import socket
import ssl
import stat
import sys

PIN = "247ffc9bcd61483789f28f2de16fdf7fca64792e"
NAMES = (
    "OfficialFreefallInstallation.swift",
    "OfficialFreefallDeploymentPolicy.swift",
    "OfficialFreefallDeploymentTransaction.swift",
    "FreefallNativeBundleAudit.swift",
    "FreefallPinnedDownload.swift",
    "FreefallNativeDeployment.swift",
    "FreefallDeploymentService.swift",
)

class PreflightFailure(Exception):
    def __init__(self, tag):
        self.tag = tag

def need(ok, tag):
    if not ok:
        raise PreflightFailure(tag)

def classify_bytes(data, spec):
    try:
        need(len(data) == spec["length"], "body-length-mismatch")
        need(hashlib.sha256(data).hexdigest() == spec["sha256"], "sha256-mismatch")
        check_git = hashlib.sha1(("blob " + str(len(data))).encode("ascii") + b"\x00" + data).hexdigest()
        need(check_git == spec["git"], "git-blob-mismatch")
        return "match"
    except PreflightFailure as exc:
        return exc.tag

def diagnose_one_raw(name, spec):
    path = f"/cyou1314/Pack/{PIN}/app/Sources/PackApp/{name}"
    try:
        conn = http.client.HTTPSConnection("raw.githubusercontent.com", timeout=8, context=ssl.create_default_context())
        with closing(conn):
            conn.request("GET", path, headers={"Accept-Encoding": "identity",
                                               "User-Agent": "Pack-frozen-source-proof/1"})
            res = conn.getresponse()
            if res.status != 200:
                # A fixed class only: no response body, signed URLs or headers.
                return "http-" + str(res.status) if res.status in {301, 302, 401, 403, 404, 429, 500, 502, 503} else "http-other"
            if res.getheader("Content-Encoding", "identity") != "identity":
                return "unexpected-encoding"
            data = res.read(spec["length"] + 1)
        if not data:
            return "no-network-body"
        return classify_bytes(data, spec)
    except ssl.SSLError:
        return "tls-error"
    except socket.timeout:
        return "network-timeout"
    except socket.gaierror:
        return "dns-error"
    except http.client.IncompleteRead:
        return "truncated-network-body"
    except http.client.HTTPException:
        return "http-transport-error"
    except OSError:
        return "network-io-error"
    except Exception:
        return "transport-result-unclassified"

def main():
    prefix = "PREFLIGHT:"
    stage = "root-input"
    try:
        root = Path(sys.argv[1])
        runner_temp = Path(os.environ["RUNNER_TEMP"]).resolve()
        need(root.is_absolute(), "unique-root-not-absolute")
        need(root.resolve() == root, "unique-root-not-canonical")
        need(root.parent == runner_temp, "unique-root-outside-runner-temp")
        need(root.name.startswith("freefall-e2e-"), "unique-root-wrong-prefix")
        need(re.fullmatch(r"/[A-Za-z0-9_./-]+", str(root)) is not None, "unique-root-unsupported-characters")
        root_meta = root.lstat()
        need(stat.S_ISDIR(root_meta.st_mode) and not root.is_symlink(), "unique-root-not-plain-directory")
        need(root_meta.st_uid == os.getuid(), "unique-root-owner-mismatch")
        need(stat.S_IMODE(root_meta.st_mode) == 0o700, "unique-root-mode-mismatch")
        print(prefix, "private-root validated", flush=True)

        stage = "fake-home-create"
        home = root / "proof-fake-home"
        home.mkdir(mode=0o700)
        need(home.resolve() == home and home.parent == root, "fake-home-not-unique")
        prior = home.lstat()
        need(prior.st_uid == os.getuid() and stat.S_IMODE(prior.st_mode) == 0o700, "fake-home-mode-or-owner")
        need(not os.path.lexists(home/"Applications"), "fake-home-application-path-already-present")
        (root/"deny-write-canary").mkdir(mode=0o700)
        stage = "sandbox-profile-generation"
        user_home = Path.home().resolve()
        standard = [Path("/Applications"), user_home/"Applications", Path("/System/Applications")]
        alias = lambda path: Path("/System/Volumes/Data" + str(path))
        write = standard + [alias(p) for p in standard] + [root/"deny-write-canary"]
        execute = [home, alias(home)]
        rule = lambda verb, paths: "(deny " + verb + " " + " ".join("(subpath " + json.dumps(str(p)) + ")" for p in paths) + ")\n"
        (root/"profile.sb").write_text("(version 1)\n(allow default)\n" + rule("file-write*", write)
                                     + rule("process-exec", execute), encoding="utf-8")
        print(prefix, "private fake-home and sandbox path plan validated", flush=True)

        stage = "embedded-source-manifest"
        manifest = json.loads(Path(sys.argv[2]).read_text(encoding="ascii"))
        need(manifest.get("source_pin") == PIN, "manifest-pin-mismatch")
        specs = manifest["files"]
        need(set(specs) == set(NAMES), "manifest-set-mismatch")
        standalone = root/"compile-only"
        out = standalone/"Sources/ScopedPreflightOnly"
        out.mkdir(parents=True, mode=0o700)
        for n,name in enumerate(NAMES, 1):
            spec = specs[name]
            need(type(spec["length"]) is int and 0 < spec["length"] < 65536, "manifest-size-mismatch")
            need(re.fullmatch("[0-9a-f]{64}", spec["sha256"]) and re.fullmatch("[0-9a-f]{40}", spec["git"]),
                 "manifest-digest-shape")
            try: data = base64.b64decode(spec["base64"], validate=True)
            except Exception: raise PreflightFailure("embedded-base64-invalid") from None
            embedded = classify_bytes(data, spec)
            print(prefix, f"embedded_source_{n} {embedded}", flush=True)
            need(embedded == "match", "embedded-source-unverified")
            path = out/name
            path.write_bytes(data)
            need(classify_bytes(path.read_bytes(), spec) == "match", "written-source-unverified")
        print(prefix, "embedded frozen bytes verified (seven of seven)", flush=True)

        stage = "raw-source-probes"
        for n,name in enumerate(NAMES, 1):
            outcome = diagnose_one_raw(name, specs[name])
            print(prefix, f"raw_source_{n} {outcome}", flush=True)

        stage = "standalone-compile-plan"
        (standalone/"Package.swift").write_text(
            '// swift-tools-version: 5.9\nimport PackageDescription\n'
            'let package = Package(name: "ScopedPreflightOnly", platforms: [.macOS(.v14)], '
            'targets: [.target(name: "ScopedPreflightOnly")])\n', encoding="utf-8"
        )
        print(prefix, "compile-only package prepared; no executable test companion", flush=True)
    except PreflightFailure as exc:
        print(prefix, stage + " " + exc.tag, flush=True)
        sys.exit(1)
    except Exception:
        print(prefix, stage + " setup-error-no-details", flush=True)
        sys.exit(1)

if __name__ == "__main__":
    main()
