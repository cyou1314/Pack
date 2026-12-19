#!/usr/bin/env python3
"""Verify the delivered candidate and manage its local test Hub."""
import argparse
import contextlib
import fcntl
import hashlib
import os
import platform
import plistlib
import re
import runpy
import socket
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import zipfile
from pathlib import Path

BUNDLE_ID = "com.cyou.pack.trial"
HUB_FILES = (
    "hub.py", "collaboration_policy.py", "collaboration_store.py",
    "collaboration_task_adapter.py", "room_team.py", "workspace_snapshot.py", "workspace_presence.py", "mac-trial.py", "requirements-trial.lock",
    "wheelhouse.zip", "SOURCE-REVISION",
)
MANIFEST_FILES = {
    "Pack.app.zip", "SOURCE.txt", "ACCEPTANCE.md", "Start-Pack-Trial.command", "trial-launch.py", "trial-upgrade.py",
    *(f"Hub/{name}" for name in HUB_FILES),
}


def digest(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def verify_manifest(root):
    if (root / "Hub").is_symlink():
        raise ValueError("Hub 目录是符号链接，请重新解压试用包。")
    found = set()
    with (root / "SHA256SUMS").open(encoding="utf-8") as file:
        for line in file:
            checksum, relative = line.split(maxsplit=1)
            relative = relative.strip()
            if relative not in MANIFEST_FILES or relative in found:
                raise ValueError("校验清单与试用包不匹配。")
            path = root / relative
            if path.is_symlink() or not path.is_file() or digest(path) != checksum:
                raise ValueError(f"文件校验失败：{relative}")
            found.add(relative)
    if found != MANIFEST_FILES:
        raise ValueError("试用包缺少必要文件，请重新下载。")


def checked(command, message, *, env=None):
    try:
        subprocess.run(command, check=True, env=env)
    except (OSError, subprocess.CalledProcessError) as error:
        raise RuntimeError(message) from error


def unpack_verified(root, destination):
    verify_manifest(root)
    revision = (root / "Hub/SOURCE-REVISION").read_text(encoding="utf-8").strip()
    if not re.fullmatch(r"[a-f0-9]{40}", revision):
        raise ValueError("测试 Hub 缺少有效的提交编号。")
    if sys.platform != "darwin" or platform.machine() != "arm64":
        raise ValueError("请在 Apple 芯片 Mac 上使用原生终端启动此包。")
    checked(["/usr/bin/ditto", "-x", "-k", root / "Pack.app.zip", destination], "App 解压失败。")
    app = destination / "Pack.app"
    with (app / "Contents/Info.plist").open("rb") as file:
        info = plistlib.load(file)
    if info.get("CFBundleIdentifier") != BUNDLE_ID or info.get("PackTrialRevision") != revision:
        raise ValueError("App 与测试 Hub 的候选提交不匹配。")
    actual = tuple(map(int, platform.mac_ver()[0].split(".")))
    minimum = tuple(map(int, info["LSMinimumSystemVersion"].split(".")))
    if actual < minimum:
        raise ValueError(f"此候选包需要 macOS {info['LSMinimumSystemVersion']} 或更新版本。")
    checked(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], "App 开发签名校验失败。")
    return app


def private_directory(path):
    path.mkdir(mode=0o700, exist_ok=True)
    info = path.lstat()
    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid()
            or stat.S_IMODE(info.st_mode) & 0o077):
        raise ValueError(f"启动目录权限不安全：{path.name}")


@contextlib.contextmanager
def lock_runtime(runtime):
    descriptor = os.open(runtime / "launch.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise RuntimeError("这个试用包已经在运行。请回到原试用窗口。") from error
        yield
    finally:
        os.close(descriptor)


def runtime_app(verified, runtime):
    app = runtime / "Pack.app"
    if not app.exists() and not app.is_symlink():
        with tempfile.TemporaryDirectory(dir=runtime) as stage:
            copy = Path(stage) / "Pack.app"
            checked(["/usr/bin/ditto", verified, copy], "无法保存已校验的试用 App。")
            copy.rename(app)
    if app.is_symlink() or not app.is_dir():
        raise ValueError("试用 App 缓存路径不安全。")
    paths = ("Contents/Info.plist", "Contents/MacOS/PackApp", "Contents/_CodeSignature/CodeResources")
    if any(digest(app / path) != digest(verified / path) for path in paths):
        raise ValueError("缓存 App 与试用包不一致。请在新目录解压同一试用包。")
    checked(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], "缓存 App 签名校验失败。")
    return app


def dependency_receipt(requirements):
    return digest(requirements) + ":" + digest(requirements.with_name("wheelhouse.zip"))


def extract_wheels(archive, directory):
    """Only copy flat wheel filenames from the already verified archive."""
    try:
        with zipfile.ZipFile(archive) as bundle:
            members = bundle.infolist()
            names = {member.filename.casefold() for member in members}
            if not members or len(names) != len(members) or any(
                not re.fullmatch(r"[A-Za-z0-9_.+-]+\.whl", member.filename) for member in members
            ):
                raise ValueError("依赖归档内容不符合预期。请重新下载试用包。")
            for member in members:
                with bundle.open(member) as payload, (directory / member.filename).open("xb") as output:
                    shutil.copyfileobj(payload, output)
    except zipfile.BadZipFile as error:
        raise ValueError("依赖归档无法读取。请重新下载试用包。") from error


def inspect_venv_bin(venv):
    """Distinguish missing executables from an old venv's dangling links."""
    bin_dir = venv / "bin"
    try:
        info = bin_dir.lstat()
    except FileNotFoundError:
        return False
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o022:
        raise ValueError("试用 Python 程序目录不安全。")
    dangling = False
    for name in {"python", "python3", "python3.12", Path(sys._base_executable or sys.executable).name}:
        alias = bin_dir / name
        try:
            info = alias.lstat()
        except FileNotFoundError:
            continue
        if info.st_uid != os.getuid():
            raise ValueError("试用 Python 解释器不属于当前用户。")
        if stat.S_ISLNK(info.st_mode):
            try:
                info = alias.stat()
            except FileNotFoundError:
                dangling = True
                continue
        if not stat.S_ISREG(info.st_mode) or not os.access(alias, os.X_OK):
            raise ValueError("试用 Python 解释器不是可执行文件。")
    return dangling


def validate_dependency_stamp(stamp):
    """Check a venv-specific receipt without creating or following it."""
    try:
        info = stamp.lstat()
    except FileNotFoundError:
        return
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
        raise ValueError("试用依赖标记的路径不安全。")


def hub_python(runtime, requirements):
    # The production caller holds the trial runtime lock during recovery.
    private_directory(runtime)
    venv = runtime / "venv"
    private_directory(venv)
    python = venv / "bin/python"
    # A completion receipt belongs to this venv, not to a previous incarnation.
    stamp = venv / ".pack-requirements-sha256"
    expected = dependency_receipt(requirements)
    validate_dependency_stamp(stamp)
    dangling = inspect_venv_bin(venv)
    rebuild = not python.exists()
    if rebuild and dangling:
        # CPython's venv command leaves existing symlinks in place. Keep the
        # original directory and receipt, then create at the real final path.
        retained = Path(tempfile.mkdtemp(prefix="retained-venv-", dir=runtime))
        venv.rename(retained / "venv")
        venv.mkdir(mode=0o700)
        print("已在本机保留含断开链接的旧 Python 缓存，正在新建缓存。", flush=True)
    if rebuild or not stamp.is_file() or stamp.read_text(encoding="utf-8").strip() != expected:
        # Invalidate before either operation: interrupted venv creation or pip
        # must never leave an apparently successful receipt behind.
        stamp.unlink(missing_ok=True)
        if rebuild:
            checked([sys.executable, "-I", "-m", "venv", venv], "无法创建隔离的 Python 环境。")
        print("正在从试用包安装固定版本的测试 Hub 依赖。", flush=True)
        with tempfile.TemporaryDirectory(prefix="wheels-", dir=runtime) as directory:
            wheels = Path(directory)
            extract_wheels(requirements.with_name("wheelhouse.zip"), wheels)
            checked([python, "-I", "-m", "pip", "--isolated", "install",
                     "--require-virtualenv", "--disable-pip-version-check", "--no-index",
                     "--no-deps", "--only-binary=:all:", "--find-links", wheels, "-r", requirements],
                    "无法从试用包安装依赖。请检查 Python 3.12 是否为 Apple 芯片原生版本。",
                    env=dict(os.environ, PIP_CONFIG_FILE=os.devnull))
        stamp.write_text(expected + "\n", encoding="utf-8")
    return python


@contextlib.contextmanager
def running_hub(python, hub, workspace, log_path, environment=None):
    with log_path.open("w", encoding="utf-8") as output:
        process = subprocess.Popen(
            [python, "-B", "-E", "-s", hub / "mac-trial.py", workspace], env=environment,
            stdout=output, stderr=subprocess.STDOUT,
        )
    try:
        until = time.monotonic() + 60
        while time.monotonic() < until:
            if process.poll() is not None:
                lines = log_path.read_text(encoding="utf-8").splitlines()
                reason = next((line for line in reversed(lines) if line.startswith("Test Hub stopped:")), "")
                raise RuntimeError(f"测试 Hub 启动失败。{reason}")
            if "Test Hub ready" in log_path.read_text(encoding="utf-8"):
                yield
                return
            time.sleep(0.1)
        raise RuntimeError("等待测试 Hub 超时。请查看试用目录中的 Hub 日志。")
    finally:
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=8)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


def stop_launch(_signal, _frame):
    raise KeyboardInterrupt


def preloaded_hub_python(root):
    """Use the enclosing candidate's build-time runtime; never repair or fall back."""
    from importlib.metadata import distributions
    import sysconfig

    runtime = root / "PythonRuntime"
    expected = runtime / "bin/python3.12"
    if (runtime.is_symlink() or not runtime.is_dir()
            or sys.version_info[:3] != (3, 12, 16)
            or sys.platform != "darwin" or platform.machine() != "arm64"):
        raise ValueError("随包 Python 运行时缺失或不匹配，请重新获取候选包。")
    real = expected.resolve(strict=True)
    if (not real.is_relative_to(runtime)
            or Path(sys.executable).resolve(strict=True) != real
            or Path(sys._base_executable).resolve(strict=True) != real
            or Path(sys.base_prefix).resolve(strict=True) != runtime
            or Path(sys.prefix).resolve(strict=True) != runtime):
        raise ValueError("随包 Python 的解释器或工作路径不匹配。")
    library = runtime / "lib/python3.12/site-packages"
    if Path(sysconfig.get_path("purelib")).resolve(strict=True) != library:
        raise ValueError("随包 Python 的依赖路径不匹配。")

    def canonical(name):
        return re.sub(r"[-_.]+", "-", name).lower()

    versions = {}
    for dist in distributions(path=[str(library)]):
        name = dist.metadata.get("Name")
        if not name:
            raise ValueError("随包 Python 的依赖清单无效。")
        key = canonical(name)
        if key in versions:
            raise ValueError("随包 Python 的依赖版本有歧义。")
        versions[key] = dist.version
    required = set()
    for line in (root / "Hub/requirements-trial.lock").read_text(encoding="utf-8").splitlines():
        entry = line.strip()
        if not entry or entry.startswith(("#", "--hash=")):
            continue
        pin = re.fullmatch(r"([A-Za-z0-9_.-]+)==([^\s;#\\]+)(?:\s+(?:--hash=sha256:[a-f0-9]{64}\s*)*\\?)?", entry)
        if not pin or versions.get(canonical(pin[1])) != pin[2]:
            raise ValueError("随包 Python 的预装依赖不匹配，请重新获取候选包。")
        required.add(canonical(pin[1]))
    if not {"fastmcp", "pydantic-core", "uvicorn"} <= required:
        raise ValueError("随包 Python 的预装依赖清单不完整。")
    return real


def doctor(root, scratch, *, preloaded=False):
    """Check the local prerequisites without preparing or opening the trial."""
    unpack_verified(root, scratch)
    print("候选包文件、开发签名及系统版本的结构校验通过；这一步不代表可启动。")
    if not os.access(root, os.W_OK | os.X_OK):
        raise ValueError("试用包所在目录不可写。请解压到当前测试账户拥有的本地目录。")
    def check_private_writable_dir(path, message):
        try:
            info = path.lstat()
        except FileNotFoundError:
            return
        if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid()
                or stat.S_IMODE(info.st_mode) & 0o077
                or not (info.st_mode & stat.S_IWUSR and info.st_mode & stat.S_IXUSR)
                or not os.access(path, os.W_OK | os.X_OK)):
            raise ValueError(message)

    runtime = root / ".trial-runtime"
    try:
        check_private_writable_dir(runtime, "运行缓存目录不安全或不可写。请保留旧目录，并在新目录中解压。")
    except (OSError, ValueError) as error:
        print("DEPENDENCIES=BLOCKED", file=sys.stderr)
        raise ValueError("运行缓存目录不可用。请保留旧目录，并在新目录中重新解压试用包。") from error
    hub = runpy.run_path(str(root / "Hub/mac-trial.py"))
    upgrade = runpy.run_path(str(root / "trial-upgrade.py"))
    revision = (root / "Hub/SOURCE-REVISION").read_text(encoding="utf-8").strip()
    link = upgrade["read_state"](runtime, revision, hub["private_file"])
    workspace = link.live if link else (root / "Pack-Trial")
    if workspace.exists() or workspace.is_symlink():
        if link:
            upgrade["check_switched"](workspace, revision, link, hub)
        else:
            hub["validate_workspace"](workspace, revision)
        check_private_writable_dir(workspace, "试用数据目录不可写。请保留旧目录，并在新目录中解压。")
        database = workspace / "pack.db"
        if not database.stat().st_mode & stat.S_IWUSR or not os.access(database, os.W_OK):
            raise ValueError("试用数据库不可写。请保留旧目录，在测试账户下选择可写目录。")
    with socket.socket() as probe:
        probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            probe.bind(("127.0.0.1", 8794))
        except OSError as error:
            raise ValueError("测试端口 8794 不可用。先确认占用它的服务，再重试；诊断不会关闭任何服务。") from error
    if preloaded:
        preloaded_hub_python(root)
        print("DEPENDENCIES=PRELOADED")
    else:
        venv = runtime / "venv"
        stamp = venv / ".pack-requirements-sha256"
        python = venv / "bin/python"
        try:
            check_private_writable_dir(venv, "试用 Python 缓存异常或不可写。")
            validate_dependency_stamp(stamp)
            dangling = inspect_venv_bin(venv)
            ready = (python.is_file() and stamp.is_file()
                     and stamp.read_text(encoding="utf-8").strip() == dependency_receipt(root / "Hub/requirements-trial.lock"))
            rebuild_on_start = dangling and not python.exists()
        except (OSError, ValueError) as error:
            print("DEPENDENCIES=BLOCKED", file=sys.stderr)
            raise ValueError("试用 Python 缓存不安全、不兼容或不可读。请保留旧目录，并在新目录中重新解压试用包。") from error
        print("DEPENDENCIES=READY" if ready else "DEPENDENCIES=INSTALL_ON_START")
        if rebuild_on_start:
            print("PYTHON_CACHE=REBUILD_ON_START")
            print("旧 Python 解释器链接已失效。正常启动时会保留旧缓存，再从试用包新建缓存；诊断不会修改它。")
        elif not ready:
            print("正常启动时从试用包安装固定依赖。")
    # READY is deliberately local. This diagnostic does not prove a remote
    # coordinator, sign-in, provider reachability, or payment authority.
    print("READINESS_SCOPE=THIS_LOCAL_TRIAL_ONLY")
    print("SHARED_TRUSTED_HUB=UNVERIFIED_DISABLED")
    print("CROSS_DEVICE_PAID_AUTHORITY=NOT_GRANTED")
    print("GOOGLE_AND_PROVIDER_CHECK=NOT_PERFORMED")
    print("已检查本机试用条件；未连接或核验共享中枢、Google 账号或模型服务。本次检查未授予任何跨设备付费权限。")
    print("PACK_TRIAL_DOCTOR=READY")
    return 0


def launch(python, hub, workspace, app, runtime, on_ready):
    with tempfile.TemporaryDirectory(prefix="hub-", dir=runtime) as log_dir:
        log = Path(log_dir) / "hub.log"
        try:
            for attempt in range(2):
                with running_hub(python, hub, workspace, log):
                    if not attempt:
                        on_ready()
                    print("测试 Hub 已就绪，正在打开 Pack 试用。", flush=True)
                    checked(["/usr/bin/open", "-n", "-W", "-a", app, "--args",
                             "--pack-trial-workspace", workspace], "无法打开 Pack 试用。")
                if not (workspace / ".pack-restore-request").is_file():
                    break
        except RuntimeError:
            output = runtime / "hub-last-error.log"
            if log.is_file() and not output.is_symlink():
                shutil.copyfile(log, output)
                print(f"启动日志：{output}", file=sys.stderr)
            raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true", help="verify the archive without starting Pack")
    mode.add_argument("--doctor", action="store_true", help="check readiness without starting or initializing the trial")
    mode.add_argument("--upgrade-from", metavar="PACK_TRIAL", help="prepare and adopt the selected previous trial workspace")
    mode.add_argument("--rollback-upgrade", action="store_true", help="return to the previous workspace before launching this version")
    parser.add_argument("--preloaded-runtime", action="store_true", help="use verified candidate build-time Python and wheels")
    args = parser.parse_args()
    if args.preloaded_runtime and (args.upgrade_from or args.rollback_upgrade):
        parser.error("候选预装运行时不支持试用工作区迁移。")
    root = Path(__file__).resolve().parent
    os.umask(0o077)
    try:
        if sys.version_info[:2] != (3, 12):
            raise ValueError("请用 Python 3.12 启动此试用包。")
        with tempfile.TemporaryDirectory(prefix="pack-trial-verify-") as directory:
            if args.doctor:
                return doctor(root, Path(directory), preloaded=args.preloaded_runtime)
            verified = unpack_verified(root, Path(directory))
            bundled = preloaded_hub_python(root) if args.preloaded_runtime else None
            if args.check:
                print("试用包校验通过。")
                return 0
            signal.signal(signal.SIGTERM, stop_launch)
            signal.signal(signal.SIGHUP, stop_launch)
            runtime = root / ".trial-runtime"
            private_directory(runtime)
            with lock_runtime(runtime):
                hub_path = root / "Hub/mac-trial.py"
                hub = runpy.run_path(str(hub_path))
                upgrade = runpy.run_path(str(root / "trial-upgrade.py"))
                revision = (root / "Hub/SOURCE-REVISION").read_text(encoding="utf-8").strip()
                link = upgrade["read_state"](runtime, revision, hub["private_file"])
                if args.upgrade_from:
                    workspace = upgrade["source_workspace"](args.upgrade_from)
                else:
                    workspace = link.live if link else (root / "Pack-Trial")
                with upgrade["lock_workspace"](root, workspace, private_directory, lock_runtime):
                    if args.rollback_upgrade:
                        restored = upgrade["rollback"](runtime, revision, link, hub)
                        print(f"已恢复原版工作区：{restored}")
                        return 0
                    if args.upgrade_from:
                        def prepare(snapshot):
                            python = hub_python(runtime, root / "Hub/requirements-trial.lock")
                            checked([python, "-B", "-E", "-s", hub_path, "--prepare-upgrade", snapshot],
                                    "副本升级校验失败，原试用数据未切换。")
                        receipt = upgrade["upgrade"](root, runtime, workspace, revision, link, hub, prepare)
                        print(f"已关联原工作区：{receipt.live}")
                        print(f"旧版快照：{receipt.backup}")
                        print("现在可以打开本试用包。首次打开前可执行 --rollback-upgrade。")
                        return 0
                    if link:
                        upgrade["check_switched"](workspace, revision, link, hub)
                    python = bundled if bundled is not None else hub_python(runtime, root / "Hub/requirements-trial.lock")
                    app = runtime_app(verified, runtime)
                    link = upgrade["mark_starting"](workspace, runtime, revision, link, hub)
                    launch(python, root / "Hub", workspace, app, runtime,
                           lambda: upgrade["mark_opened"](workspace, runtime, revision, link, hub))
    except KeyboardInterrupt:
        print("\n试用启动已停止。")
        return 130
    except (OSError, ValueError, RuntimeError) as error:
        if args.doctor:
            print("PACK_TRIAL_DOCTOR=BLOCKED", file=sys.stderr)
        print(error, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
