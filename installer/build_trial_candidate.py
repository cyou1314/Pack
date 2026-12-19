#!/usr/bin/env python3
"""Assemble an internal directory on an Apple silicon Mac (build Python 3.12).

python3.12 -I -B installer/build_trial_candidate.py ORIGINAL_ACTIONS.zip 'Pack 试用 candidate'

The input is the original outer artifact 17214277869, not an installed kit.
Add --runtime-archive PATH for the pinned local Astral .tar.gz. With this option
no download or network fallback is attempted. Never start the trial here.
"""
import argparse
import base64
import hashlib
import io
from importlib.metadata import distributions
import os
from pathlib import Path, PurePosixPath
import platform
import re
import runpy
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import zipfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))  # Also work with the build interpreter's -I.
import verify_trial_artifact as trial

ARTIFACT_SHA = "a9b0debff5ea79889e519ce4322eec98bc092198ca2d1775e6535a15cf49e055"
KIT_SHA = "712121d335c09de4d66f7d91f03efc2cdcd5ea25f60fcc7baf17de147b7ed23a"
REVISION = "6449c684018670f37af826a3ce9eec8124f20bd8"
RUN, ATTEMPT = 50266238416, 1
ASSET = "cpython-3.12.16+20261215-aarch64-apple-darwin-install_only.tar.gz"
URL = "https://github.com/astral-sh/python-build-standalone/releases/download/20261215/" + ASSET
RUNTIME_SHA = "8f49cf65aeaf5f9e412ba809c8fd298bdd062e51995dcbe68fc566d70495ead4"
RUNTIME_LIMIT = 32 * 1024**2
COMMAND = "Start-Pack-Trial.command"
LAUNCHER = HERE.parent / "app/trial-launch.py"
CHANGED = {COMMAND, LAUNCHER.name}
PATH = "/usr/bin:/bin:/usr/sbin:/sbin"

# macOS BSD find -s, relative paths, no symlink traversal. Include modes and
# directories so a new .pth, an empty directory or a replaced link also counts.
INVENTORY = r"""{
        /usr/bin/shasum -a 256 trial-launch.py &&
        /usr/bin/find -s PythonRuntime -exec /usr/bin/stat -f '%p %N' {} + &&
        /usr/bin/find -s PythonRuntime -type l -exec /usr/bin/stat -f '%N -> %Y' {} + &&
        /usr/bin/find -s PythonRuntime -type f -exec /usr/bin/shasum -a 256 {} +
    } | /usr/bin/shasum -a 256"""


def fingerprint(root):
    line = subprocess.check_output(
        ["/bin/bash", "-euo", "pipefail", "-c", INVENTORY], cwd=root,
        env={"PATH": PATH, "LC_ALL": "C"}, text=True)
    return line.split()[0]


def stage_trial(artifact, work, root):
    # Parse and copy only a private, verified snapshot, never an existing workspace.
    trial.require(artifact.is_file() and not artifact.is_symlink(), "expected original artifact")
    snapshot = work / "original.zip"
    with artifact.open("rb") as src:
        snapshot.write_bytes(src.read(trial.MAX_BYTES + 1))
    receipt = trial.verify(snapshot, ARTIFACT_SHA, REVISION, RUN, ATTEMPT)
    trial.require(receipt["kit_sha256"] == KIT_SHA, "wrong inner trial ZIP")
    with zipfile.ZipFile(snapshot) as outer:
        data = outer.read(trial.KIT + ".zip")
    (root / "Hub").mkdir(parents=True)
    with zipfile.ZipFile(io.BytesIO(data)) as kit:
        for name in trial.FILES - CHANGED:
            (root / name).write_bytes(kit.read(trial.KIT + "/" + name))
    (root / LAUNCHER.name).write_bytes(LAUNCHER.read_bytes())
    return receipt["files"]


def fetch_runtime():
    return subprocess.check_output([
        "/usr/bin/curl", "-q", "--silent", "--show-error", "--fail", "--location",
        "--proto", "=https", "--proto-redir", "=https", "--connect-timeout", "12",
        "--max-time", "90", "--max-filesize", str(RUNTIME_LIMIT), "--", URL])


def runtime_bytes(archive):
    """Only an omitted option selects the download. Replay exactly the bytes read."""
    if archive is None:
        return fetch_runtime()
    try:
        fd = os.open(archive, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            info = os.fstat(fd)
            trial.require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1,
                          "expected a regular runtime archive with a single link")
            trial.require(info.st_size <= RUNTIME_LIMIT, "runtime archive too large")
            with os.fdopen(fd, "rb", closefd=False) as source:
                raw = source.read(RUNTIME_LIMIT + 1)
            trial.require(len(raw) == info.st_size and len(raw) <= RUNTIME_LIMIT,
                          "runtime archive changed or too large")
            return raw
        finally:
            os.close(fd)
    except OSError as exc:
        raise trial.InvalidTrial("cannot open local runtime archive without following links") from exc


def unpack_runtime(raw, work):
    trial.require(len(raw) <= RUNTIME_LIMIT, "runtime archive too large")
    trial.require(trial.sha(raw) == RUNTIME_SHA, "wrong Astral SHA-256")
    seen, total = set(), 0
    with tarfile.open(fileobj=io.BytesIO(raw), mode="r:gz") as archive:
        for item in archive:
            path = PurePosixPath(item.name)
            trial.require(path.parts and path.parts[0] == "python" and ".." not in path.parts
                          and path not in seen and (item.isfile() or item.isdir() or item.issym()
                                                   or item.islnk()), "invalid runtime member")
            seen.add(path)
            total += item.size
            trial.require(len(seen) <= 20000 and total <= 200 * 1024**2, "runtime too large")
        archive.extractall(work, filter="data")
    runtime = work / "python"
    python = runtime / "bin/python3.12"
    trial.require(not runtime.is_symlink() and python.resolve(strict=True) == python
                  and os.access(python, os.X_OK)
                  and subprocess.check_output(["/usr/bin/lipo", "-archs", python]).strip() == b"arm64",
                  "expected bundled arm64 interpreter")
    return runtime


def check_versions(lock, library):
    def key(name):
        return re.sub(r"[-_.]+", "-", name).lower()

    installed = {}
    for dist in distributions(path=[str(library)]):
        name = key(dist.metadata["Name"])
        trial.require(name not in installed, "duplicate distribution: " + name)
        installed[name] = dist.version
    # This fixed artifact uses pip freeze, one exact name==version per line.
    pins = set()
    for line in lock.read_text(encoding="utf-8").splitlines():
        pin = re.fullmatch(r"([A-Za-z0-9_.-]+)==(\S+)", line)
        trial.require(pin and installed.get(key(pin[1])) == pin[2], "wrong dependency: " + line)
        pins.add(key(pin[1]))
    trial.require({"fastmcp", "pydantic-core", "uvicorn"} <= pins, "incomplete lock")
    return len(pins)


def drop_unshipped_wrappers(packages):
    """Keep installed RECORDs consistent with the bin/ wrappers we already omit.

    pip hashes the transient venv shebang into each console script record.
    Only omit a row after checking the actual excluded script's bytes and size.
    Never change the input wheels, their original records, or retained file rows.
    """
    scripts = packages / "bin"
    require = trial.require
    require(not scripts.is_symlink(), "unexpected wrapper directory")
    removed = set()
    for record in packages.glob("*.dist-info/RECORD"):
        require(not record.is_symlink() and not record.parent.is_symlink(), "unsafe record")
        rows = record.read_bytes().splitlines(keepends=True)
        kept = []
        for row in rows:
            if not row.startswith((b"../../bin/", b"../../../bin/")):
                kept.append(row)
                continue
            match = re.fullmatch(rb"(?:\.\./){2,3}bin/([a-zA-Z0-9_.+-]+),sha256=([\w-]+),([0-9]+)",
                                 row.rstrip(b"\r\n"))
            require(match, "unexpected console wrapper record")
            file = scripts / match[1].decode("ascii")
            require(file.is_file() and not file.is_symlink() and file not in removed,
                    "missing or duplicate wrapper")
            data = file.read_bytes()
            digest = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=")
            require(digest == match[2] and len(data) == int(match[3]), "wrapper digest mismatch")
            removed.add(file)
        if len(kept) != len(rows):
            record.write_bytes(b"".join(kept))
    require(removed == (set(scripts.iterdir()) if scripts.exists() else set()), "untracked wrapper")
    return len(removed)


def preload(work, runtime, hub, extract_wheels, offline):
    wheels = work / "wheels"
    wheels.mkdir()
    extract_wheels(hub / "wheelhouse.zip", wheels)
    lock = hub / "requirements-trial.lock"
    # ensurepip spawns interpreters that may write path-dependent bytecode.
    # Build the venv from a throwaway copy. Keep the original runtime pristine.
    bootstrap = shutil.copytree(runtime, work / "build-python", symlinks=True)
    python = bootstrap / "bin/python3.12"
    library = runtime / "lib/python3.12/site-packages"
    trial.require(library.resolve(strict=True) == library, "invalid site-packages")
    home, tmp = work / "home", work / "tmp"
    home.mkdir()
    tmp.mkdir()
    env = {"HOME": str(home), "TMPDIR": str(tmp), "LC_CTYPE": "UTF-8", "PATH": PATH,
           "PIP_CONFIG_FILE": os.devnull}
    venv = work / "build-venv"
    subprocess.run([*offline, python, "-I", "-B", "-m", "venv", venv], env=env, check=True)
    # Keep bin/ console wrappers pointing at the transient build venv out of the kit.
    packages = work / "packages"
    subprocess.run([*offline, venv / "bin/python", "-I", "-B", "-m", "pip", "--isolated",
                    "install", "--no-index", "--no-deps", "--only-binary=:all:",
                    "--disable-pip-version-check", "--no-cache-dir", "--no-compile",
                    "--target", packages, "--find-links", wheels.as_uri(), "-r", lock],
                   env=env, check=True)
    removed = drop_unshipped_wrappers(packages)
    print("VERIFIED_OMITTED_WRAPPERS", removed)
    for item in packages.iterdir():
        if item.name != "bin":
            target = library / item.name
            trial.require(not os.path.lexists(target), "runtime collision: " + item.name)
            item.rename(target)
    return check_versions(lock, library)


def seal(runtime):
    for path in runtime.rglob("*"):
        if path.is_symlink():
            trial.require(not path.readlink().is_absolute()
                          and path.resolve(strict=True).is_relative_to(runtime), "external link")
        else:
            trial.require(path.is_file() or path.is_dir(), "unexpected payload member")
            path.chmod(stat.S_IMODE(path.stat().st_mode) & ~0o222)
    runtime.chmod(0o555)


def finish(root, original, verify_manifest):
    digest = fingerprint(root)
    entry = (HERE / "Start-Pack-Candidate.command.in").read_text(encoding="utf-8")
    command = root / COMMAND
    command.write_text(entry.replace("@INVENTORY@", INVENTORY).replace("@DIGEST@", digest),
                       encoding="utf-8")
    command.chmod(0o755)
    subprocess.run(["/bin/bash", "-n", command], check=True)
    lines = []
    for name in sorted(trial.FILES):
        with (root / name).open("rb") as src:
            checksum = hashlib.file_digest(src, "sha256").hexdigest()
        trial.require(name in CHANGED or checksum == original[name], "trial file changed: " + name)
        lines.append(f"{checksum}  {name}\n")
    (root / "SHA256SUMS").write_text("".join(lines), encoding="ascii")
    verify_manifest(root)
    (root / "INTERNAL-CANDIDATE.txt").write_text(
        "Internal validation only. Not signed for distribution, notarized or license-cleared.\n"
        "SOURCE.txt and ACCEPTANCE.md describe the original trial. No migration here.\n"
        f"Candidate replacements: {COMMAND}, trial-launch.py. Added read-only PythonRuntime/.\n"
        f"Trial artifact 17214277869: {ARTIFACT_SHA}\nOriginal inner ZIP: {KIT_SHA}\n"
        f"Runtime: {URL}\nArchive: {RUNTIME_SHA}\nRuntime and launcher inventory: {digest}\n",
        encoding="ascii")


OFFLINE = ("/usr/bin/sandbox-exec", "-p", "(version 1) (allow default) (deny network*)")
LOCAL_PROFILE = '(version 1) (allow default) (deny network*) (deny process-exec (regex #"/curl$"))'


def build(artifact, destination, *, runtime_archive=None):
    """Use a single inherited sandbox for the entire local assembly on macOS."""
    if runtime_archive is None:
        return _assemble(artifact, destination, runtime_archive=None, offline=OFFLINE)
    trial.require(sys.platform == "darwin", "local assembly requires macOS")
    # macOS refuses nested sandbox-exec. No environment switch or CLI bypass:
    # only this sandboxed child omits the per-command venv/pip prefix.
    worker = (
        "from pathlib import Path; import runpy, sys; "
        "assemble = runpy.run_path(sys.argv[1])['_assemble']; "
        "assemble(Path(sys.argv[2]), Path(sys.argv[3]), "
        "runtime_archive=Path(sys.argv[4]), offline=())"
    )
    subprocess.run(["/usr/bin/sandbox-exec", "-p", LOCAL_PROFILE, sys.executable,
                    "-I", "-B", "-c", worker, Path(__file__).resolve(),
                    artifact, destination, runtime_archive], check=True)


def _assemble(artifact, destination, *, runtime_archive, offline):
    destination = destination.parent.resolve(strict=True) / destination.name
    trial.require(not os.path.lexists(destination), "destination already exists")
    trial.require(sys.platform == "darwin" and platform.machine() == "arm64"
                  and sys.version_info[:2] == (3, 12), "build with native macOS arm64 Python 3.12")
    # Load only helper definitions from the checkout. No candidate entry point runs.
    helpers = runpy.run_path(str(LAUNCHER))
    with tempfile.TemporaryDirectory(prefix=".pack-build-", dir=destination.parent) as tmp:
        work = Path(tmp)
        root = work / "candidate"
        original = stage_trial(artifact, work, root)
        runtime = unpack_runtime(runtime_bytes(runtime_archive), work)
        count = preload(work, runtime, root / "Hub", helpers["extract_wheels"], offline)
        runtime = runtime.rename(root / "PythonRuntime")
        seal(runtime)
        finish(root, original, helpers["verify_manifest"])
        trial.require(not os.path.lexists(destination), "destination appeared during build")
        root.rename(destination)
    print(f"INTERNAL_CANDIDATE_BUILT: {count} pinned packages, {len(original) - len(CHANGED)} unchanged files")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("artifact", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--runtime-archive", type=Path, metavar="PATH",
                        help="use only this pinned CPython archive, with no download fallback")
    args = parser.parse_args()
    build(args.artifact, args.destination, runtime_archive=args.runtime_archive)
