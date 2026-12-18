#!/usr/bin/env python3
"""Portable --doctor cache regression; no Pack App or external calls."""
import contextlib
import io
import os
from pathlib import Path
import runpy
import socket
import stat
import sys
import tempfile
from unittest import mock


def tree_state(root):
    # Reads may update atime. Compare ownership, mode, inode, mtime and contents.
    state = {}
    for path in sorted(root.rglob("*")):
        info = path.lstat()
        if stat.S_ISLNK(info.st_mode):
            data = os.readlink(path)
        elif stat.S_ISREG(info.st_mode):
            try:
                data = path.read_bytes()
            except PermissionError:
                data = ("unreadable", info.st_size)
        else:
            data = None
        state[path.relative_to(root)] = (info.st_ino, info.st_uid, info.st_mode, info.st_mtime_ns, info.st_ctime_ns, data)
    return state


def run_doctor(launcher, kit, case_root):
    out, err = io.StringIO(), io.StringIO()
    before = tree_state(case_root)

    def forbidden(*args, **kwargs):
        raise AssertionError("read-only doctor crossed a startup or install boundary")

    def read_module(path):
        if Path(path).name == "mac-trial.py":
            return {"private_file": forbidden}
        assert Path(path).name == "trial-upgrade.py"
        return {"read_state": lambda *_: None}

    probe = mock.MagicMock()
    probe.__enter__.return_value = probe
    probe.__exit__.return_value = False
    main = launcher["main"]
    with (mock.patch.dict(main.__globals__, __file__=str(kit / "trial-launch.py"),
                          unpack_verified=lambda *_: None, checked=forbidden, hub_python=forbidden,
                          runtime_app=forbidden, launch=forbidden),
          mock.patch.object(runpy, "run_path", side_effect=read_module),
          mock.patch.object(socket, "socket", return_value=probe),
          mock.patch.object(sys, "argv", ["trial-launch.py", "--doctor"]),
          mock.patch.object(sys, "version_info", (3, 12)),
          mock.patch.object(os, "umask"),
          contextlib.redirect_stdout(out), contextlib.redirect_stderr(err)):
        result = main()
    assert tree_state(case_root) == before, "doctor changed fixture paths, modes, receipt or links"
    return result, set(out.getvalue().splitlines()), set(err.getvalue().splitlines())


def case(root, name, launcher, mode):
    where = root / name
    kit = where / "isolated trial"
    hub = kit / "Hub"
    hub.mkdir(parents=True, mode=0o700)
    (hub / "SOURCE-REVISION").write_text("1" * 40 + "\n", encoding="ascii")
    lock = hub / "requirements-trial.lock"
    lock.write_text("unused-offline-fixture==1.0\n", encoding="ascii")
    lock.with_name("wheelhouse.zip").write_bytes(b"inert dependency receipt fixture")
    if mode != "fresh":
        runtime = kit / ".trial-runtime"
        runtime.mkdir(mode=0o700)
        venv = runtime / "venv"
        venv.mkdir(mode=0o700)
        bin_dir = venv / "bin"
        if mode == "bin-link":
            outside = where / "not the venv"
            outside.mkdir(mode=0o700)
            bin_dir.symlink_to(outside, target_is_directory=True)
        else:
            bin_dir.mkdir(mode=0o700)
        python = bin_dir / "python"
        if mode == "dangling":
            python.symlink_to(where / "missing previous interpreter")
        else:
            python.write_bytes(b"not a real executable; doctor must not execute it\n")
            python.chmod(0o700)
        stamp = venv / ".pack-requirements-sha256"
        stamp.write_text(launcher["dependency_receipt"](lock) + "\n", encoding="ascii")
        if mode == "shared-bin":
            bin_dir.chmod(0o722)
        elif mode == "unsafe-runtime":
            runtime.chmod(0o755)
        elif mode == "unsafe-alias":
            alias = bin_dir / "python3.12"
            alias.write_bytes(b"non-executable alias\n")
            alias.chmod(0o600)
        elif mode == "receipt-link":
            target = where / "another receipt"
            stamp.rename(target)
            stamp.symlink_to(target)
        elif mode == "unreadable-receipt":
            stamp.chmod(0)
            if os.access(stamp, os.R_OK):
                stamp.chmod(0o600)
                return None
    try:
        return run_doctor(launcher, kit, where)
    finally:
        if mode == "unreadable-receipt":
            stamp.chmod(0o600)


def main():
    launcher = runpy.run_path(str(Path(__file__).with_name("trial-launch.py")))
    with tempfile.TemporaryDirectory(prefix="pack-doctor-cache-fixture-") as temp:
        root = Path(temp)
        result, out, err = case(root, "pristine", launcher, "fresh")
        assert result == 0 and not err and "PACK_TRIAL_DOCTOR=READY" in out
        assert "DEPENDENCIES=INSTALL_ON_START" in out and "PYTHON_CACHE=REBUILD_ON_START" not in out
        assert {"READINESS_SCOPE=THIS_LOCAL_TRIAL_ONLY", "SHARED_TRUSTED_HUB=UNVERIFIED_DISABLED",
                "CROSS_DEVICE_PAID_AUTHORITY=NOT_GRANTED", "GOOGLE_AND_PROVIDER_CHECK=NOT_PERFORMED"} <= out
        assert "候选包文件、开发签名及系统版本的结构校验通过；这一步不代表可启动。" in out
        result, out, err = case(root, "healthy", launcher, "healthy")
        assert result == 0 and not err and "PACK_TRIAL_DOCTOR=READY" in out
        assert "DEPENDENCIES=READY" in out and "PYTHON_CACHE=REBUILD_ON_START" not in out
        result, out, err = case(root, "old interpreter removed", launcher, "dangling")
        assert result == 0 and not err and "PACK_TRIAL_DOCTOR=READY" in out
        assert "DEPENDENCIES=INSTALL_ON_START" in out and "DEPENDENCIES=READY" not in out
        assert "PYTHON_CACHE=REBUILD_ON_START" in out
        for problem in ("bin-link", "shared-bin", "unsafe-alias", "receipt-link", "unsafe-runtime"):
            assert_blocked(case(root, problem, launcher, problem))
        # Root runs can read mode-000 files. Test the ordinary user's permission
        # failure only when the current OS user actually cannot read that file.
        denied = case(root, "unreadable receipt", launcher, "unreadable-receipt")
        if denied is not None:
            assert_blocked(denied)
    print("PASS read-only doctor cache: pristine, ready, rebuild and blocked receipts; fixture bytes and links unchanged")


def assert_blocked(observation):
    result, out, err = observation
    assert result == 1 and "PACK_TRIAL_DOCTOR=BLOCKED" in err
    assert "DEPENDENCIES=BLOCKED" in err
    assert "PACK_TRIAL_DOCTOR=READY" not in out and "DEPENDENCIES=READY" not in out
    assert any("保留旧目录" in line and "重新解压" in line for line in err)


if __name__ == "__main__":
    main()
