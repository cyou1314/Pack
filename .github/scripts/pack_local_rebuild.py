#!/usr/bin/env python3
"""Offline reconstruction and direct comparison with Actions 50502683923.

All network acquisition is finished before this process. Build with the real
CLI and compare with the original unmodified tree algorithm. Never start Pack.
"""
import errno
import io
import os
import runpy
from pathlib import Path
import socket
import subprocess
import sys
import tarfile
import zipfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import pack_candidate_zip as baseline
from pack_candidate_zip import build, doctor, require, sha

# b8a1de899002af0694b8101842cf4765889d08c1:.github/evidence/pack-candidate-zip-50502683923.json
TREE = "092c251c1045db6241aaec2ff81c6433a7dc7c2260ce48d1758053106df79a91"
EXPECTED = {
    "trial-launch.py": "fd12c5bdac11fa2faa09456e0a44e0882d14bfbee3b2d98eda7ec32122374d54",
    "Pack.app.zip": "aed211f90c7311266582b7b5d9c58a588349dac6e341ff6d11c60ba811ebb02f",
    "Start-Pack-Trial.command": "eac68de5285957f511834302b19a52d4c8e2a40d2ef21e2ba346c2f3d3329b1a",
    "SHA256SUMS": "9041fc5860668de6b187cca6b7a31c0e86d5e3c727d128c1900a82dc5d546be6",
}
FENCE = '(version 1) (allow default) (deny network*) (deny process-exec (regex #"/curl$"))'


def inside(port):
    try:
        with socket.socket() as client:
            client.connect(("127.0.0.1", int(port)))
    except OSError as error:
        require(error.errno in (errno.EPERM, errno.EACCES), "UNPROVEN_FENCE")
    else:
        raise SystemExit("NETWORK_NOT_DENIED")

    print("LOCAL_BUILD_FENCE_PASS outbound=denied curl_exec=denied", flush=True)


def run_cli(artifact, runtime, root):
    seen = []

    def audit(event, args):
        if event == "subprocess.Popen":
            require(args[1][:3] == ["/usr/bin/sandbox-exec", "-p", FENCE], "UNFENCED_LOCAL_BUILD")
            seen.append(True)

    sys.addaudithook(audit)
    sys.argv = [build.__file__, artifact, root, "--runtime-archive", runtime]
    runpy.run_path(build.__file__, run_name="__main__")
    require(seen == [True], "BAD_FENCE_COUNT")


def check_input_files(root, archive, rows):
    # Count shipped bytecode by provenance, not by a blanket filename ban.
    runtime = "PythonRuntime/"
    library = runtime + "lib/python3.12/site-packages/"
    bytecode = {p for p in rows if p.endswith(".pyc")}
    from_runtime = from_wheels = 0
    with tarfile.open(archive, "r:gz") as astral:
        for entry in astral:
            if entry.isfile():
                path = runtime + entry.name.removeprefix("python/")
                require(path in rows and rows[path][1] == build.trial.sha(astral.extractfile(entry).read()),
                        "ASTRAL_CONTENT_CHANGED")
                if path in bytecode:
                    bytecode.remove(path)
                    from_runtime += 1
    with zipfile.ZipFile(root / "Hub/wheelhouse.zip") as bundle:
        for name in bundle.namelist():
            with zipfile.ZipFile(io.BytesIO(bundle.read(name))) as wheel:
                for entry in wheel.namelist():
                    path = library + entry
                    if path in bytecode:
                        require(rows[path][1] == build.trial.sha(wheel.read(entry)), "WHEEL_BYTECODE_CHANGED")
                        bytecode.remove(path)
                        from_wheels += 1
    print("BYTECODE_ORIGIN", "astral", from_runtime, "wheel", from_wheels,
          "unexpected", len(bytecode), flush=True)
    require(not bytecode, "UNEXPECTED_BUILD_BYTECODE")


def assemble(work, label):
    stage = work / label
    stage.mkdir(mode=0o700)
    root = stage / "Pack 内测"
    artifact, runtime = work / "trial.zip", work / "CPython 预备.tar.gz"
    require(sha(artifact) == build.ARTIFACT_SHA and sha(runtime) == build.RUNTIME_SHA, "BAD_LOCAL_INPUTS")
    with socket.socket() as holder:
        holder.bind(("127.0.0.1", 0))
        holder.listen(1)
        subprocess.run(["/usr/bin/sandbox-exec", "-p", FENCE, sys.executable, "-I", "-B",
                        __file__, "--inside", str(holder.getsockname()[1])],
                       cwd=stage, timeout=180, check=True)
    subprocess.run([sys.executable, "-I", "-B", __file__, "--cli", artifact, runtime, root],
                   cwd=stage, timeout=180, check=True)
    require(sha(artifact) == build.ARTIFACT_SHA and sha(runtime) == build.RUNTIME_SHA, "INPUT_CHANGED")
    rows, digest = baseline.inventory(root, label)
    check_input_files(root, runtime, rows)
    require((root / "Hub/SOURCE-REVISION").read_text().strip() == baseline.REVISION, "BAD_REVISION")
    for name, expected in EXPECTED.items():
        value = sha(root / name)
        print("BASELINE_FILE", label, name, value, "same", int(value == expected), flush=True)
        if name in ("trial-launch.py", "Pack.app.zip"):
            require(value == expected, "WRONG_APP_OR_LAUNCHER")
    result = doctor.run_fenced(root, "local-check", [root / doctor.ENTRY, "--check"])
    require(result.returncode == 0 and not result.stderr
            and result.stdout.splitlines() == ["试用包校验通过。"], "CHECK_FAILED")
    print("LOCAL_CHECK_PASS", label, "outbound=denied no_trial_state=1", flush=True)
    return root, rows, digest


def compare(left, right):
    a, first, _ = left
    b, second, _ = right
    changed = [p for p in sorted(first.keys() | second.keys()) if first.get(p) != second.get(p)]
    print("REBUILD_DELTA", len(changed), "changed entries", flush=True)
    for name in changed:
        why = "mode_or_content"
        if name.endswith(".dist-info/RECORD") and name in first and name in second:
            delta = set((a / name).read_text().splitlines()) ^ set((b / name).read_text().splitlines())
            if delta and all(line.startswith(("../../../bin/", "../../bin/")) for line in delta):
                why = "console_wrapper_record_only"
        print("REBUILD_CHANGED", name, why, flush=True)


if __name__ == "__main__":
    if sys.argv[1] == "--inside":
        inside(*sys.argv[2:])
    elif sys.argv[1] == "--cli":
        run_cli(*sys.argv[2:])
    else:
        work = Path(sys.argv[1]).resolve(strict=True)
        doctor.PROFILE += "\n(deny network*)\n"
        print("LOCAL_INPUTS", build.ARTIFACT_SHA, build.RUNTIME_SHA, flush=True)
        first = assemble(work, "离线 构建一")
        print("REFERENCE_TREE", TREE, "match", int(first[2] == TREE), flush=True)
        other = assemble(work, "两个 不同长度的本地路径")
        compare(first, other)
        require(first[1:] == other[1:], "LOCAL_BUILDS_DIFFER")
        print("LOCAL_REBUILD_PASS two_identical_local_trees=1 check=PASS no_upload=1")
        (work / "rebuilt.sha256").write_text(first[2] + "\n", encoding="ascii")
