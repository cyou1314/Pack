"""Synthetic-only Freefall nested layout fixture; not a bundle verifier."""
import os
from pathlib import Path
import re
import stat
import struct
import tempfile
import unittest

# Static source: walidboulanouar/freefall e9277459 scripts/dmg_brain.py
# BRAIN_DIR/PY_REL (53–54), own_files (456–483); not artifact evidence.
BRAIN = "Contents/Resources/brain/python"
ARM64 = 0x0100000C


def no_links(root, relative):
    current = root
    if not stat.S_ISDIR(current.lstat().st_mode):
        raise ValueError("not an owned synthetic root")
    for name in relative.split("/"):
        if name in ("", ".", ".."):
            raise ValueError("non-canonical fixture path")
        if not stat.S_ISDIR(current.lstat().st_mode):
            raise ValueError("linked intermediate")
        current = current / name
        if stat.S_ISLNK(current.lstat().st_mode):
            raise ValueError("linked component")
    return current


def regular_header(path, count):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ValueError("not a regular single-link fixture")
        return os.read(fd, count)
    finally:
        os.close(fd)


def probe_owned_fixture(root):
    """Relative, same-bin interpreter alias only; do not run/read real bundles."""
    try:
        bin_dir = no_links(root, BRAIN + "/bin")
        executable = bin_dir / "python3"
        if stat.S_ISLNK(executable.lstat().st_mode):
            target = os.readlink(executable)
            if not re.fullmatch(r"python3\.[0-9]{1,2}", target, re.ASCII):
                raise ValueError("outside/noncanonical interpreter alias")
            executable = no_links(root, BRAIN + "/bin/" + target)
        header = regular_header(executable, 32)
        if len(header) != 32 or struct.unpack_from("<III", header)[:2] != (0xFEEDFACF, ARM64):
            raise ValueError("not the declared thin ARM64 header")
        library = no_links(root, BRAIN + "/lib")
        versions = [x.name for x in library.iterdir() if re.fullmatch(r"python3\.[0-9]{1,2}", x.name)]
        if len(versions) != 1:
            raise ValueError("missing or ambiguous synthetic site")
        marker = no_links(root, BRAIN + "/lib/" + versions[0] + "/site-packages/freefall/__init__.py")
        if not regular_header(marker, 1):
            raise ValueError("package marker missing")
    except OSError as exc:
        raise ValueError("invalid synthetic layout") from exc
    return "synthetic layout and CPU header only"


class FreefallNestedFixtureTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name)
        self.root = self.base / "Fixture.app"
        self.runtime = self.root / BRAIN
        self.bin = self.runtime / "bin"
        self.bin.mkdir(parents=True)
        self.python = self.bin / "python3"
        self.python.write_bytes(self.header(ARM64))
        self.package = self.runtime / "lib/python3.13/site-packages/freefall/__init__.py"
        self.package.parent.mkdir(parents=True)
        self.package.write_bytes(b"# inert synthetic marker, not a distribution\n")

    def header(self, arch):
        # Data only: no Mach-O segments or executable code; no execute permission.
        return struct.pack("<8I", 0xFEEDFACF, arch, 0, 2, 0, 0, 0, 0)

    def test_regular_and_contained_alias(self):
        self.assertEqual(probe_owned_fixture(self.root), "synthetic layout and CPU header only")
        self.python.rename(self.bin / "python3.13")
        self.python.symlink_to("python3.13")
        self.assertEqual(probe_owned_fixture(self.root), "synthetic layout and CPU header only")

    def test_reject_absent_foreign_and_short_interpreter(self):
        self.python.unlink()
        with self.assertRaises(ValueError):
            probe_owned_fixture(self.root)
        for data in (self.header(0x01000007), self.header(ARM64)[:12], b"not Mach-O" * 4):
            self.python.write_bytes(data)
            with self.assertRaises(ValueError):
                probe_owned_fixture(self.root)

    def test_reject_outside_alias_and_nested_links(self):
        self.python.unlink()
        outside = self.base / "python3.13"
        outside.write_bytes(self.header(ARM64))
        for target in (outside, "../../../../../../python3.13", "python3.13"):
            if target == "python3.13":
                (self.bin / target).symlink_to(outside)
            self.python.symlink_to(target)
            with self.assertRaises(ValueError):
                probe_owned_fixture(self.root)
            self.python.unlink()
        self.python.write_bytes(self.header(ARM64))
        moved = self.base / "outside-library"
        library = self.runtime / "lib"
        library.rename(moved)
        library.symlink_to(moved, target_is_directory=True)
        with self.assertRaises(ValueError):
            probe_owned_fixture(self.root)

    def test_reject_missing_and_linked_package_marker(self):
        self.package.unlink()
        with self.assertRaises(ValueError):
            probe_owned_fixture(self.root)
        target = self.base / "outside.py"
        target.write_bytes(b"fixture")
        self.package.symlink_to(target)
        with self.assertRaises(ValueError):
            probe_owned_fixture(self.root)


if __name__ == "__main__":
    unittest.main(verbosity=2)
