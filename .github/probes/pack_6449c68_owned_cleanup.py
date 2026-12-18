"""Bounded cleanup of one inode-pinned private trial runner directory.

No symlink following, volume crossing, file-mode changes, flag edits or raw paths
in output. This does not infer the cause of a prior suppressed rm error.
"""
import errno
import os
import re
import stat
import sys

ROOTS = {
    "stage": re.compile(r"pack-6449-disposable\.[A-Za-z0-9]{6}"),
    "upload": re.compile(r"pack-6449-authorized-upload-[1-9][0-9]*-1"),
}
KEY = re.compile(r"[0-9]+:[1-9][0-9]*")
BENIGN_FLAGS = stat.UF_NODUMP | stat.UF_COMPRESSED | stat.UF_HIDDEN | stat.SF_ARCHIVED
PROTECTED_FLAGS = (stat.UF_IMMUTABLE | stat.UF_APPEND | stat.UF_NOUNLINK |
                   stat.SF_IMMUTABLE | stat.SF_APPEND | stat.SF_NOUNLINK)
MAX_ENTRIES = 250_000
MAX_DEPTH = 128
ERRNOS = {getattr(errno, name): name for name in (
    "EACCES", "EPERM", "ENOENT", "ENOTEMPTY", "EBUSY", "EXDEV", "EIO",
    "ELOOP", "ENOTDIR", "EROFS", "EMFILE", "EEXIST", "ENOSPC",
)}


class Rejected(Exception):
    pass


class Observation:
    def __init__(self):
        self.operation = "START"
        self.examined = self.files = self.dirs = self.links = self.repairs = 0

    def counts(self):
        return (f"examined={self.examined} files_removed={self.files} dirs_removed={self.dirs} "
                f"symlinks_removed={self.links} owner_mode_repairs={self.repairs}")


def require(result, code):
    if not result:
        raise Rejected(code)


def key(info):
    return f"{info.st_dev}:{info.st_ino}"


def same(before, after):
    return ((before.st_dev, before.st_ino, stat.S_IFMT(before.st_mode), before.st_uid) ==
            (after.st_dev, after.st_ino, stat.S_IFMT(after.st_mode), after.st_uid))


def validate_node(info, device, owner):
    require(info.st_dev == device, "CROSS_DEVICE")
    require(info.st_uid == owner, "FOREIGN_OWNER")
    flags = getattr(info, "st_flags", 0)
    require(not flags & PROTECTED_FLAGS, "IMMUTABLE_APPEND_OR_NOUNLINK")
    require(not flags & ~BENIGN_FLAGS, "UNEXPECTED_FLAGS")
    require(stat.S_ISDIR(info.st_mode) or stat.S_ISREG(info.st_mode)
            or stat.S_ISLNK(info.st_mode), "UNEXPECTED_NODE_TYPE")


def nofollow_flags():
    require(all(hasattr(os, n) for n in ("O_DIRECTORY", "O_NOFOLLOW", "O_CLOEXEC", "fchmod"))
            and os.listdir in os.supports_fd
            and all(fn in os.supports_dir_fd for fn in (os.open, os.stat, os.unlink, os.rmdir))
            and os.stat in os.supports_follow_symlinks, "UNSUPPORTED_HOST")
    return os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC


def relstat(fd, name):
    return os.stat(name, dir_fd=fd, follow_symlinks=False)


def assert_same_entry(parent, name, expects, device, owner):
    current = relstat(parent, name)
    validate_node(current, device, owner)
    require(same(expects, current), "IDENTITY_CHANGED")
    return current


def walk_dir(parent, name, observed, device, owner, flags, state, depth):
    require(depth <= MAX_DEPTH, "DEPTH_LIMIT")
    state.operation = "OPEN_DIRECTORY"
    fd = os.open(name, flags, dir_fd=parent)
    try:
        state.operation = "CHECK_DIRECTORY"
        actual = os.fstat(fd)
        validate_node(actual, device, owner)
        require(same(observed, actual) and stat.S_ISDIR(actual.st_mode), "IDENTITY_CHANGED")
        assert_same_entry(parent, name, actual, device, owner)
        # A read-only directory can be opened safely and then made traversable/
        # writable by its owner via the already pinned descriptor. Never chmod
        # a leaf file, a symlink, an unopenable node, or someone else's directory.
        mode = stat.S_IMODE(actual.st_mode)
        if mode & stat.S_IRWXU != stat.S_IRWXU:
            state.operation = "RESTORE_OWNER_MODE"
            os.fchmod(fd, mode | stat.S_IRWXU)
            state.repairs += 1
        state.operation = "LIST_DIRECTORY"
        names = os.listdir(fd)
        require(len(names) <= MAX_ENTRIES - state.examined, "ENTRY_LIMIT")
        for child in names:
            state.operation = "CHECK_ENTRY"
            require(child not in ("", ".", "..") and "/" not in child, "UNEXPECTED_ENTRY_NAME")
            node = relstat(fd, child)
            validate_node(node, device, owner)
            state.examined += 1
            require(state.examined <= MAX_ENTRIES, "ENTRY_LIMIT")
            if stat.S_ISDIR(node.st_mode):
                walk_dir(fd, child, node, device, owner, flags, state, depth+1)
            else:
                state.operation = "UNLINK_ENTRY"
                assert_same_entry(fd, child, node, device, owner)
                # unlinkat never follows a link, including links outside this root.
                os.unlink(child, dir_fd=fd)
                if stat.S_ISLNK(node.st_mode):
                    state.links += 1
                else:
                    state.files += 1
        state.operation = "REMOVE_DIRECTORY"
        assert_same_entry(parent, name, actual, device, owner)
        os.rmdir(name, dir_fd=parent)
        state.dirs += 1
    finally:
        os.close(fd)


def operate(argv, state):
    require(len(argv) in (4, 5), "ARGUMENTS")
    command, kind, runner, target = argv[:4]
    require(kind in ROOTS and command in ("pin", "remove", "remove-or-absent")
            and (command == "pin") == (len(argv) == 4)
            and (command != "remove-or-absent" or kind == "upload"), "ARGUMENTS")
    token = None if command == "pin" else argv[4]
    require(token is None or KEY.fullmatch(token), "ARGUMENTS")
    require(runner.startswith("/") and runner == os.path.normpath(runner)
            and runner != "/", "BAD_RUNNER_ROOT")
    parent, name = os.path.split(target)
    require(parent == runner and ROOTS[kind].fullmatch(name), "BAD_TARGET_SHAPE")
    owner = os.geteuid()
    require(owner != 0, "UNEXPECTED_RUNNER_UID")

    state.operation = "OPEN_RUNNER_ROOT"
    flags = nofollow_flags()
    base_fd = os.open(runner, flags)
    try:
        base = os.fstat(base_fd)
        require(base.st_uid == owner and stat.S_ISDIR(base.st_mode), "BAD_RUNNER_ROOT")
        state.operation = "CHECK_ROOT"
        try:
            observed = relstat(base_fd, name)
        except FileNotFoundError:
            require(command == "remove-or-absent", "ROOT_MISSING")
            print(f"OWNED CLEANUP ALREADY ABSENT: {kind}; {state.counts()}.")
            return
        validate_node(observed, base.st_dev, owner)
        require(stat.S_ISDIR(observed.st_mode), "ROOT_NOT_DIRECTORY")
        mode = stat.S_IMODE(observed.st_mode)
        require(not (mode & 0o7077), "ROOT_MODE_NOT_PRIVATE")
        if command == "pin":
            require(mode == 0o700, "ROOT_MODE_NOT_FRESH")
            state.operation = "PIN_EMPTY_ROOT"
            stage_fd = os.open(name, flags, dir_fd=base_fd)
            try:
                current = os.fstat(stage_fd)
                validate_node(current, base.st_dev, owner)
                require(same(observed, current), "IDENTITY_CHANGED")
                require(not os.listdir(stage_fd), "ROOT_NOT_FRESH")
                assert_same_entry(base_fd, name, current, base.st_dev, owner)
                print(key(current))
            finally:
                os.close(stage_fd)
            return
        require(key(observed) == token, "ROOT_IDENTITY_CHANGED")
        walk_dir(base_fd, name, observed, base.st_dev, owner, flags, state, 0)
        state.operation = "CONFIRM_ABSENT"
        try:
            relstat(base_fd, name)
        except FileNotFoundError:
            print(f"OWNED CLEANUP PASS: {kind}; {state.counts()}.")
        else:
            raise Rejected("ROOT_STILL_PRESENT")
    finally:
        os.close(base_fd)


def main():
    observation = Observation()
    try:
        operate(sys.argv[1:], observation)
    except Rejected as error:
        print(f"OWNED CLEANUP BLOCKED: operation={observation.operation} reason={error.args[0]} "
              f"{observation.counts()}.", file=sys.stderr)
        return 1
    except OSError as error:
        code = ERRNOS.get(error.errno, "OTHER_OS_ERROR")
        print(f"OWNED CLEANUP BLOCKED: operation={observation.operation} errno={code} "
              f"{observation.counts()}.", file=sys.stderr)
        return 1
    except Exception:
        print(f"OWNED CLEANUP BLOCKED: operation={observation.operation} reason=UNEXPECTED "
              f"{observation.counts()}.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
