"""Focused offline test of evidence binding using inert text files."""
from contextlib import redirect_stdout
import hashlib
import io
import json
from pathlib import Path
import runpy
import tempfile
import unittest

main = runpy.run_path(str(Path(__file__).with_name("verify_dmg_handoff.py")))["main"]


class HandoffTest(unittest.TestCase):
    def test_stages_and_rejections(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)

            def put(name, content):
                raw = (content if isinstance(content, str) else
                       json.dumps(content, sort_keys=True)).encode()
                (root / name).write_bytes(raw)
                return hashlib.sha256(raw).hexdigest()

            source = dict(pack_commit="a" * 40, engine_commit="b" * 40,
                          engine_repo="example.invalid/sample/engine")
            tree = "c" * 64
            team = "SYNTHETIC0"
            lock = put("engine.lock.json", dict(schema_version=1,
                       source_revision=source["engine_commit"], electron_tree_sha256=tree))
            review = put("review.json", dict(kind="pack-engine-review-v1", **source,
                         engine_team=team, pack_team=team, lock_sha256=lock,
                         source_record_sha256=put("source.record", "synthetic source")))
            artifact = put("engine.artifact", "inert engine placeholder")
            unsigned = put("unsigned.dmg", "inert unsigned image placeholder")
            final = put("final.dmg", "inert final image placeholder")
            engine_signature = dict(target="Electron.app", engine_sha256=artifact,
                                    electron_tree_sha256=tree, team_id=team,
                                    authority="Developer ID Application", strict_verify="passed",
                                    record_sha256=put("engine.codesign", "inert engine receipt"))
            build = put("build.json", dict(kind="pack-dmg-build-v1", **source,
                        build_id="synthetic", review_sha256=review, lock_sha256=lock,
                        engine_sha256=artifact, unsigned_dmg_sha256=unsigned,
                        engine_signature=engine_signature))
            release = put("release.json", dict(
                kind="pack-dmg-release-v1", build_id="synthetic", build_sha256=build,
                unsigned_dmg_sha256=unsigned, final_dmg_sha256=final,
                dmg_signature=dict(target="Pack.dmg", dmg_sha256=final, team_id=team,
                                   authority="Developer ID Application", strict_verify="passed",
                                   record_sha256=put("dmg.codesign", "inert DMG receipt"))))

            def verify(stage, image, reason=None, **pins):
                arguments = [stage, "--evidence", str(root), "--image", str(root / image),
                             "--pack-commit", source["pack_commit"],
                             "--review-sha256", pins.pop("review", review),
                             "--build-sha256", build]
                if stage == "pre-mount":
                    arguments += ["--release-sha256", pins.pop("release", release)]
                with redirect_stdout(io.StringIO()) as output:
                    self.assertEqual(main(arguments), int(reason is not None))
                result = json.loads(output.getvalue())
                self.assertEqual(result["status"], "BLOCKED" if reason else "CONSISTENT_ONLY")
                self.assertIs(result["distribution_approved"], False)
                self.assertIs(result["signature_verified_by_tool"], False)
                self.assertIs(result["source_verified_by_tool"], False)
                if reason:
                    self.assertEqual(result["reason"], reason)

            verify("pre-sign", "unsigned.dmg")
            verify("pre-mount", "final.dmg")
            verify("pre-mount", "unsigned.dmg", "whole_image")
            verify("pre-sign", "unsigned.dmg", "review.json", review="0" * 64)
            (root / "release.json").unlink()
            verify("pre-mount", "final.dmg", "missing_or_invalid")
            put("engine.codesign", "unreviewed replacement receipt")
            verify("pre-sign", "unsigned.dmg", "build_binding")
            put("engine.codesign", "inert engine receipt")
            put("source.record", "unreviewed replacement source")
            verify("pre-sign", "unsigned.dmg", "review_binding")


if __name__ == "__main__":
    unittest.main(verbosity=2)
