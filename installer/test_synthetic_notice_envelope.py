"""Synthetic fixture only: independent notice plan vs opaque ZIP and sidecar."""
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import tempfile
import unittest

LIMIT = 32 * 1024
NAME = re.compile(r"[a-z][a-z0-9_-]{0,63}\.txt", re.ASCII)
HEX = re.compile(r"[a-f0-9]{64}", re.ASCII)
KINDS = frozenset({"wheel-embedded", "upstream-supplement"})


class InvalidEnvelope(ValueError):
    pass


def require(condition):
    if not condition:
        raise InvalidEnvelope("synthetic notice envelope mismatch")


def pairs_without_duplicates(pairs):
    obj = {}
    for key, value in pairs:
        require(key not in obj)
        obj[key] = value
    return obj


def digest(data):
    return hashlib.sha256(data).hexdigest()


def read_fd(path, *, in_directory=None, limit=LIMIT, take_digest=False):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=in_directory)
    try:
        before = os.fstat(fd)
        require(stat.S_ISREG(before.st_mode) and before.st_nlink == 1 and 0 < before.st_size <= limit)
        h = hashlib.sha256()
        data = bytearray()
        measured = 0
        while chunk := os.read(fd, 65536):
            measured += len(chunk)
            require(measured <= limit)
            if take_digest:
                h.update(chunk)
            else:
                data.extend(chunk)
        after = os.fstat(fd)
        require(measured == before.st_size and (
            before.st_mtime_ns, before.st_ctime_ns, before.st_nlink, before.st_size
        ) == (after.st_mtime_ns, after.st_ctime_ns, after.st_nlink, after.st_size))
        return h.hexdigest() if take_digest else bytes(data)
    finally:
        os.close(fd)


def validate_synthetic_envelope(zip_path, directory, expected_zip, expected_notices):
    """expected_notices is a fixture-owned path -> (kind, digest) plan.

    Never derive the plan from the sidecar; never infer wheel provenance
    from the presence of text. The ZIP is opened read-only and not parsed.
    This verifies consistency of synthetic evidence, not origin/authenticity,
    completeness, approval, or any claim about redistribution.
    """
    try:
        require(type(expected_zip) is str and HEX.fullmatch(expected_zip) is not None)
        require(type(expected_notices) is dict and 1 <= len(expected_notices) <= 16)
        for name, (kind, checksum) in expected_notices.items():
            require(type(name) is str and NAME.fullmatch(name) is not None)
            require(type(kind) is str and kind in KINDS)
            require(type(checksum) is str and HEX.fullmatch(checksum) is not None)
        root = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            require(set(os.listdir(root)) == {"manifest.json", "notices"})
            manifest = json.loads(read_fd("manifest.json", in_directory=root).decode("utf-8"),
                                  object_pairs_hook=pairs_without_duplicates)
            require(type(manifest) is dict and set(manifest) == {"schema", "candidate_sha256", "notices"})
            require(manifest["schema"] == "pack-synthetic-notice-envelope-v1")
            require(manifest["candidate_sha256"] == expected_zip)
            rows = manifest["notices"]
            require(type(rows) is list and len(rows) == len(expected_notices))
            notices = os.open("notices", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=root)
            try:
                require(set(os.listdir(notices)) == set(expected_notices))
                seen = set()
                for row in rows:
                    require(type(row) is dict and set(row) == {"path", "kind", "sha256"})
                    path = row["path"]
                    require(type(path) is str and path.startswith("notices/"))
                    name = path.removeprefix("notices/")
                    require(NAME.fullmatch(name) is not None and name in expected_notices and name not in seen)
                    seen.add(name)
                    kind, checksum = expected_notices[name]
                    require(row["kind"] == kind and row["sha256"] == checksum)
                    require(digest(read_fd(name, in_directory=notices)) == checksum)
                require(seen == set(expected_notices))
            finally:
                os.close(notices)
        finally:
            os.close(root)
        require(read_fd(zip_path, limit=512 * 1024 * 1024, take_digest=True) == expected_zip)
    except (OSError, UnicodeError, TypeError, KeyError, ValueError) as exc:
        if isinstance(exc, InvalidEnvelope):
            raise
        raise InvalidEnvelope("synthetic notice envelope mismatch") from None


class SyntheticNoticeEnvelopeTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.sidecar = self.root / "sidecar"
        self.notices = self.sidecar / "notices"
        self.notices.mkdir(parents=True)
        self.manifest_file = self.sidecar / "manifest.json"
        self.zip = self.root / "opaque.zip"
        self.candidate = b"opaque candidate identity fixture only\n"
        self.zip.write_bytes(self.candidate)
        self.names = {"fastmcp-fixture.txt": "upstream-supplement", "example-wheel.txt": "wheel-embedded"}
        self.plan = {}
        self.rows = []
        for x, (name, kind) in enumerate(self.names.items()):
            data = ("harmless synthetic notice text " + str(x) + "\n").encode()
            (self.notices / name).write_bytes(data)
            checksum = digest(data)
            self.plan[name] = (kind, checksum)
            self.rows.append(dict(path="notices/" + name, kind=kind, sha256=checksum))
        self.zip_digest = digest(self.candidate)
        self.manifest = dict(schema="pack-synthetic-notice-envelope-v1",
                             candidate_sha256=self.zip_digest, notices=self.rows)
        self.write_manifest()

    def write_manifest(self):
        self.manifest_file.write_text(json.dumps(self.manifest), encoding="utf-8")

    def verify(self):
        validate_synthetic_envelope(self.zip, self.sidecar, self.zip_digest, self.plan)

    def test_matches_and_leaves_candidate_byte_identical(self):
        before = self.zip.stat()
        self.verify()
        after = self.zip.stat()
        self.assertEqual(self.zip.read_bytes(), self.candidate)
        self.assertEqual((before.st_ino, before.st_mtime_ns, before.st_ctime_ns),
                         (after.st_ino, after.st_mtime_ns, after.st_ctime_ns))

    def test_change_or_rebind_opaque_candidate_rejected(self):
        replacement = b"other digest fixture\n"
        self.zip.write_bytes(replacement)
        with self.assertRaises(InvalidEnvelope):
            self.verify()
        self.manifest["candidate_sha256"] = digest(replacement)
        self.write_manifest()
        with self.assertRaises(InvalidEnvelope):
            self.verify()

    def test_missing_modified_and_rehashed_notice_rejected(self):
        name = next(iter(self.names))
        path = self.notices / name
        path.unlink()
        with self.assertRaises(InvalidEnvelope):
            self.verify()
        replacement = b"changed harmless notice fixture\n"
        path.write_bytes(replacement)
        with self.assertRaises(InvalidEnvelope):
            self.verify()
        self.rows[0]["sha256"] = digest(replacement)
        self.write_manifest()
        with self.assertRaises(InvalidEnvelope):
            self.verify()

    def test_supplement_can_never_claim_wheel_origin(self):
        for kind in ("wheel-embedded", "unknown", None):
            with self.subTest(kind=kind):
                self.rows[0]["kind"] = kind
                self.write_manifest()
                with self.assertRaises(InvalidEnvelope):
                    self.verify()
        del self.rows[0]["kind"]
        self.write_manifest()
        with self.assertRaises(InvalidEnvelope):
            self.verify()

    def test_wrong_path_duplicate_row_extra_row_and_duplicate_key_rejected(self):
        original = [row.copy() for row in self.rows]
        for rows in ([original[0]], [original[0], original[0]], original + [original[0]],
                     [{**original[0], "path": "notices/../fastmcp-fixture.txt"}, original[1]],
                     [{**original[0], "path": "/notices/fastmcp-fixture.txt"}, original[1]]):
            with self.subTest(rows=rows):
                self.manifest["notices"] = rows
                self.write_manifest()
                with self.assertRaises(InvalidEnvelope):
                    self.verify()
        self.manifest["notices"] = original
        manifest_body = json.dumps(self.manifest)
        self.manifest_file.write_text('{"schema":null,' + manifest_body[1:], encoding="utf-8")
        with self.assertRaises(InvalidEnvelope):
            self.verify()

    def test_extra_links_and_non_regular_inputs_rejected(self):
        for extra in (self.sidecar / "extra", self.notices / "extra.txt"):
            extra.write_text("unused fixture")
            with self.assertRaises(InvalidEnvelope):
                self.verify()
            extra.unlink()
        path = self.notices / next(iter(self.names))
        moved = self.root / "same-bytes.txt"
        path.rename(moved)
        path.symlink_to(moved)
        with self.assertRaises(InvalidEnvelope):
            self.verify()
        path.unlink()
        os.link(moved, path)
        with self.assertRaises(InvalidEnvelope):
            self.verify()
        path.unlink()
        os.mkfifo(path)
        with self.assertRaises(InvalidEnvelope):
            self.verify()

    def test_sidecar_and_notices_directories_cannot_be_symlinks(self):
        moved = self.root / "moved-sidecar"
        self.sidecar.rename(moved)
        self.sidecar.symlink_to(moved, target_is_directory=True)
        with self.assertRaises(InvalidEnvelope):
            self.verify()
        self.sidecar.unlink()
        moved.rename(self.sidecar)
        moved_notices = self.root / "moved-notices"
        self.notices.rename(moved_notices)
        self.notices.symlink_to(moved_notices, target_is_directory=True)
        with self.assertRaises(InvalidEnvelope):
            self.verify()


if __name__ == "__main__":
    unittest.main(verbosity=2)
