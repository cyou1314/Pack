#!/usr/bin/env python3
"""Inert input tests, plus opt-in static inspection of a freshly built directory."""
import base64
import hashlib
import io
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_trial_candidate as build
import test_trial_artifact as fixtures

trial = build.trial
helpers = runpy.run_path(str(build.LAUNCHER))


class LocalRuntime(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="Pack 离线 ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.archive = self.root / "固定 运行时.tar.gz"
        self.destination = self.root / "candidate"
        self.fetch = self.enterContext(patch.object(build, "fetch_runtime", side_effect=AssertionError))
        self.addCleanup(self.fetch.assert_not_called)

    def reject(self, reason):
        with self.assertRaisesRegex(trial.InvalidTrial, reason):
            build.unpack_runtime(build.runtime_bytes(self.archive), self.root)
        self.assertFalse((self.root / "python").exists())

    def test_missing_no_fallback(self):
        self.reject("local runtime archive")

    def test_symlink_and_hardlink(self):
        target = self.root / "target"
        target.write_bytes(b"other")
        self.archive.symlink_to(target)
        self.reject("following links")
        self.archive.unlink()
        self.archive.hardlink_to(target)
        self.reject("single link")

    def test_non_regular(self):
        os.mkfifo(self.archive)
        self.reject("regular runtime archive")

    def test_bad_digest(self):
        self.archive.write_bytes(b"bad")
        self.reject("Astral SHA-256")

    def test_limit(self):
        self.assertEqual(build.RUNTIME_LIMIT, 33554432)
        with self.archive.open("wb") as output:
            output.truncate(build.RUNTIME_LIMIT + 1)
        self.reject("too large")

    def test_local_path_uses_same_member_validation(self):
        with tarfile.open(self.archive, "w:gz") as archive:
            archive.addfile(tarfile.TarInfo("python/../outside"))
        with patch.object(build, "RUNTIME_SHA", trial.sha(self.archive.read_bytes())):
            self.reject("invalid runtime member")
        self.assertFalse((self.root / "outside").exists())

    def test_reject_original_artifact_before_local_runtime(self):
        trial_zip = self.root / "corrupt.zip"
        trial_zip.write_bytes(b"bad")
        with patch.object(build.platform, "machine", return_value="arm64"), \
                patch.object(sys, "platform", "darwin"), patch.object(sys, "version_info", (3, 12)), \
                patch.object(build, "runtime_bytes", side_effect=AssertionError), \
                self.assertRaisesRegex(trial.InvalidTrial, "SHA-256"):
            build._assemble(trial_zip, self.destination, runtime_archive=self.archive, offline=())
        self.assertEqual(list(self.root.iterdir()), [trial_zip])


    def test_only_excluded_wrapper_rows_change(self):
        scripts = self.root / "bin"
        scripts.mkdir()
        dist = self.root / "sample.dist-info"
        dist.mkdir()
        record = dist / "RECORD"
        body = b"#!/temporary/venv/bin/python\n"
        (scripts / "sample").write_bytes(body)
        digest = base64.urlsafe_b64encode(hashlib.sha256(body).digest()).rstrip(b"=")
        omitted = b"../../bin/sample,sha256=%s,%d\r\n" % (digest, len(body))
        keep = b"sample.py,sha256=other,12\r\nsample.dist-info/RECORD,,\r\n"
        record.write_bytes(omitted + keep)
        self.assertEqual(build.drop_unshipped_wrappers(self.root), 1)
        self.assertEqual(record.read_bytes(), keep)
        self.assertEqual((scripts / "sample").read_bytes(), body)

    def test_wrong_wrapper_hash_fails_closed(self):
        (self.root / "bin").mkdir()
        (self.root / "bin/sample").write_bytes(b"x")
        (self.root / "sample.dist-info").mkdir()
        (self.root / "sample.dist-info/RECORD").write_bytes(b"../../../bin/sample,sha256=wrong,1\n")
        with self.assertRaisesRegex(trial.InvalidTrial, "wrapper digest mismatch"):
            build.drop_unshipped_wrappers(self.root)

    def test_sandbox_failure_cannot_retry_without_isolation(self):
        with patch.object(sys, "platform", "darwin"), \
                patch.object(subprocess, "run", side_effect=OSError("sandbox refused")) as run, \
                self.assertRaisesRegex(OSError, "sandbox refused"):
            build.build(self.root / "original.zip", self.destination, runtime_archive=self.archive)
        run.assert_called_once()
        argv = run.call_args.args[0]
        self.assertEqual(argv[:3], ["/usr/bin/sandbox-exec", "-p", build.LOCAL_PROFILE])
        self.assertIn("(deny network*)", argv[2])
        self.assertIn("(deny process-exec", argv[2])
        self.assertEqual(argv[-1], self.archive)


class DefaultRuntime(unittest.TestCase):
    def test_omitted_option_still_uses_fixed_download(self):
        with patch.object(subprocess, "check_output", return_value=b"download") as curl:
            self.assertEqual(build.runtime_bytes(None), b"download")
        command = curl.call_args.args[0]
        self.assertEqual(command[0], "/usr/bin/curl")
        self.assertEqual(command[-1], build.URL)
        self.assertEqual(command[command.index("--max-filesize") + 1], "33554432")


class Inputs(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="Pack 试用 build ")
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name).resolve()
        self.artifact = self.work / "fixture.zip"
        self.root = self.work / "candidate"

    def stage(self, data, inner=None):
        self.artifact.write_bytes(data)
        with zipfile.ZipFile(self.artifact) as outer:
            digest = trial.sha(outer.read("Pack-First-Run.zip"))
        with patch.multiple(build, ARTIFACT_SHA=trial.sha(data), KIT_SHA=inner or digest,
                            REVISION=fixtures.COMMIT, RUN=42, ATTEMPT=2):
            return build.stage_trial(self.artifact, self.work, self.root)

    def test_reject_outer_before_fetch_and_leave_no_output(self):
        self.artifact.write_bytes(b"damaged")
        with patch.object(build, "fetch_runtime") as fetch, \
                patch.object(build.platform, "machine", return_value="arm64"), \
                patch.object(sys, "platform", "darwin"), patch.object(sys, "version_info", (3, 12)):
            with self.assertRaisesRegex(trial.InvalidTrial, "SHA-256"):
                build.build(self.artifact, self.root)
            fetch.assert_not_called()
        self.assertEqual(list(self.work.iterdir()), [self.artifact])

    def test_existing_output_is_preserved(self):
        self.root.mkdir()
        marker = self.root / "draft"
        marker.write_bytes(b"keep")
        with self.assertRaisesRegex(trial.InvalidTrial, "already exists"):
            build.build(self.artifact, self.root)
        self.assertEqual(marker.read_bytes(), b"keep")

    def test_wrong_inner_digest(self):
        with self.assertRaisesRegex(trial.InvalidTrial, "inner trial"):
            self.stage(fixtures.sample(), inner="0" * 64)
        self.assertFalse(self.root.exists())

    def test_broken_manifest_with_matching_zip_hashes(self):
        with self.assertRaisesRegex(trial.InvalidTrial, "Hub/hub.py"):
            self.stage(fixtures.sample(tamper=True))

    def test_runtime_digest_before_extraction(self):
        with self.assertRaisesRegex(trial.InvalidTrial, "Astral"):
            build.unpack_runtime(b"bad", self.work)
        self.assertEqual(list(self.work.iterdir()), [])

    def test_bad_archive_path(self):
        raw = io.BytesIO()
        with tarfile.open(fileobj=raw, mode="w:gz") as archive:
            archive.addfile(tarfile.TarInfo("python/../outside"))
        with patch.object(build, "RUNTIME_SHA", trial.sha(raw.getvalue())):
            with self.assertRaisesRegex(trial.InvalidTrial, "member"):
                build.unpack_runtime(raw.getvalue(), self.work)
        self.assertFalse((self.work / "outside").exists())

    def test_wrong_dependency(self):
        dist = self.work / "fastmcp-1.dist-info"
        dist.mkdir()
        (dist / "METADATA").write_text("Name: fastmcp\nVersion: 1\n")
        lock = self.work / "requirements-trial.lock"
        lock.write_text("fastmcp==4.1.8\n")
        with self.assertRaisesRegex(trial.InvalidTrial, "wrong dependency"):
            build.check_versions(lock, self.work)

    def test_external_link(self):
        self.root.mkdir()
        (self.root / "bad").symlink_to("..")
        with self.assertRaisesRegex(trial.InvalidTrial, "external link"):
            build.seal(self.root)

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS BSD utilities")
    def test_entry_with_inert_argument_recorder_only(self):
        original = self.stage(fixtures.sample())
        runtime = self.root / "PythonRuntime"
        binary = runtime / "bin/python3.12"
        binary.parent.mkdir(parents=True)
        binary.write_text("#!/bin/bash\nprintf '%s\\n' \"$0\" \"$@\"\n")
        binary.chmod(0o755)
        link = runtime / "bin/python"
        link.symlink_to("python3.12")
        # No real Python, runtime, Hub or App is in this fixture.
        build.finish(self.root, original, helpers["verify_manifest"])
        root = self.root.rename(self.work / "重开 目录")
        command = root / build.COMMAND
        args = [str(root / "PythonRuntime/bin/python3.12"), "-I", "-B",
                str(root / "trial-launch.py"), "--preloaded-runtime"]
        for extra in ([], ["--check"], ["--doctor"]):
            result = subprocess.check_output([command, *extra], cwd=self.work, text=True)
            self.assertEqual(result.splitlines(), args + extra)
        extra = root / "PythonRuntime/injected.pth"
        extra.write_bytes(b"extra")
        def blocked():
            result = subprocess.run([command, "--doctor"], cwd=self.work, text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, "")
            self.assertIn("PACK_TRIAL_DOCTOR=BLOCKED", result.stderr)
        blocked()
        extra.unlink()
        link = root / "PythonRuntime/bin/python"
        link.unlink()
        link.symlink_to("../bin/python3.12")
        blocked()
        link.unlink()
        link.symlink_to("python3.12")
        binary = root / "PythonRuntime/bin/python3.12"
        binary.write_text("#!/bin/bash\necho tampered\n")
        blocked()
        binary.unlink()
        blocked()


@unittest.skipUnless(os.environ.get("PACK_STATIC_CANDIDATE"), "requires internal build")
class CandidateInspection(unittest.TestCase):
    def test_relocated_directory_without_invoking_it(self):
        root = Path(os.environ["PACK_STATIC_CANDIDATE"]).resolve(strict=True)
        source = Path(os.environ["PACK_ORIGINAL_ARTIFACT"])
        receipt = trial.verify(source, build.ARTIFACT_SHA, build.REVISION, build.RUN, build.ATTEMPT)
        self.assertEqual(receipt["kit_sha256"], build.KIT_SHA)
        helpers["verify_manifest"](root)
        self.assertEqual(len(receipt["files"]), 17)
        for name, checksum in receipt["files"].items():
            self.assertEqual(trial.sha((root / name).read_bytes()) == checksum, name not in build.CHANGED)
        self.assertEqual((root / "trial-launch.py").read_bytes(), build.LAUNCHER.read_bytes())
        entry = root / build.COMMAND
        self.assertTrue(os.access(entry, os.X_OK))
        expected = (build.HERE / "Start-Pack-Candidate.command.in").read_text()
        self.assertEqual(entry.read_text(), expected.replace("@INVENTORY@", build.INVENTORY)
                         .replace("@DIGEST@", build.fingerprint(root)))
        runtime = root / "PythonRuntime"
        self.assertTrue(os.access(runtime / "bin/python3.12", os.X_OK))
        self.assertFalse((runtime / "pyvenv.cfg").exists())
        library = runtime / "lib/python3.12/site-packages"
        self.assertFalse((library / "bin").exists())
        count = build.check_versions(root / "Hub/requirements-trial.lock", library)
        for item in [runtime, *runtime.rglob("*")]:
            if item.is_symlink():
                self.assertTrue(item.resolve(strict=True).is_relative_to(runtime))
            else:
                self.assertFalse(item.stat().st_mode & 0o222, item)
        for name in ("Pack-Trial", ".trial-runtime"):
            self.assertFalse(os.path.lexists(root / name))
        print(f"STATIC_RELOCATION_PASS: {count} pins, 15 original files, read-only inventory")


if __name__ == "__main__":
    unittest.main(verbosity=2)
