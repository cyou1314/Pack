"""Hosted ARM64 Python-discovery overlay, not a Pack candidate or release test.

Usage: python3.12 -I -B trial_launcher_arm64_private.py D743_CHECKOUT DISCOVERY_CHECKOUT UNICODE_CHECKOUT
Use only pre-provisioned read-only checkouts and an already present native CPython.
This recipe fetches nothing, installs nothing, opens no application, and emits no kit.
Only the relocated --check and --doctor entry points are exercised.
"""
import ast
import base64
import errno
import hashlib
import io
import os
from pathlib import Path
import platform
import plistlib
import stat
import subprocess
import sys
import tempfile
import zipfile

PRODUCT = "d7435f4fdb4fe846f047ab9c42197fe23f3c83d0"
DISCOVERY = "8ad6976eb05853b830eeb94c2560172b1361249c"
UNICODE = "0f174da0da14eec655bc61f26fb3b728efd1dfd9"
MANIFEST = ("Pack.app.zip", "SOURCE.txt", "ACCEPTANCE.md", "Start-Pack-Trial.command",
            "trial-launch.py", "trial-upgrade.py",
            *("Hub/" + x for x in ("hub.py", "collaboration_policy.py", "collaboration_store.py",
            "collaboration_task_adapter.py", "room_team.py", "workspace_snapshot.py",
            "workspace_presence.py", "mac-trial.py", "requirements-trial.lock", "wheelhouse.zip",
            "SOURCE-REVISION")))
V1 = "pack-fixture-cache==1.0\n"
APP = "Pack.app"
PROFILE = r"""(version 1)
(allow default)
(deny file-write* (require-all (require-not (subpath (param "PRIVATE"))) (require-not (literal "/dev/null"))))
(deny network-outbound)
(deny process-exec (literal "/usr/bin/open"))
(deny process-exec (regex #"/Pack[.]app/Contents/MacOS/PackApp$"))
"""


def run(args, *, cwd, env, wall=45):
    return subprocess.run([str(x) for x in args], cwd=cwd, env=env, text=True,
                          capture_output=True, check=True, timeout=wall)


def blob(data):
    return hashlib.sha1(f"blob {len(data)}\0".encode("ascii") + data).hexdigest()


def pinned(root, path, pin):
    raw = (root / path).read_bytes()
    assert blob(raw) == pin, "Unexpected source: " + path
    return raw


def gate(root, discovery, unicode, env, cwd):
    for directory, ref in ((root, PRODUCT), (discovery, DISCOVERY), (unicode, UNICODE)):
        assert run(["/usr/bin/git", "-C", directory, "rev-parse", "HEAD"],
                   cwd=cwd, env=env).stdout.strip() == ref
    start = pinned(discovery, "app/Start-Pack-Trial.command", "b53ede549c494d99a9498d44bcb3cf70484004c2")
    launcher = pinned(root, "app/trial-launch.py", "bb715bc1fbe5e4b7ac4b45e033c35cb38162cfa9")
    upgrade = pinned(root, "app/trial-upgrade.py", "d0aefc602f2aed00c6205a1ccd1905f33c314421")
    hub = pinned(root, "hub/mac-trial.py", "f3ee4922d8f308173cd766492e4396dc658b4673")
    moved = pinned(unicode, "app/test-mac-trial.py", "97866085ac93fe084608fa9de58a88638dcbaede")
    return start, launcher, upgrade, hub, moved


def wheel(path):
    name = "pack_fixture_cache"
    metadata = name + "-1.0.dist-info/"
    payload = {name + "/__init__.py": b"VALUE = 731\n",
               metadata + "METADATA": b"Metadata-Version: 2.1\nName: pack-fixture-cache\nVersion: 1.0\n",
               metadata + "WHEEL": b"Wheel-Version: 1.0\nRoot-Is-Purelib: true\nTag: py3-none-any\n"}
    def witness(v):
        return base64.urlsafe_b64encode(hashlib.sha256(v).digest()).decode().rstrip("=")
    records = "".join(f"{p},sha256={witness(v)},{len(v)}\n" for p, v in payload.items())
    payload[metadata + "RECORD"] = (records + metadata + "RECORD,,\n").encode()
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        for member, data in payload.items():
            z.writestr(member, data)
    with zipfile.ZipFile(path, "w") as z:
        z.writestr(name + "-1.0-py3-none-any.whl", buf.getvalue())


def kit_create(work, records):
    kit = work / "fixture kit"
    hub_dir = kit / "Hub"
    hub_dir.mkdir(parents=True)
    app = work / APP
    contents = app / "Contents"
    macos = contents / "MacOS"
    macos.mkdir(parents=True)
    binary = macos / "PackApp"
    info = {"CFBundleIdentifier": "com.cyou.pack.trial", "CFBundleExecutable": binary.name,
            "CFBundlePackageType": "APPL", "CFBundleName": "Synthetic", "LSMinimumSystemVersion": "14.0",
            "PackTrialRevision": PRODUCT}
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    source = work / "inert.c"
    source.write_text("int main(void){return 77;}\n", encoding="ascii")
    env = os.environ.copy()
    run(["/usr/bin/clang", "-arch", "arm64", "-mmacosx-version-min=14.0",
         "-o", binary, source], cwd=work, env=env)
    run(["/usr/bin/codesign", "--force", "--sign", "-", app], cwd=work, env=env)
    run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], cwd=work, env=env)
    run(["/usr/bin/ditto", "-c", "-k", "--keepParent", app, kit / "Pack.app.zip"], cwd=work, env=env)
    start, launch, upgrade, hub, _ = records
    for name, data in (("Start-Pack-Trial.command", start), ("trial-launch.py", launch),
                       ("trial-upgrade.py", upgrade), ("Hub/mac-trial.py", hub),
                       ("Hub/SOURCE-REVISION", (PRODUCT + "\n").encode()),
                       ("Hub/requirements-trial.lock", V1.encode()),
                       ("SOURCE.txt", b"SYNTHETIC TEST FIXTURE: not a Pack product\n"),
                       ("ACCEPTANCE.md", b"Do not start or distribute; use --check/--doctor only.\n")):
        (kit / name).write_bytes(data)
    (kit / "Start-Pack-Trial.command").chmod(0o700)
    wheel(hub_dir / "wheelhouse.zip")
    for name in MANIFEST:
        if not (kit / name).exists():
            (kit / name).write_bytes(b"# Synthetic inert placeholder, never imported.\n")
    manifest = "".join(f"{hashlib.sha256((kit / n).read_bytes()).hexdigest()}  {n}\n" for n in MANIFEST)
    (kit / "SHA256SUMS").write_text(manifest, encoding="ascii")
    return kit


def check_native_trace(stderr, interpreter, entry, option):
    # Match only these three fixed events; never return or emit raw stderr.
    lines = stderr.splitlines()
    assert not any("/opt/homebrew/bin/python3.12" in line or
                   "/Library/Frameworks/Python.framework/Versions/3.12/bin/python3.12" in line
                   for line in lines), "discovery entered an untested fallback"
    probes = [i for i, line in enumerate(lines) if line.startswith("++ ") and
              str(interpreter) in line and " -I -S -B -c " in line]
    builds = [i for i, line in enumerate(lines) if line.startswith("+ ") and
              line.removeprefix("+ ").strip("'\"") == "build=darwin:3.12:arm64"]
    execs = [i for i, line in enumerate(lines) if line.startswith("+ exec ") and
             str(interpreter) in line and " -I " in line and
             str(entry.with_name("trial-launch.py")) in line and line.endswith(" " + option)]
    assert len(probes) == len(builds) == len(execs) == 1 and probes[0] < builds[0] < execs[0], (
        "expected exactly one native probe, native token, then launch with the same binary")


def relocated_check(work, kit, moved):
    # Execute only the pinned Unicode relocation segment; it calls the actual
    # command with each diagnostic argument, then checks ownership/output state.
    top = ast.parse(moved)
    f = next(n for n in top.body if isinstance(n, ast.FunctionDef) and n.name == "main")
    isolated = next(n.body for n in f.body if isinstance(n, ast.With))
    start = next(i for i, n in enumerate(isolated) if isinstance(n, ast.Assign)
                 and isinstance(n.targets[0], ast.Name) and n.targets[0].id == "relocated")
    stop = next(i for i, n in enumerate(isolated) if isinstance(n, ast.Assign)
                and isinstance(n.targets[0], ast.Name) and n.targets[0].id == "stale_cache")
    interpreter = work / "tools/python3.12"
    assert interpreter.is_symlink() and interpreter.samefile(Path(sys.executable).resolve(strict=True))
    assert os.environ["PATH"] == f"{interpreter.parent}:/usr/bin:/bin"
    seen = []

    class TraceOnlyDiagnostic:
        @staticmethod
        def run(args, **options):
            entry, option = Path(args[0]), args[1]
            assert len(args) == 2 and option in ("--check", "--doctor") and option not in seen
            assert entry == work / "搬移后 Pack 试用包/Start-Pack-Trial.command"
            assert options["cwd"] == work / "unrelated launch directory"
            assert options.get("env") is None
            # Invoke the executable itself, as in the original test. Bash
            # consumes SHELLOPTS in this one child's otherwise private env.
            env = dict(os.environ, SHELLOPTS="xtrace", PS4="+ ")
            result = subprocess.run(args, env=env, **options)
            check_native_trace(result.stderr, interpreter, entry, option)
            if option == "--doctor":
                assert "DEPENDENCIES=INSTALL_ON_START" in result.stdout.splitlines()
            seen.append(option)
            return subprocess.CompletedProcess(result.args, result.returncode, result.stdout, "")

    import shutil
    exec(compile(ast.Module(body=isolated[start:stop], type_ignores=[]), "pinned-relocated-block", "exec"),
         dict(root=work, kit=kit, os=os, shutil=shutil, subprocess=TraceOnlyDiagnostic))
    assert seen == ["--check", "--doctor"]
    print("NATIVE DISCOVERY CHECK: exact wrapper used private ARM64 Python 3.12 for probe and --check")
    print("NATIVE DISCOVERY DOCTOR: same ARM64 Python 3.12; local read-only preflight, no dependencies installed")


def main():
    assert __debug__ and sys.platform == "darwin" and platform.machine() == "arm64"
    assert sys.flags.isolated and sys.flags.dont_write_bytecode
    assert sys.implementation.name == "cpython" and sys.version_info[:2] == (3, 12)
    assert os.environ.get("GITHUB_ACTIONS") == "true" and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted"
    tool = Path(sys.executable).resolve(strict=True)
    # Public runner entry takes only three pinned source checkouts; the other
    # arguments are used by the sandbox child, not by a user command.
    if len(sys.argv) == 4:
        args = sys.argv[:]
        try:
            with tempfile.TemporaryDirectory(prefix="pack-native-discovery-", dir=os.environ["RUNNER_TEMP"]) as owner:
                sys.argv = [args[0], "probe", *args[1:], owner]
                main()
        finally:
            sys.argv = args
        return
    mode, root, discovery, unicode, owner = sys.argv[1:]
    root, discovery, unicode, owner = (Path(q).resolve(strict=True) for q in (root, discovery, unicode, owner))
    assert owner.is_relative_to(Path(os.environ["RUNNER_TEMP"]).resolve(strict=True))
    assert owner != Path(os.environ["RUNNER_TEMP"]).resolve(strict=True)
    assert owner.stat().st_uid == os.getuid() and stat.S_IMODE(owner.stat().st_mode) == 0o700
    work = owner / "confined"
    if mode == "probe":
        work.mkdir(mode=0o700)
        outside = owner / "outside-marker"
        outside.write_bytes(b"untouched")
        outside.chmod(0o600)
        profile = owner / "profile.sb"
        profile.write_text(PROFILE, encoding="ascii")
        for path in ("home", "tmp", "tools"):
            (work / path).mkdir(mode=0o700)
        (work / "tools/python3.12").symlink_to(tool)
        env = {"PATH": f"{work}/tools:/usr/bin:/bin", "HOME": str(work / "home"),
               "CFFIXED_USER_HOME": str(work / "home"), "TMPDIR": str(work / "tmp"),
               "CLANG_MODULE_CACHE_PATH": str(work / "tmp"), "LC_ALL": "en_US.UTF-8",
               "GITHUB_ACTIONS": "true", "RUNNER_ENVIRONMENT": "github-hosted", "RUNNER_TEMP": os.environ["RUNNER_TEMP"]}
        cmd = ["/usr/bin/sandbox-exec", "-D", f"PRIVATE={work}", "-f", profile]
        check = ("import errno,pathlib,sys; inside,outside=map(pathlib.Path,sys.argv[1:]); "
                 "inside.write_text('ok');\ntry: outside.write_text('BAD')\n"
                 "except OSError as e: assert e.errno in (errno.EACCES,errno.EPERM)\n"
                 "else: raise SystemExit('write outside isolation succeeded')")
        run([*cmd, tool, "-I", "-B", "-c", check, work / "inside-marker", outside], cwd=work, env=env)
        assert outside.read_bytes() == b"untouched"
        print("CONFINED: owned inside write passed, sibling witness denied", flush=True)
        result = run([*cmd, tool, "-I", "-B", Path(__file__).resolve(), "worker", root, discovery, unicode, owner],
                     cwd=work, env=env, wall=100)
        print(result.stdout, end="")
        return
    assert mode == "worker" and Path.cwd().resolve() == work
    for key in ("HOME", "TMPDIR", "CFFIXED_USER_HOME"):
        assert Path(os.environ[key]).resolve(strict=True).is_relative_to(work)
    # Fail closed even if someone supplies the internal worker arguments
    # directly. This only tries to open the owned witness, never modify it.
    outside = owner / "outside-marker"
    witness = outside.lstat()
    assert stat.S_ISREG(witness.st_mode) and witness.st_uid == os.getuid()
    assert stat.S_IMODE(witness.st_mode) == 0o600 and outside.read_bytes() == b"untouched"
    try:
        fd = os.open(outside, os.O_WRONLY | os.O_NOFOLLOW)
    except OSError as exc:
        assert exc.errno in (errno.EACCES, errno.EPERM)
    else:
        os.close(fd)
        raise SystemExit("Worker is not confined; stop before fixture construction")
    os.umask(0o077)
    records = gate(root, discovery, unicode, os.environ.copy(), work)
    kit = kit_create(work, records)
    relocated_check(work, kit, records[-1])
    print("DISCOVERY COMPLETE: synthetic structure only; no Pack executable, dependency setup, accounts or output kit")


if __name__ == "__main__":
    main()
