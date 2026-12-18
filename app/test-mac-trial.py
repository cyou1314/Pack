#!/usr/bin/env python3
"""Exercise the packaged Hub without a Mac user session or real provider keys."""
import asyncio
import json
import os
import re
import runpy
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile
from unittest import mock
from pathlib import Path


URL = "http://127.0.0.1:8794/mcp"


async def snapshot(path):
    from fastmcp import Client
    from fastmcp.client.transports import StreamableHttpTransport

    config = json.loads(path.read_text(encoding="utf-8"))
    assert config["hubUrl"] == URL
    results = []
    for key, tool, args in (
        ("token", "room_list", {}),
        ("ownerToken", "collaboration_executor_status", {}),
        ("ownerToken", "room_read_new", {"room": "pack-main"}),
    ):
        transport = StreamableHttpTransport(URL, headers={"Authorization": f"Bearer {config[key]}"})
        async with Client(transport) as client:
            result = await client.call_tool(tool, args)
            payload = result.structured_content
            results.append(payload if payload is not None else json.loads(result.content[0].text))
    rooms, owner, history = results
    assert any(room["name"] == "pack-main" for room in rooms["rooms"])
    assert owner["available"] is True and owner["owner_id"] > 0
    messages = [(row["id"], row["author"], row["body"]) for row in history["messages"] if row["author"] == "owner"]
    assert len(messages) == 1 and messages[0][2].startswith("首次协作试用")
    return owner["owner_id"], messages[0][0]


def recovery_checks(root, launcher, hub_script):
    # No network, package installation or existing user state in these faults.
    runtime = root / "venv recovery"
    runtime.mkdir(mode=0o700)
    req = root / "requirements.fixture"
    req.write_text("fixture", encoding="utf-8")
    with zipfile.ZipFile(root / "wheelhouse.zip", "w") as archive:
        archive.writestr("fixture-1.0-py3-none-any.whl", b"fixture")
    prepare = launcher["hub_python"]
    old_stamp = runtime / "python-requirements-sha256"
    old_stamp.write_text(launcher["digest"](req) + "\n", encoding="utf-8")
    stamp = runtime / "venv/.pack-requirements-sha256"
    calls = []
    fail = False

    def checked(args, message, *, env=None):
        action = args[args.index("-m") + 1]
        calls.append(action)
        if action == "venv":
            (runtime / "venv/bin").mkdir(exist_ok=True)
            interpreter = runtime / "venv/bin/python"
            interpreter.touch()
            interpreter.chmod(0o700)
        elif action == "pip":
            assert "--no-index" in args and env["PIP_CONFIG_FILE"] == os.devnull
            wheel_dir = args[args.index("--find-links") + 1]
            assert (wheel_dir / "fixture-1.0-py3-none-any.whl").is_file()
            if fail:
                raise RuntimeError("simulated pip failure")

    with mock.patch.dict(prepare.__globals__, checked=checked):
        python = prepare(runtime, req)
        assert calls == ["venv", "pip"]
        # Interpreter lost but a venv-local stamp as well as the old external
        # one survive. Failed reinstall must leave neither a usable new receipt
        # nor a reason to skip pip on retry.
        python.unlink()
        fail = True
        try:
            prepare(runtime, req)
        except RuntimeError as error:
            assert str(error) == "simulated pip failure"
        else:
            raise AssertionError("install failure did not propagate")
        assert not stamp.exists() and old_stamp.is_file()
        fail = False
        prepare(runtime, req)
        prepare(runtime, req)
        assert calls == ["venv", "pip", "venv", "pip", "pip"]

        # Old base Python moved: its link entry survived but can no longer run.
        python.unlink()
        lost = runtime / "unavailable previous Python"
        python.symlink_to(lost)
        (python.parent / "python3.12").symlink_to(lost)
        broken_receipt = stamp.read_bytes()
        fail = True
        try:
            prepare(runtime, req)
        except RuntimeError as error:
            assert str(error) == "simulated pip failure"
        else:
            raise AssertionError("repair did not attempt an offline install")
        retained, = runtime.glob("retained-venv-*")
        previous = retained / "venv"
        assert stat.S_IMODE(retained.stat().st_mode) == 0o700
        assert (previous / "bin/python").readlink() == lost
        assert (previous / "bin/python3.12").readlink() == lost
        assert (previous / stamp.name).read_bytes() == broken_receipt
        assert not os.path.lexists(stamp)
        fail = False
        assert prepare(runtime, req) == python and prepare(runtime, req) == python
        assert calls == ["venv", "pip", "venv", "pip", "pip", "venv", "pip", "pip"]
        assert list(runtime.glob("retained-venv-*")) == [retained]
        assert (previous / stamp.name).read_bytes() == broken_receipt
        assert old_stamp.is_file()
        print("PASS stale Python cache: retain old links and receipt, retry offline, no second rebuild")

        # Never repair through a bin symlink or a symlinked receipt.
        foreign = root / "not the cache"
        foreign.mkdir(mode=0o700)
        marker = foreign / "keep"
        marker.write_bytes(b"unchanged")
        unsafe = root / "unsafe Python cache"
        (unsafe / "venv").mkdir(parents=True, mode=0o700)
        unsafe.chmod(0o700)
        bin_link = unsafe / "venv/bin"
        bin_link.symlink_to(foreign, target_is_directory=True)
        try:
            prepare(unsafe, req)
        except ValueError as error:
            assert "程序目录不安全" in str(error)
        else:
            raise AssertionError("repair followed a foreign bin symlink")
        assert bin_link.is_symlink()
        unsafe_stamp_root = root / "unsafe Python receipt"
        (unsafe_stamp_root / "venv").mkdir(parents=True, mode=0o700)
        unsafe_stamp_root.chmod(0o700)
        stamp_link = unsafe_stamp_root / "venv" / stamp.name
        stamp_link.symlink_to(marker)
        try:
            prepare(unsafe_stamp_root, req)
        except ValueError as error:
            assert "试用依赖标记的路径不安全" in str(error)
        else:
            raise AssertionError("repair followed a foreign receipt symlink")
        assert stamp_link.is_symlink() and marker.read_bytes() == b"unchanged"
        assert not list(unsafe.glob("retained-venv-*"))
        assert not list(unsafe_stamp_root.glob("retained-venv-*"))
        assert calls == ["venv", "pip", "venv", "pip", "pip", "venv", "pip", "pip"]

    script = runpy.run_path(str(hub_script))
    resolve = script["resolve_workspace"]
    state = root / "recover interrupted run"
    rev = "f" * 40
    attempts = []

    def write_fixture(_listener, stage, revision):
        attempts.append(stage)
        write = script["write_new"]
        write(stage / "pack.db", "synthetic data")
        if len(attempts) == 1:
            raise RuntimeError("simulated interruption")
        write(stage / ".dispatcher_token", "fixture")
        write(stage / script["CONFIG"], json.dumps({"hubUrl": script["URL"]}))
        write(stage / script["INSTANCE_ID"], "a" * 32)
        write(stage / script["MARKER"], revision)

    with mock.patch.dict(resolve.__globals__, bootstrap=write_fixture):
        try:
            resolve(None, state, rev)
        except RuntimeError as error:
            assert str(error) == "simulated interruption"
        else:
            raise AssertionError("incomplete staging was published")
        assert not state.exists()
        resolve(None, state, rev)
        resolve(None, state, rev)
        assert len(attempts) == 2 and attempts[0] != attempts[1]
        assert (attempts[0] / "pack.db").read_text() == "synthetic data"
        assert not attempts[1].exists() and (state / script["MARKER"]).read_text() == rev

    collision = root / "appeared during bootstrap"

    def create_collision(listener, stage, revision):
        write_fixture(listener, stage, revision)
        collision.mkdir(mode=0o700)

    with mock.patch.dict(resolve.__globals__, bootstrap=create_collision):
        try:
            resolve(None, collision, rev)
        except FileExistsError:
            pass
        else:
            raise AssertionError("unrelated empty directory was replaced")
        assert not list(collision.iterdir()) and (attempts[-1] / "pack.db").is_file()


def main():
    kit = Path(sys.argv[1]).resolve(strict=True)
    hub = kit / "Hub"
    launcher = runpy.run_path(str(kit / "trial-launch.py"))
    run_hub = launcher["running_hub"]
    with tempfile.TemporaryDirectory(prefix="pack-trial-fixture-") as directory:
        root = Path(directory)
        recovery_checks(root, launcher, hub / "mac-trial.py")
        tampered = root / "tampered"
        shutil.copytree(kit, tampered)
        (tampered / "Hub/SOURCE-REVISION").write_text("wrong", encoding="utf-8")
        check = subprocess.run([sys.executable, tampered / "trial-launch.py", "--check"],
                               capture_output=True, text=True, timeout=15)
        assert check.returncode != 0 and "Hub/SOURCE-REVISION" in check.stderr, check.stderr
        assert not (tampered / "Pack-Trial").exists()
        assert not (tampered / ".trial-runtime").exists()
        shutil.copyfile(hub / "SOURCE-REVISION", tampered / "Hub/SOURCE-REVISION")
        with (tampered / "Hub/wheelhouse.zip").open("ab") as archive:
            archive.write(b"tampered")
        check = subprocess.run([sys.executable, tampered / "trial-launch.py", "--check"],
                               capture_output=True, text=True, timeout=15)
        assert check.returncode != 0 and "Hub/wheelhouse.zip" in check.stderr, check.stderr
        assert not (tampered / ".trial-runtime").exists()

        assert not (kit / "Pack-Trial").exists() and not (kit / ".trial-runtime").exists()
        # Run the distributed command itself on untouched media. A green
        # doctor must not create the real trial, contact Google, or grant live dispatch.
        initial = subprocess.run([str(kit / "Start-Pack-Trial.command"), "--doctor"],
                                 capture_output=True, text=True, timeout=30, check=True)
        expected_scope = {
            "READINESS_SCOPE=THIS_LOCAL_TRIAL_ONLY", "SHARED_TRUSTED_HUB=UNVERIFIED_DISABLED",
            "CROSS_DEVICE_PAID_AUTHORITY=NOT_GRANTED", "GOOGLE_AND_PROVIDER_CHECK=NOT_PERFORMED",
            "PACK_TRIAL_DOCTOR=READY",
        }
        assert expected_scope <= set(initial.stdout.splitlines()), initial.stdout + initial.stderr
        assert not (kit / "Pack-Trial").exists() and not (kit / ".trial-runtime").exists()
        print("PASS local trial preflight: no workspace writes, shared scope unverified, no cross-device paid authority")
        stale_cache = root / "invalid cache"
        shutil.copytree(kit, stale_cache)
        cache = stale_cache / ".trial-runtime"
        cache.mkdir(mode=0o700)
        (cache / "venv").write_text("preserve this unrelated file", encoding="utf-8")
        doctor = subprocess.run([str(stale_cache / "Start-Pack-Trial.command"), "--doctor"],
                                capture_output=True, text=True, timeout=30)
        assert doctor.returncode == 1 and "PACK_TRIAL_DOCTOR=BLOCKED" in doctor.stderr, doctor.stderr
        assert "Python 缓存" in doctor.stderr
        assert "READINESS_SCOPE=" not in doctor.stdout and "PACK_TRIAL_DOCTOR=READY" not in doctor.stdout
        assert (cache / "venv").read_text(encoding="utf-8") == "preserve this unrelated file"
        assert not (stale_cache / "Pack-Trial").exists()
        runtime = root / "private-runtime"
        runtime.mkdir(mode=0o700)
        unpacked = root / "verify app"
        unpacked.mkdir()
        verified = launcher["unpack_verified"](kit, unpacked)
        with launcher["lock_runtime"](runtime):
            cached = launcher["runtime_app"](verified, runtime)
            assert launcher["runtime_app"](verified, runtime) == cached
            try:
                with launcher["lock_runtime"](runtime):
                    raise AssertionError("a second launcher acquired the same workspace lock")
            except RuntimeError as error:
                assert "已经在运行" in str(error)
        trial_python = launcher["hub_python"](runtime, hub / "requirements-trial.lock")
        stamp = runtime / "venv/.pack-requirements-sha256"
        stamp_time = stamp.stat().st_mtime_ns
        assert launcher["hub_python"](runtime, hub / "requirements-trial.lock") == trial_python
        assert stamp.stat().st_mtime_ns == stamp_time

        state = root / "trial with spaces"
        config = state / "config.json"
        log = root / "hub.log"
        unrelated = root / "existing"
        unrelated.mkdir(mode=0o700)
        (unrelated / "keep.txt").write_text("data", encoding="utf-8")
        denied = subprocess.run([sys.executable, str(hub / "mac-trial.py"), str(unrelated)],
                                capture_output=True, text=True, timeout=12)
        assert denied.returncode != 0 and sorted(p.name for p in unrelated.iterdir()) == ["keep.txt"]
        proxy_env = {**os.environ, "HTTP_PROXY": "http://127.0.0.1:1",
                     "ALL_PROXY": "http://127.0.0.1:1", "NO_PROXY": "", "no_proxy": ""}
        with run_hub(trial_python, hub, state, log, proxy_env):
            assert stat.S_IMODE(config.stat().st_mode) == 0o600
            assert stat.S_IMODE(state.stat().st_mode) == 0o700
            original = config.read_bytes()
            ident = (state / ".pack-trial-id").read_text(encoding="utf-8")
            assert re.fullmatch(r"[a-f0-9]{32}\n", ident)
            before = asyncio.run(snapshot(config))
            doctor = subprocess.run([str(kit / "Start-Pack-Trial.command"), "--doctor"],
                                    capture_output=True, text=True, timeout=30)
            assert doctor.returncode == 1, doctor.stdout + doctor.stderr
            assert "PACK_TRIAL_DOCTOR=BLOCKED" in doctor.stderr and "8794" in doctor.stderr
            assert not (kit / "Pack-Trial").exists() and not (kit / ".trial-runtime").exists()
            blocked = root / "port collision"
            collision = subprocess.run([sys.executable, str(hub / "mac-trial.py"), str(blocked)],
                                       capture_output=True, text=True, timeout=12)
            assert collision.returncode != 0 and "8794" in collision.stderr and not blocked.exists()
        with run_hub(trial_python, hub, state, log):
            assert config.read_bytes() == original
            assert (state / ".pack-trial-id").read_text(encoding="utf-8") == ident
            assert asyncio.run(snapshot(config)) == before
        read_only_kit = root / "read only database"
        shutil.copytree(kit, read_only_kit)
        copied_state = read_only_kit / "Pack-Trial"
        shutil.copytree(state, copied_state)
        database = copied_state / "pack.db"
        database.chmod(0o400)
        saved_database = database.read_bytes()
        doctor = subprocess.run([str(read_only_kit / "Start-Pack-Trial.command"), "--doctor"],
                                capture_output=True, text=True, timeout=30)
        assert doctor.returncode == 1 and "PACK_TRIAL_DOCTOR=BLOCKED" in doctor.stderr, doctor.stderr
        assert "试用数据库不可写" in doctor.stderr
        assert database.read_bytes() == saved_database and stat.S_IMODE(database.stat().st_mode) == 0o400
        assert not (read_only_kit / ".trial-runtime").exists()
        (state / ".pack-trial-revision").write_text("0" * 40 + "\n", encoding="utf-8")
        rejected = subprocess.run([sys.executable, str(hub / "mac-trial.py"), str(state)],
                                  capture_output=True, text=True, timeout=12)
        assert rejected.returncode != 0 and "another candidate" in rejected.stderr
        assert config.read_bytes() == original
    print("PASS archive and wheel tamper rejection, verified App cache, launch lock, offline dependencies and isolated restart")


if __name__ == "__main__":
    main()
