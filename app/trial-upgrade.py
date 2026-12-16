"""Switch the live, uniquely identified trial workspace between compatible builds."""
import contextlib
import dataclasses
import hashlib
import json
import os
import re
import shutil
import socket
import stat
import tempfile
import uuid
from pathlib import Path

STATE = "workspace-upgrade.json"
WORKSPACE = "Pack-Trial"
MARKER = ".pack-trial-revision"
LAYOUT = ".pack-trial-layout"
SNAPSHOT_PREFIX = ".Pack-Trial.upgrade-"
TRANSACTION = ".pack-trial-upgrade-transaction"
# Published pre-layout trial candidates with the same single-owner workspace contract.
LEGACY_REVISIONS = {
    "f14000ff7a05db2489b8dc2bed3a2a084a8c3c0e",
    "727cc4592a2612cc615dc0f8b048ce9ffbb504ac",
    "c8cd32f9114c8ce0f655d00fbf69fc67057cc1a2",
    "aa714951588b781fe39b2372ff121612772f6a40",
}


@dataclasses.dataclass(frozen=True)
class Handover:
    workspace: str
    snapshot: str
    source_revision: str
    target_revision: str
    instance_id: str
    opened: bool = False
    source_digest: str | None = None
    prepared_digest: str | None = None
    transaction_id: str | None = None
    opening: bool = False

    @property
    def live(self):
        return Path(self.workspace)

    @property
    def backup(self):
        return self.live.parent / self.snapshot


def source_workspace(value):
    path = Path(value).expanduser().absolute()
    if path.name != WORKSPACE or path.is_symlink() or not path.is_dir():
        raise ValueError("请选择旧试用包里的 Pack-Trial 数据目录。")
    return path.resolve(strict=True)


def read_state(runtime, revision, private_file):
    path = runtime / STATE
    try:
        private_file(path)
    except FileNotFoundError:
        return None
    if path.stat().st_size > 8192:
        raise ValueError("升级记录大小异常，已保留原目录。")
    try:
        state = Handover(**json.loads(path.read_text(encoding="utf-8")))
        for digest in (state.source_digest, state.prepared_digest):
            if digest is not None and not re.fullmatch(r"[a-f0-9]{64}", digest):
                raise ValueError
        if (state.transaction_id is not None
                and not re.fullmatch(r"[a-f0-9]{32}", state.transaction_id)):
            raise ValueError
        if (type(state.opened) is not bool or type(state.opening) is not bool
                or (state.opened and state.opening) or state.target_revision != revision
                or state.source_revision == revision
                or not re.fullmatch(r"[a-f0-9]{40}", state.source_revision)
                or not re.fullmatch(r"[a-f0-9]{32}", state.instance_id)
                or not re.fullmatch(re.escape(SNAPSHOT_PREFIX) + r"[a-z0-9_]+", state.snapshot)
                or source_workspace(state.workspace) != state.live):
            raise ValueError
    except (TypeError, ValueError) as error:
        raise ValueError("升级记录与试用包或原目录不匹配。") from error
    return state


def private_replace(path, data):
    descriptor, temporary = tempfile.mkstemp(prefix=".upgrade-", dir=path.parent)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as file:
            file.write(data)
            file.flush()
            os.fsync(file.fileno())
        os.replace(temporary, path)
        folder = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            os.fsync(folder)
        finally:
            os.close(folder)
    finally:
        Path(temporary).unlink(missing_ok=True)


def write_state(runtime, state):
    private_replace(runtime / STATE, json.dumps(dataclasses.asdict(state)))


@contextlib.contextmanager
def lock_workspace(root, workspace, private_directory, lock_runtime):
    if workspace.parent == root:
        yield
        return
    # All versions sharing this workspace use the original kit's lock. Legacy
    # launchers already honor that lock even though they do not read handovers.
    original_runtime = workspace.parent / ".trial-runtime"
    private_directory(original_runtime)
    with lock_runtime(original_runtime):
        yield


@contextlib.contextmanager
def idle_port():
    # Catch a surviving Hub whose launcher lost its lock. Keep the port bound
    # during the copy and database migration without accepting any connection.
    with socket.socket() as probe:
        probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            probe.bind(("127.0.0.1", 8794))
        except OSError as error:
            raise ValueError("测试端口仍在使用。请退出旧试用版并确认测试 Hub 已关闭。") from error
        yield


def check_identity(validate, path, revision, identity):
    if validate(path, revision) != identity:
        raise ValueError("工作区身份和升级记录不匹配，数据保留原样。")


def source_revision(workspace, private_file, validate):
    revision = private_file(workspace / MARKER).read_text(encoding="utf-8").strip()
    if not re.fullmatch(r"[a-f0-9]{40}", revision):
        raise ValueError("原工作区的候选版本标记无效。")
    identity = validate(workspace, revision)
    try:
        version = private_file(workspace / LAYOUT).read_text(encoding="utf-8").strip()
    except FileNotFoundError:
        version = "1" if revision in LEGACY_REVISIONS else ""
    if version != "1":
        raise ValueError("这个试用数据格式尚未纳入升级支持，已保留原目录。")
    return revision, identity


def workspace_digest(root):
    """Pin the logical directory tree, including SQLite sidecars and local receipts."""
    def stamp(info):
        return (info.st_dev, info.st_ino, info.st_mode, info.st_uid,
                info.st_size, info.st_mtime_ns, info.st_ctime_ns)

    def visit(path, parent=None):
        before = os.stat(path, dir_fd=parent, follow_symlinks=False)
        is_directory = stat.S_ISDIR(before.st_mode)
        if before.st_uid != os.getuid() or not (is_directory or stat.S_ISREG(before.st_mode)):
            raise ValueError("无法核对升级目录中的项目；未切换工作区。")
        result = hashlib.sha256(b"directory" if is_directory else b"file")
        result.update(stat.S_IMODE(before.st_mode).to_bytes(4, "big"))
        flags = os.O_RDONLY | os.O_NOFOLLOW | (os.O_DIRECTORY if is_directory else os.O_NONBLOCK)
        fd = os.open(path, flags, dir_fd=parent)
        try:
            if stamp(os.fstat(fd)) != stamp(before):
                raise ValueError("读取时文件已变化；未切换工作区。")
            if is_directory:
                for name in sorted(map(os.fsencode, os.listdir(fd))):
                    result.update(len(name).to_bytes(4, "big"))
                    result.update(name)
                    result.update(visit(name, fd))
            else:
                with os.fdopen(fd, "rb", closefd=False) as stream:
                    result.update(hashlib.file_digest(stream, "sha256").digest())
            if (stamp(os.fstat(fd)) != stamp(before)
                    or stamp(os.stat(path, dir_fd=parent, follow_symlinks=False)) != stamp(before)):
                raise ValueError("核对期间目录内容已变化；未切换工作区。")
        finally:
            os.close(fd)
        return result.digest()

    return visit(root).hex()


def copy_workspace(source, target):
    def check_entries(directory, names):
        for name in names:
            metadata = (Path(directory) / name).lstat()
            if metadata.st_uid != os.getuid() or not (
                stat.S_ISDIR(metadata.st_mode) or stat.S_ISREG(metadata.st_mode)
            ):
                raise ValueError(f"工作区包含无法安全复制的项目：{name}")
        # SQLite rebuilds its process-local WAL index for the staged copy.
        return {"pack.db-shm"} if Path(directory) == source else set()

    shutil.copytree(source, target, ignore=check_entries, dirs_exist_ok=True)


def check_transaction(path, state, private_file):
    message = "当前工作区不属于这份试用包的升级记录。已保留原数据和升级副本，请从完成切换的试用包打开。"
    try:
        owner = private_file(path / TRANSACTION)
        if (not state.transaction_id or owner.stat().st_size != 33
                or owner.read_text(encoding="ascii") != state.transaction_id + "\n"):
            raise ValueError
    except (OSError, ValueError):
        raise ValueError(message) from None


def check_switched(workspace, revision, state, hub, *, verify_backup=False):
    validate = hub["validate_workspace"]
    check_identity(validate, workspace, revision, state.instance_id)
    check_transaction(workspace, state, hub["private_file"])
    if verify_backup or not (state.opened or state.opening):
        check_identity(validate, state.backup, state.source_revision, state.instance_id)
    if verify_backup and (not state.source_digest or workspace_digest(state.backup) != state.source_digest):
        raise ValueError("旧版备份已变化或无法证实完整，已保留两份数据，不会继续切换或启动。")


def upgrade(root, runtime, workspace, revision, state, hub, prepare):
    if workspace.parent == root or workspace in root.parents or root in workspace.parents:
        raise ValueError("请将新版试用包解压到原数据目录以外的独立目录。")
    if os.path.lexists(root / WORKSPACE):
        raise ValueError("新版目录已初始化过另一份试用数据。请把新版解压到新的独立目录。")
    private_file = hub["private_file"]
    validate = hub["validate_workspace"]
    exchange = hub["exchange_workspaces"]
    with idle_port():
        if state is None:
            previous, identity = source_revision(workspace, private_file, validate)
            if previous == revision:
                raise ValueError("这个工作区已经属于相同版本，请从已关联的试用包打开。")
            source_digest = workspace_digest(workspace)
            snapshot = Path(tempfile.mkdtemp(prefix=SNAPSHOT_PREFIX, dir=workspace.parent))
            try:
                copy_workspace(workspace, snapshot)
                prepare(snapshot)
                check_identity(validate, snapshot, revision, identity)
                check_identity(validate, workspace, previous, identity)
                transaction = uuid.uuid4().hex
                private_replace(snapshot / TRANSACTION, transaction + "\n")
                state = Handover(str(workspace), snapshot.name, previous, revision, identity,
                                 source_digest=source_digest, prepared_digest=workspace_digest(snapshot),
                                 transaction_id=transaction)
                # Persist the route before exchanging directories. Retry can
                # distinguish prepared from committed by reading the live marker.
                write_state(runtime, state)
            except Exception:
                if not os.path.lexists(runtime / STATE):
                    shutil.rmtree(snapshot)
                raise
        if state.live != workspace:
            raise ValueError("这个试用包已关联另一份数据，请使用对应的新版目录。")
        current = private_file(workspace / MARKER).read_text(encoding="utf-8").strip()
        if current != revision:
            check_identity(validate, workspace, state.source_revision, state.instance_id)
            check_identity(validate, state.backup, revision, state.instance_id)
            # Between launches the old kit can legitimately receive new work.
            # Revision and identity alone cannot establish snapshot freshness.
            if (state.opened or state.opening or not state.transaction_id
                    or not state.source_digest or not state.prepared_digest
                    or workspace_digest(state.backup) != state.prepared_digest
                    or workspace_digest(workspace) != state.source_digest):
                raise ValueError("升级前后内容已变化或缺少核对记录，未切换工作区。"
                                 "请保留原目录和升级副本，核对旧版后将新版解压到新目录，重新升级。")
            check_transaction(state.backup, state, private_file)
            exchange(state.backup, workspace)
        check_switched(workspace, revision, state, hub)
        return state


def mark_starting(workspace, runtime, revision, state, hub):
    if state is None:
        return None
    first = not (state.opening or state.opened)
    check_switched(workspace, revision, state, hub, verify_backup=first)
    if first:
        # The Hub may write before it is ready. Persist uncertainty before
        # the process is started, not just when it becomes ready.
        state = dataclasses.replace(state, opening=True)
        write_state(runtime, state)
    return state


def mark_opened(workspace, runtime, revision, state, hub):
    if state is None:
        return
    current = hub["private_file"](workspace / MARKER).read_text(encoding="utf-8").strip()
    if current == state.source_revision:
        raise ValueError("升级尚未切换。请用相同的数据目录再次运行 --upgrade-from。")
    check_switched(workspace, revision, state, hub)
    if not state.opened:
        if not state.opening:
            raise ValueError("缺少本次已记录的启动尝试，已保留试用数据和旧版备份。")
        write_state(runtime, dataclasses.replace(state, opened=True, opening=False))


def rollback(runtime, revision, state, hub):
    if state is None:
        raise ValueError("这个试用包没有可回退的升级记录。")
    if state.opened:
        raise ValueError("新版已开始试用。原备份仍保留，回退会丢失新回执，因此已阻止。")
    if state.opening:
        raise ValueError("新版已尝试启动，结果未确认。已保留旧版备份；为保护可能产生的新回执，不能直接回退。")
    validate = hub["validate_workspace"]
    with idle_port():
        current = hub["private_file"](state.live / MARKER).read_text(encoding="utf-8").strip()
        if current == revision:
            check_switched(state.live, revision, state, hub, verify_backup=True)
            hub["exchange_workspaces"](state.backup, state.live)
        check_identity(validate, state.live, state.source_revision, state.instance_id)
        (runtime / STATE).unlink()
    return state.live
